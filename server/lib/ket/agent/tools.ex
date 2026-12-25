defmodule Ket.Agent.Tools do
  @moduledoc """
  The tools a run offers its model and how a call runs (07 §5.5, §5.7, A1). Tools are the Op registry
  (`Ket.Ops.Catalog`, the MCP tool definitions as OpenAI functions) plus the agent-local tools `agent_plan`,
  `agent_ask`, `result_get`, `ui_render` (§3.11) and `workspace_propose` (15 §8.2: a change to the SQL editor or the
  query builder open in the dashboard, a card the member accepts into the page; nothing is saved or run). The array is fixed for the run, in a stable order for prompt caching:
  agent-local, meta (`ops_search`, `ops_describe`, `ops_call`), docs, then the core Ops by toolset and name. Only
  Ops exposed to `:agent` that the run's actor reaches are listed; ask mode lists read Ops only.

  The permission model: every Op call runs `Ket.Ops.run/4` as the run's `%Ket.Actor{kind: :agent}` (the member's
  live permissions ∩ the token's scopes, audited with `on_behalf_of`, the 07 §4.7 confirmation gate for models);
  on top of it the run mode decides what a non-read call does:

  | Mode | read | write | destructive / egress / irreversible |
  |---|---|---|---|
  | `ask` | runs | refused | refused |
  | `propose` | runs | pending | pending |
  | `auto` | runs | runs (non-production env) | pending |
  | `dry_run` | runs | runs with `dry_run: true` (refused if the Op cannot simulate) | same |

  A `scripts.scratch_run` with `allow_writes` counts as a change (08 §13 agent helpers): a card in propose and auto,
  refused in ask and dry run. So does a `legal_assist.run` with `save` (22 §17).

  A pending call is an approval card the member decides (#111; the run goes `awaiting_approval`); in auto mode a
  write the Ops gate still guards (a project-wide Op counts as production) becomes one too. A call the model makes
  with `dry_run: true` on an Op that supports it always runs. `ops_call` is judged by the Op it calls. A result over
  16 000 characters is stored as a result handle (`res_<n>`) and the model gets its start plus the ref.
  Op results reach the model wrapped in `<untrusted source="<op>">` (07 §5.14). The renderer tools (`sql_query`,
  `insights_query`, `insights_transforms_test`) always store their result as a handle and draw it as a UiBlock;
  `ui_render` shows model-composed blocks, each checked against the run's stored results (07 §5.11; the §5.10 SQL
  and transform path: values come from result refs, never from model-written numbers).

  `Ket.Ops` and its catalog are called at runtime (`Module.concat`), as the scripts bridge does: the Ops boundary
  depends on this one for the `agent.*` Ops.
  """
  alias Ket.Agent.Guards
  alias Ket.Error
  alias Ket.Query.Builder

  @inline_max 16_000
  @digest_chars 4_000
  @page_max 16_000
  @max_blocks 10
  @max_markdown 8_000
  # read tools whose result is always stored as a result handle and drawn as a block (07 §5.11 `renderer`)
  @renderers ~w(sql.query insights.query insights.transforms.test)
  # result keys that hold query stats, not data a stat may quote
  @not_values ~w(meta sql query_ms rows_read bytes_read row_limit elapsed_ms ms)
  # results above this are not stored (one event row per result, 07 §5.11)
  @stored_max 1_000_000
  @vizes ~w(line bar area funnel retention pie number)
  @units ~w(count percent usd_micros ms)
  @entity_kinds ~w(flag insight dashboard issue script user experiment)
  @ws_dialects ~w(ketql clickhouse duckdb doris)
  @ws_text_max 262_144

  @local [
    %{
      "name" => "agent_plan",
      "description" =>
        "Replace the visible plan (todo list) shown to the member. Use it for any task needing more than 3 tool calls or any change, and update statuses as steps finish.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "items" => %{
            "type" => "array",
            "maxItems" => 30,
            "items" => %{
              "type" => "object",
              "properties" => %{
                "id" => %{"type" => "string"},
                "text" => %{"type" => "string"},
                "status" => %{"type" => "string", "enum" => ["todo", "doing", "done", "skipped"]}
              },
              "required" => ["id", "text", "status"]
            }
          }
        },
        "required" => ["items"]
      }
    },
    %{
      "name" => "agent_ask",
      "description" =>
        "Ask the member a question and pause until they answer (a decision or a missing detail). Give choices when the answer is one of a few options.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "text" => %{"type" => "string"},
          "choices" => %{"type" => "array", "maxItems" => 10, "items" => %{"type" => "string"}},
          "allow_free_text" => %{"type" => "boolean"}
        },
        "required" => ["text"]
      }
    },
    %{
      "name" => "result_get",
      "description" =>
        "Read more of a stored tool result (result_ref res_<n>): the characters from offset, at most limit (≤ 16000).",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "ref" => %{"type" => "string"},
          "offset" => %{"type" => "integer", "minimum" => 0},
          "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => @page_max}
        },
        "required" => ["ref"]
      }
    },
    %{
      "name" => "ui_render",
      "description" =>
        "Show blocks to the member (07 §5.11): chart, table, stat, markdown, entity, script_test. A chart, table, stat or script_test reads its values from a stored result (resultRef res_<n> of sql_query, insights_query or insights_transforms_test in this run), never from numbers you write; a stat's value must appear in that result.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "blocks" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => @max_blocks,
            "items" => %{
              "type" => "object",
              "properties" => %{
                "type" => %{
                  "type" => "string",
                  "enum" => ~w(chart table stat markdown entity script_test)
                },
                "resultRef" => %{"type" => "string"},
                "viz" => %{"type" => "string", "enum" => @vizes},
                "x" => %{"type" => "string"},
                "y" => %{"type" => "array", "items" => %{"type" => "string"}},
                "breakdown" => %{"type" => "string"},
                "title" => %{"type" => "string"},
                "columns" => %{"type" => "array", "items" => %{"type" => "string"}},
                "label" => %{"type" => "string"},
                "value" => %{"type" => "number"},
                "unit" => %{"type" => "string", "enum" => @units},
                "deltaPct" => %{"type" => "number"},
                "text" => %{"type" => "string"},
                "kind" => %{"type" => "string", "enum" => @entity_kinds},
                "id" => %{"type" => "string"}
              },
              "required" => ["type"]
            }
          }
        },
        "required" => ["blocks"]
      }
    },
    %{
      "name" => "workspace_propose",
      "description" =>
        "Propose a change to the SQL editor, the visual query builder or the UI Kit editor the member has open (a workspace block of kind sql, query_builder or ui_kit): text (the complete new query, with its dialect) for the editor, state (a complete builder state, the sql_build format) for the builder, or files (path => complete new content; delete lists removed paths) for a UI Kit item, plus a one-line summary. The member sees the diff against the page and accepts it or rejects it; the run waits for the decision. Accepting only changes the page: nothing is saved or run.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "text" => %{"type" => "string", "description" => "the complete new query"},
          "dialect" => %{"type" => "string", "enum" => @ws_dialects},
          "state" => %{"type" => "object", "description" => "the complete new builder state"},
          "files" => %{
            "type" => "object",
            "additionalProperties" => %{"type" => "string"},
            "description" => "ui_kit: changed and new files, path => complete content"
          },
          "delete" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "ui_kit: paths to remove"
          },
          "checks" => %{
            "type" => "string",
            "description" => "ui_kit: the compile and accessibility result, one line"
          },
          "screenshots" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" =>
              "ui_kit: call ids of the ui_preview_snapshot calls that show the result"
          },
          "summary" => %{"type" => "string", "description" => "what changes, in one line"}
        },
        "required" => ["summary"]
      }
    }
  ]

  # 19 §12: tools the open UI Kit editor runs (a card the dashboard answers); offered only to a ui_kit workspace run
  @devices ~w(phone tablet desktop android)
  @client [
    %{
      "name" => "ui_preview_snapshot",
      "description" =>
        "Screenshot the UI Kit item in the editor's live preview: the editor buffer with files (path => complete content) over it, compiled, in the device frame, color scheme and fixture state given. Returns the image and the compile status.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "files" => %{"type" => "object", "additionalProperties" => %{"type" => "string"}},
          "delete" => %{"type" => "array", "items" => %{"type" => "string"}},
          "device" => %{"type" => "string", "enum" => @devices},
          "scheme" => %{"type" => "string", "enum" => ["light", "dark"]},
          "fixture" => %{
            "type" => "string",
            "description" => "a fixtures/<name>.json state; default the first"
          }
        },
        "required" => ["device", "scheme"]
      }
    },
    %{
      "name" => "ui_a11y_check",
      "description" =>
        "Run the accessibility checks on the UI Kit item in the editor's preview (the buffer with files over it): contrast of every text over its background (WCAG AA), target size, accessible names, alt text, dialog labels, modal focus trap, reduced motion, plus axe-core rules (rule \"axe\", value the axe rule id) and the compile diagnostics. Returns the failures (an empty list passes).",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "files" => %{"type" => "object", "additionalProperties" => %{"type" => "string"}},
          "delete" => %{"type" => "array", "items" => %{"type" => "string"}},
          "scheme" => %{"type" => "string", "enum" => ["light", "dark"]},
          "fixture" => %{"type" => "string"}
        }
      }
    }
  ]

  @doc "The agent-local tool names."
  def local_names, do: Enum.map(@local ++ @client, & &1["name"])

  @doc "The dashboard-side tools of a UI Kit editor run (19 §12)."
  def client_names, do: Enum.map(@client, & &1["name"])

  @doc """
  The run's tools: `{tools, index}`, `tools` the OpenAI Chat `tools` array, `index` `%{name => :local | op}`.
  `opts`: `ui_kit: true` adds the UI Kit editor's dashboard-side tools (a run started from a ui_kit workspace).
  """
  @spec definitions(atom(), Ket.Actor.t(), keyword()) ::
          {[map()], %{String.t() => :local | map()}}
  def definitions(mode, actor, opts \\ []) do
    local = if opts[:ui_kit], do: @local ++ @client, else: @local

    ops =
      for t <- catalog().tools(),
          {:ok, _, op} = catalog().fetch(t["name"]),
          offered?(op, mode, actor),
          do: {t, op}

    ops = Enum.sort_by(ops, fn {t, op} -> {group(op), to_string(op.toolset), t["name"]} end)

    tools =
      Enum.map(local, &function/1) ++
        Enum.map(ops, fn {t, _} ->
          function(%{
            "name" => t["name"],
            "description" => t["description"],
            "parameters" => t["inputSchema"]
          })
        end)

    index =
      Map.merge(
        Map.new(local, &{&1["name"], :local}),
        Map.new(ops, fn {t, op} -> {t["name"], op} end)
      )

    {tools, index}
  end

  defp offered?(op, mode, actor) do
    :agent in op.exposure and (op.core or op.toolset == :meta) and
      (mode != :ask or op.risk == :read) and catalog().visible?(actor, op)
  end

  defp group(%{toolset: :meta}), do: 0
  defp group(%{toolset: :docs}), do: 1
  defp group(_op), do: 2

  defp function(t), do: %{"type" => "function", "function" => t}

  @doc """
  What one tool call of the model does. `ctx`: `run`, `actor`, `index`, `production` (the run's env kind),
  `results` (stored handles), `next_ref` (the next handle number). Returns:

    * `{:done, %{ok, content, summary, ms, result_ref?, stored?}}` — the tool ran (or was refused)
    * `{:pending, %{proposal_id, op, input, risk, policy, dry_run, undo}}` — an approval card (`action_proposals`)
    * `{:ask, %{text, choices, allow_free_text}}` — `agent_ask`
    * `{:workspace, %{"text", "dialect", "summary"} | %{"state", "query", "summary"} | %{"files", "delete",
      "summary", "checks", "screenshots"}}` — `workspace_propose`
    * `{:client, %{"tool", "input"}}` — a dashboard-side tool of the UI Kit editor (19 §12)
    * `{:plan, items}` — `agent_plan`
  """
  @spec execute(map(), String.t(), map()) :: {atom(), term()}
  def execute(ctx, name, args) do
    case Map.fetch(ctx.index, name) do
      {:ok, :local} -> local(ctx, name, args)
      {:ok, %{name: "ops.call"}} -> ops_call(ctx, args)
      {:ok, op} -> by_mode(ctx, op, args)
      :error -> refused(:not_found, "unknown tool #{inspect(name)}; find tools with ops_search")
    end
  end

  # -- agent-local ------------------------------------------------------------------------------------------------

  defp local(_ctx, "agent_plan", %{"items" => items})
       when is_list(items) and length(items) <= 30 do
    clean =
      for %{} = i <- items,
          do: %{
            "id" => scalar(i["id"]),
            "text" => i["text"] |> scalar() |> String.slice(0, 500),
            "status" =>
              if(i["status"] in ~w(todo doing done skipped), do: i["status"], else: "todo")
          }

    {:plan, clean}
  end

  defp local(_ctx, "agent_ask", %{"text" => text} = a) when is_binary(text) and text != "" do
    choices = for c <- List.wrap(a["choices"]), is_binary(c), do: String.slice(c, 0, 200)

    {:ask,
     %{
       "text" => String.slice(text, 0, 2_000),
       "choices" => Enum.take(choices, 10),
       "allow_free_text" => a["allow_free_text"] != false
     }}
  end

  defp local(ctx, "result_get", %{"ref" => ref} = a) when is_binary(ref) do
    case Map.fetch(ctx.results, ref) do
      {:ok, text} ->
        offset = non_neg(a["offset"], 0)
        limit = a["limit"] |> non_neg(@page_max) |> min(@page_max) |> max(1)
        part = String.slice(text, offset, limit)
        total = String.length(text)
        rest = max(total - offset - String.length(part), 0)

        done(
          true,
          untrusted(ref, part) <>
            "\n[#{ref}: characters #{offset}..#{offset + String.length(part)} of #{total}; #{rest} more]",
          "#{ref} read",
          0
        )

      :error ->
        refused(:not_found, "no stored result #{inspect(ref)} in this run")
    end
  end

  defp local(ctx, "ui_render", %{"blocks" => [_ | _] = blocks})
       when length(blocks) <= @max_blocks do
    checked =
      blocks |> Enum.with_index(1) |> Enum.map(fn {b, i} -> {i, block(b, ctx.results)} end)

    case for({i, {:error, why}} <- checked, do: "block #{i}: #{why}") do
      [] ->
        clean = for {_, {:ok, b}} <- checked, do: b
        n = length(clean)

        {:done,
         %{
           "ok" => true,
           "content" => "rendered #{n} block(s) for the member",
           "summary" => "rendered #{n} block(s)",
           "ms" => 0,
           "blocks" => clean
         }}

      errors ->
        refused(:invalid_input, "nothing rendered: " <> Enum.join(errors, "; "))
    end
  end

  defp local(_ctx, "workspace_propose", %{} = a) do
    case workspace_change(a) do
      {:ok, change} -> {:workspace, change}
      {:error, why} -> refused(:invalid_input, "workspace_propose: " <> why)
    end
  end

  defp local(_ctx, name, %{} = a) when name in ["ui_preview_snapshot", "ui_a11y_check"] do
    with {:ok, files} <- ws_files(a["files"] || %{}),
         {:ok, delete} <- ws_paths(a["delete"] || []) do
      {:client, %{"tool" => name, "input" => client_input(name, a, files, delete)}}
    else
      {:error, why} -> refused(:invalid_input, "#{name}: " <> why)
    end
  end

  defp local(_ctx, name, _args), do: refused(:invalid_input, "#{name}: invalid arguments")

  # a change for the page's buffer: the editor's text, or a builder state checked as sql.build would (its canonical
  # KetQL rides along for the card); the dashboard applies it only when the member accepts
  defp workspace_change(a) do
    summary = a["summary"] |> scalar() |> String.slice(0, 500)

    case {a["text"], a["state"], a["files"]} do
      {text, nil, nil} when is_binary(text) ->
        proposed_text(text, a["dialect"] || "ketql", summary)

      {nil, %{} = state, nil} ->
        proposed_state(state, summary)

      {nil, nil, %{} = files} ->
        proposed_files(files, a, summary)

      _ ->
        {:error,
         "give one of text (the complete query), state (a builder state) or files (UI Kit item files)"}
    end
  end

  defp client_input(name, a, files, delete) do
    input = %{
      "files" => files,
      "delete" => delete,
      "scheme" => if(a["scheme"] == "dark", do: "dark", else: "light"),
      "fixture" => if(is_binary(a["fixture"]), do: String.slice(a["fixture"], 0, 200))
    }

    if name == "ui_preview_snapshot",
      do: Map.put(input, "device", if(a["device"] in @devices, do: a["device"], else: "phone")),
      else: input
  end

  # 19 §12: a UI Kit item's changed files with the check line and the snapshots that show them
  defp proposed_files(files, a, summary) do
    with {:ok, files} <- ws_files(files),
         {:ok, delete} <- ws_paths(a["delete"] || []),
         :ok <-
           if(files == %{} and delete == [],
             do: {:error, "files and delete are both empty"},
             else: :ok
           ) do
      shots = for id <- List.wrap(a["screenshots"]), is_binary(id), do: String.slice(id, 0, 200)

      {:ok,
       %{
         "files" => files,
         "delete" => delete,
         "summary" => summary,
         "checks" => a["checks"] |> scalar() |> String.slice(0, 1_000),
         "screenshots" => Enum.take(shots, 8)
       }}
    end
  end

  defp ws_files(files) when is_map(files) do
    cond do
      map_size(files) > 200 ->
        {:error, "more than 200 files"}

      not Enum.all?(files, fn {p, b} -> is_binary(b) and item_path?(p) end) ->
        {:error, "files must map relative paths inside the item to text"}

      files |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum() > @ws_text_max ->
        {:error, "files are over 256 KiB"}

      true ->
        {:ok, files}
    end
  end

  defp ws_files(_files), do: {:error, "files must be an object of path => content"}

  defp ws_paths(paths) when is_list(paths) and length(paths) <= 200 do
    if Enum.all?(paths, &item_path?/1),
      do: {:ok, paths},
      else: {:error, "delete must list relative paths inside the item"}
  end

  defp ws_paths(_paths), do: {:error, "delete must be a list of at most 200 paths"}

  defp item_path?(p),
    do:
      is_binary(p) and p != "" and byte_size(p) <= 1024 and not String.starts_with?(p, "/") and
        ".." not in String.split(p, "/")

  defp proposed_text(text, dialect, summary) do
    cond do
      String.trim(text) == "" ->
        {:error, "text is empty"}

      byte_size(text) > @ws_text_max ->
        {:error, "text is over 256 KiB"}

      dialect not in @ws_dialects ->
        {:error, "dialect must be one of #{Enum.join(@ws_dialects, ", ")}"}

      true ->
        {:ok, %{"text" => text, "dialect" => dialect, "summary" => summary}}
    end
  end

  defp proposed_state(state, summary) do
    with {:ok, state} <- Builder.cast(state),
         {:ok, query} <- Builder.build(state) do
      {:ok, %{"state" => state, "query" => query, "summary" => summary}}
    else
      {:error, %Error{} = e} -> {:error, "the builder state is invalid: " <> e.message}
    end
  end

  # -- UI blocks (07 §5.11) -----------------------------------------------------------------------------------------

  @doc """
  Checks one model-written UiBlock against the run's stored results (`%{ref => text}`): `{:ok, block}` with only
  the catalog's fields, or `{:error, why}`. Values stay server-held: a data block must name a stored `resultRef`,
  and a stat's `value` (and `deltaPct`) must be a number of that result (07 §5.10 grounding).
  """
  @spec block(term(), %{String.t() => String.t()}) :: {:ok, map()} | {:error, String.t()}
  def block(%{"type" => "chart"} = b, results) do
    viz = b["viz"] || "line"

    with {:ok, ref} <- ref(b, results),
         :ok <- one_of(viz, @vizes, "viz"),
         {:ok, y} <- strings(b["y"] || [], "y") do
      {:ok,
       %{"type" => "chart", "resultRef" => ref, "viz" => viz, "y" => y}
       |> put_string(b, "x")
       |> put_string(b, "breakdown")
       |> put_string(b, "title")}
    end
  end

  def block(%{"type" => "table"} = b, results) do
    with {:ok, ref} <- ref(b, results), {:ok, cols} <- strings(b["columns"] || [], "columns") do
      base = %{"type" => "table", "resultRef" => ref}
      base = if cols == [], do: base, else: Map.put(base, "columns", cols)
      {:ok, put_string(base, b, "title")}
    end
  end

  def block(%{"type" => "stat", "label" => label, "value" => v} = b, results)
      when is_binary(label) and is_number(v) do
    with {:ok, ref} <- ref(b, results),
         :ok <- one_of(b["unit"] || "count", @units, "unit"),
         :ok <- grounded(v, results[ref], "value"),
         :ok <- grounded_delta(b["deltaPct"], results[ref]) do
      {:ok,
       %{
         "type" => "stat",
         "resultRef" => ref,
         "label" => String.slice(label, 0, 200),
         "value" => v
       }
       |> put_value(b, "unit")
       |> put_value(b, "deltaPct")}
    end
  end

  def block(%{"type" => "stat"}, _results),
    do: {:error, "a stat needs a label and a numeric value"}

  def block(%{"type" => "markdown", "text" => t}, _results)
      when is_binary(t) and byte_size(t) <= @max_markdown,
      do: {:ok, %{"type" => "markdown", "text" => safe_markdown(t)}}

  def block(%{"type" => "markdown"}, _results),
    do: {:error, "markdown needs a text of at most #{@max_markdown} bytes"}

  def block(%{"type" => "entity", "kind" => k, "id" => id}, _results)
      when k in @entity_kinds and is_binary(id) and byte_size(id) <= 128,
      do: {:ok, %{"type" => "entity", "kind" => k, "id" => id}}

  def block(%{"type" => "entity"}, _results),
    do: {:error, "an entity needs a kind (#{Enum.join(@entity_kinds, ", ")}) and an id"}

  def block(%{"type" => "script_test"} = b, results) do
    with {:ok, ref} <- ref(b, results), do: {:ok, %{"type" => "script_test", "resultRef" => ref}}
  end

  def block(_b, _results),
    do: {:error, "type must be chart, table, stat, markdown, entity or script_test"}

  # 07 §5.11: no raw HTML, no remote images, no non-http(s) links; the text can carry end-user event data
  @doc false
  def safe_markdown(t) do
    t = Regex.replace(~r/<[^>]*>/, t, "")
    t = t |> String.replace("<", "&lt;") |> String.replace("![", "[")

    t =
      Regex.replace(~r/\[([^\]]*)\]\(([^)]*)\)/, t, fn whole, text, target ->
        if web_link?(target), do: whole, else: text
      end)

    Regex.replace(~r/^[ \t]*\[[^\]]+\]:[ \t]*(\S+).*$/m, t, fn whole, target ->
      if web_link?(target), do: whole, else: ""
    end)
  end

  defp web_link?(target), do: Regex.match?(~r/\A\s*(https?:\/\/|#)/i, target)

  defp ref(%{"resultRef" => ref}, results) when is_binary(ref) do
    if Map.has_key?(results, ref),
      do: {:ok, ref},
      else: {:error, "no stored result #{inspect(String.slice(ref, 0, 40))} in this run"}
  end

  defp ref(_b, _results), do: {:error, "needs a resultRef (res_<n>) of a stored result"}

  defp one_of(v, allowed, field) do
    if v in allowed,
      do: :ok,
      else: {:error, "#{field} must be one of #{Enum.join(allowed, ", ")}"}
  end

  defp strings(list, field) when is_list(list) and length(list) <= 50 do
    if Enum.all?(list, &(is_binary(&1) and byte_size(&1) <= 200)),
      do: {:ok, list},
      else: {:error, "#{field} must be a list of names"}
  end

  defp strings(_list, field), do: {:error, "#{field} must be a list of at most 50 names"}

  defp put_string(block, b, key) do
    case b[key] do
      v when is_binary(v) and v != "" -> Map.put(block, key, String.slice(v, 0, 200))
      _ -> block
    end
  end

  defp put_value(block, b, key) do
    case b[key] do
      nil -> block
      v -> Map.put(block, key, v)
    end
  end

  defp grounded_delta(nil, _text), do: :ok
  defp grounded_delta(d, text) when is_number(d), do: grounded(d, text, "deltaPct")
  defp grounded_delta(_d, _text), do: {:error, "deltaPct must be a number"}

  defp grounded(v, text, field) do
    if Enum.any?(numbers(text), &same?(&1, v)),
      do: :ok,
      else:
        {:error,
         "#{field} #{v} does not appear in the result: take it from the result, never compute it"}
  end

  defp same?(n, v), do: n == v or Float.round(n * 1.0, 2) == Float.round(v * 1.0, 2)

  # every value number of a stored result (not its query stats); ClickHouse encodes 64-bit integers as strings
  defp numbers(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, term} -> term |> collect([]) |> Enum.uniq()
      _ -> []
    end
  end

  defp numbers(_text), do: []

  defp collect(n, acc) when is_number(n), do: [n | acc]

  defp collect(%{} = m, acc),
    do: m |> Map.drop(@not_values) |> Map.values() |> Enum.reduce(acc, &collect/2)

  defp collect(l, acc) when is_list(l), do: Enum.reduce(l, acc, &collect/2)

  defp collect(s, acc) when is_binary(s) and byte_size(s) <= 40 do
    case Float.parse(s) do
      {n, ""} -> [n | acc]
      _ -> acc
    end
  end

  defp collect(_v, acc), do: acc

  # the block a renderer tool's result is drawn as (07 §5.11: `query_insight` emits a chart)
  defp auto_blocks("sql.query", %{"columns" => [_ | _]}, ref),
    do: [%{"type" => "table", "resultRef" => ref}]

  defp auto_blocks("insights.query", %{"kind" => kind} = out, ref) do
    y = for %{"label" => l} <- List.wrap(out["series"]), is_binary(l), do: l
    [%{"type" => "chart", "resultRef" => ref, "viz" => viz(kind), "y" => Enum.take(y, 50)}]
  end

  # a transform returns `{blocks}` whose resultRefs point at its own output, or `{columns, rows}` (02 §10.9)
  defp auto_blocks("insights.transforms.test", out, ref) do
    output = if is_map(out["output"]), do: out["output"], else: out
    own = %{ref => Jason.encode!(output)}

    case output do
      %{"blocks" => [_ | _] = blocks} ->
        for b <- Enum.take(blocks, @max_blocks),
            is_map(b),
            {:ok, clean} <- [block(Map.put(b, "resultRef", ref), own)],
            do: clean

      %{"columns" => [_ | _]} ->
        [%{"type" => "table", "resultRef" => ref}]

      _ ->
        []
    end
  end

  defp auto_blocks(_op, _out, _ref), do: []

  defp viz("trends"), do: "line"
  defp viz("funnel"), do: "funnel"
  defp viz("retention"), do: "retention"
  defp viz(_kind), do: "bar"

  # model input: a map or list here must not crash the run process
  defp scalar(v) when is_binary(v) or is_number(v) or is_boolean(v), do: to_string(v)
  defp scalar(_v), do: ""

  defp non_neg(n, _default) when is_integer(n) and n >= 0, do: n
  defp non_neg(_n, default), do: default

  # -- Ops ----------------------------------------------------------------------------------------------------------

  defp ops_call(ctx, %{"name" => name} = args) when is_binary(name) do
    case catalog().fetch(name) do
      {:ok, _, %{name: "ops.call"}} ->
        refused(:invalid_input, "ops_call cannot call itself")

      {:ok, _, op} ->
        if :agent in op.exposure and catalog().visible?(ctx.actor, op),
          do: by_mode(ctx, op, inner_input(args)),
          else: refused(:forbidden, "#{op.name} is not available to this run")

      :error ->
        refused(:not_found, "no tool named #{inspect(name)}; find one with ops_search")
    end
  end

  defp ops_call(_ctx, _args), do: refused(:invalid_input, "ops_call needs a tool name")

  defp inner_input(args) do
    input = if is_map(args["input"]), do: args["input"], else: %{}

    if is_boolean(args["dry_run"]),
      do: Map.put(input, "dry_run", args["dry_run"]),
      else: input
  end

  # the authoring guards first (07 §5.9); then reads (and simulations the model asks for) always run, the rest by
  # the run mode (moduledoc table)
  defp by_mode(ctx, op, args) do
    case Guards.check(ctx, op, args) do
      :ok ->
        cond do
          writing_read?(op, args) -> propose_or_refuse(ctx, op, args)
          op.name == "ket_peers.op" -> peer_op(ctx, op, args)
          op.risk == :read or (op.dry_run and args["dry_run"] == true) -> run_op(ctx, op, args)
          true -> write(ctx.run.mode, ctx, op, args)
        end

      {:error, %Error{} = e} ->
        {:done, Map.put(error_result(e), "ms", 0)}
    end
  end

  # its risk is that of the peer's Op (21 §9.3): one that writes stops at the Ops gate, and is a card in every mode
  # that can hold one
  defp peer_op(%{run: %{mode: mode}} = ctx, op, args) do
    case run_op(ctx, op, args) do
      {:done, %{"code" => "confirmation_required"}} when mode in [:ask, :dry_run] ->
        refused(
          :forbidden,
          "this run is in #{mode} mode: #{args["op"]} would change something on the other Ket instance"
        )

      {:done, %{"code" => "confirmation_required"}} ->
        with {:pending, p} <- propose(ctx, op, args), do: {:pending, Map.put(p, "risk", "write")}

      done ->
        done
    end
  end

  # a scratch run is a read Op, but with `allow_writes` its script may change anything the member may (08 §13), and
  # the legal helper saves its draft with `save` (22 §17): never without the member, so they are a card in every mode
  # that can hold one
  defp writing_read?(%{name: "scripts.scratch_run"}, %{"allow_writes" => true}), do: true
  defp writing_read?(%{name: "legal_assist.run"}, %{"save" => true}), do: true
  defp writing_read?(_op, _args), do: false

  defp propose_or_refuse(%{run: %{mode: mode}}, op, _args) when mode in [:ask, :dry_run],
    do:
      refused(
        :forbidden,
        "this run is in #{mode} mode: #{op.name} with #{write_flag(op)} would change something; run it without"
      )

  # the member's approval of the card is the production confirmation the scratch needs (03 §22); the card reads as
  # the write it is, not as the read Op it runs
  defp propose_or_refuse(ctx, op, args) do
    args = if op.name == "scripts.scratch_run", do: Map.put(args, "confirm", true), else: args

    case propose(ctx, op, args) do
      {:pending, p} -> {:pending, Map.put(p, "risk", "write")}
      done -> done
    end
  end

  defp write_flag(%{name: "scripts.scratch_run"}), do: "allow_writes"
  defp write_flag(_op), do: "save"

  defp write(:ask, _ctx, op, _args),
    do: refused(:forbidden, "this run is in ask mode: #{op.name} would change something")

  defp write(:dry_run, ctx, %{dry_run: true} = op, args),
    do: run_op(ctx, op, Map.put(args, "dry_run", true))

  defp write(:dry_run, _ctx, op, _args),
    do: refused(:unsupported_feature, "#{op.name} cannot be simulated, and this run is a dry run")

  # 07 §5.7: auto applies only W Ops with `confirm: :never` (or `:production`, which a non-production env does not
  # trigger: the 07 §4.7 gate in `Ket.Ops`); anything else confirm-marked becomes a proposal. The Ops gate still
  # wants a human for some (a project-wide Op counts as production): those become cards too
  defp write(:auto, %{production: false} = ctx, %{risk: :write, confirm: c} = op, args)
       when c in [:never, :production] do
    case run_op(ctx, op, args) do
      {:done, %{"code" => "confirmation_required"}} -> propose(ctx, op, args)
      done -> done
    end
  end

  defp write(_mode, ctx, op, args), do: propose(ctx, op, args)

  @doc false
  # runs an Op as the run's agent actor
  def run_op(ctx, op, args) do
    {r, _result, _args} = run_raw(ctx, op, args, [])
    r
  end

  # `{tool result, Ket.Ops.run/4 result, the arguments with the run's defaults}`; `opts` reach `Ket.Ops.run/4`
  defp run_raw(ctx, op, args, opts) do
    args = defaults(op, ctx, args)
    t0 = System.monotonic_time(:millisecond)
    result = run_or_replay(op, ctx.actor, args, opts)
    ms = System.monotonic_time(:millisecond) - t0
    {format(ctx, op, args, result, ms), result, args}
  end

  defp format(ctx, op, args, result, ms) do
    case result do
      {:ok, out} ->
        {:done, r} = stored(ctx, op, out, ms)

        case Guards.evidence(op, args, out) do
          [] -> {:done, r}
          ev -> {:done, Map.put(r, "evidence", ev)}
        end

      {:error, %Error{} = e} ->
        {:done, Map.put(error_result(e), "ms", ms)}

      {:error, _} ->
        {:done, Map.put(error_result(Error.new(:internal, "the tool failed")), "ms", ms)}
    end
  end

  # agent evals (07 §6) replay recorded results of read Ops that need ClickHouse: `config :ket, Ket.Agent.Tools,
  # replay: %{"sql.query" => output}`; never set outside tests, and never for an Op that changes something. A list
  # answers one call at a time in the run's process (the last one repeats), `{"$error": {code, message, details}}`
  # is an error (15 §8.3 "iterate on an error"). The branch exists only in the test build, so no config can reach
  # it in a release
  if Mix.env() == :test do
    defp run_or_replay(op, actor, args, opts),
      do: replayed(op) || ops().run(op.name, actor, args, opts)

    defp replayed(%{risk: :read, name: name}) do
      case Application.get_env(:ket, __MODULE__, [])[:replay] do
        %{^name => out} -> replayed(name, out)
        _ -> nil
      end
    end

    defp replayed(_op), do: nil

    defp replayed(name, [_ | _] = outs) do
      n = Process.get({__MODULE__, name}, 0)
      Process.put({__MODULE__, name}, n + 1)
      replayed(name, Enum.at(outs, min(n, length(outs) - 1)))
    end

    defp replayed(_name, %{"$error" => e}),
      do:
        {:error, Error.new(String.to_existing_atom(e["code"]), e["message"], e["details"] || %{})}

    defp replayed(_name, out), do: {:ok, out}
  else
    defp run_or_replay(op, actor, args, opts), do: ops().run(op.name, actor, args, opts)
  end

  # -- proposals (07 §5.7, #111) ------------------------------------------------------------------------------------

  @preview_max 64_000
  @card_ttl 24 * 3600

  # a change waiting for the member: an `action_proposals` card with the Op's dry run when it has one
  defp propose(ctx, op, args) do
    preview = if op.dry_run, do: preview(ctx, op, args)
    policy = if op.risk == :irreversible, do: :card_typed, else: :card

    attrs = %{
      tool: op.name,
      op: op,
      args: args,
      target: %{org_id: ctx.run.org_id, project_id: ctx.run.project_id, env_id: ctx.run.env_id},
      policy: policy,
      dry_run: preview || %{},
      source: :agent,
      run_id: ctx.run.id,
      call_id: ctx[:call_id],
      ttl: @card_ttl
    }

    case proposals().create(ctx.actor, attrs) do
      {:ok, p} ->
        {:pending,
         %{
           "proposal_id" => p.id,
           "op" => op.name,
           "input" => args,
           "risk" => to_string(op.risk),
           "policy" => to_string(policy),
           "dry_run" => preview,
           "undo" => undo_kind(op),
           "expires_at" => DateTime.to_iso8601(p.expires_at)
         }}

      {:error, %Error{} = e} ->
        {:done, Map.put(error_result(e), "ms", 0)}
    end
  end

  # the Op's own simulation (its `changes` / diff), kept small; nil when it fails
  defp preview(ctx, op, args) do
    case ops().run(op.name, ctx.actor, defaults(op, ctx, Map.put(args, "dry_run", true)), []) do
      {:ok, out} ->
        out = catalog().json(out)
        if byte_size(Jason.encode!(out)) > @preview_max, do: %{"truncated" => true}, else: out

      {:error, _} ->
        nil
    end
  end

  @doc "How an Op's change is undone (07 §5.7): `inverse`, `soft_delete`, `none` or `irreversible`."
  def undo_kind(%{undo: {:inverse, _}}), do: "inverse"
  def undo_kind(%{undo: u}) when u in [:soft_delete, :irreversible], do: Atom.to_string(u)
  def undo_kind(_op), do: "none"

  @doc """
  Applies pending call `call` (its card approved by the member): claims the proposal for these arguments, runs the
  Op as the agent with it, records the outcome and the inverse call. Returns `{result, undo | nil}`.
  """
  @spec apply_call(map(), map()) :: {map(), map() | nil}
  def apply_call(ctx, %{"proposal_id" => id, "input" => args}) do
    with {:ok, p} <- proposals().fetch(id),
         {:ok, op} <- fetch_op(p.op),
         {:ok, p} <- proposals().claim(p, ctx.actor, proposals().digest(args)) do
      {{:done, r}, result, full} = run_raw(ctx, op, args, proposal: p)
      proposals().finish(p, result)
      undo = applied_undo(op, full, result)
      if undo, do: proposals().set_undo(p.id, undo)
      {r, undo}
    else
      {:error, %Error{} = e} -> {Map.put(error_result(e), "ms", 0), nil}
    end
  end

  defp applied_undo(op, args, {:ok, out}), do: inverse(op, args, out)
  defp applied_undo(_op, _args, _result), do: nil

  @doc """
  Reverts applied proposal `p` of this run for `member`: a new card for the inverse call (`undo_of`), approved by
  the member's click, applied as the agent; the original becomes `undone`. Returns `{:ok, result}` or an error.
  """
  @spec undo(map(), struct(), Ket.Actor.t()) :: {:ok, map()} | {:error, Error.t()}
  def undo(ctx, p, member) do
    with {:ok, name, input} <- undo_call(p),
         {:ok, op} <- fetch_op(name),
         {:ok, u} <-
           proposals().create(ctx.actor, %{
             tool: name,
             op: op,
             args: input,
             target: %{org_id: p.org_id, project_id: p.project_id, env_id: p.env_id},
             policy: undo_policy(p),
             source: :agent,
             run_id: p.run_id,
             call_id: p.call_id,
             undo_of: p.id
           }),
         {:ok, _} <- proposals().decide(member, p.org_id, u.id, :approve, "undo of #{p.id}") do
      {r, _} = apply_call(ctx, %{"proposal_id" => u.id, "input" => input})
      if r["ok"], do: proposals().mark_undone(p.id)
      {:ok, Map.put(r, "undo_proposal_id", u.id)}
    end
  end

  @doc """
  The card policy an undo of `p` runs under: `:card_typed` when its inverse Op is destructive or irreversible (the
  member types the environment slug, as for an irreversible card), else `:card`.
  """
  @spec undo_policy(map()) :: :card | :card_typed
  def undo_policy(%{undo: %{"op" => name}}) do
    if undo_risk(name) in ["destructive", "irreversible"], do: :card_typed, else: :card
  end

  def undo_policy(_p), do: :card

  @doc "The risk of Op `name` (an undo's inverse) as a string; `write` when it is unknown."
  @spec undo_risk(String.t()) :: String.t()
  def undo_risk(name) do
    case fetch_op(name) do
      {:ok, op} -> Atom.to_string(op.risk)
      {:error, _} -> "write"
    end
  end

  defp undo_call(%{status: :applied, undo: %{"op" => name, "input" => input}}),
    do: {:ok, name, input}

  defp undo_call(%{status: :undone}),
    do: {:error, Error.new(:conflict, "this change was already undone")}

  defp undo_call(_p),
    do: {:error, Error.new(:unsupported_feature, "this change cannot be undone")}

  @doc "Pending cards the member answered otherwise (a message, a cancel)."
  def withdraw(ids, note), do: proposals().withdraw(ids, note)

  @doc "The proposal `id` (any run; callers check it belongs to theirs)."
  def proposal(id), do: proposals().fetch(id)

  @doc "A member's decision on a card (`Ket.Ops.Proposals.decide/5`: their own card, the Op's permission)."
  def decide(member, org_id, id, decision, note),
    do: proposals().decide(member, org_id, id, decision, note)

  defp fetch_op(name) do
    case ops().fetch(name) do
      {:ok, op} -> {:ok, op}
      :error -> {:error, Error.new(:not_found, "unknown op #{inspect(name)}")}
    end
  end

  # the inverse `{op, input}` (07 §5.7 undo): the inverse Op's input fields taken from the applied call's arguments,
  # else from its output (`id`, `key`…); `:soft_delete` restores with `<resource>.restore`
  defp inverse(%{undo: {:inverse, name}}, args, out), do: inverse_call(name, args, out)

  defp inverse(%{undo: :soft_delete, name: n}, args, out),
    do: inverse_call(hd(String.split(n, ".")) <> ".restore", args, out)

  defp inverse(_op, _args, _out), do: nil

  defp inverse_call(name, args, out) do
    case fetch_op(name) do
      {:ok, inv} ->
        out = if is_map(out), do: catalog().json(out), else: %{}
        %{"op" => name, "input" => inverse_input(inv, args, out)}

      {:error, _} ->
        nil
    end
  end

  defp inverse_input(inv, args, out) do
    for {k, _} <- inv.input.schema().properties || %{},
        k = Atom.to_string(k),
        k != "dry_run",
        v = Map.get(args, k, Map.get(out, k)),
        v != nil,
        into: %{},
        do: {k, v}
  end

  # the run's org, project and environment are the defaults of tools that take them (07 §5.1)
  defp defaults(op, ctx, args) do
    props = op.input.schema().properties || %{}
    run = ctx.run

    args
    |> then(&catalog().defaults(op, ctx.actor, &1))
    |> put_new(props, :org_id, run.org_id)
    |> put_new(props, :project_id, run.project_id)
    |> put_new(props, :env_id, run.env_id)
  end

  defp put_new(args, props, key, value) do
    if Map.has_key?(props, key), do: Map.put_new(args, Atom.to_string(key), value), else: args
  end

  defp stored(ctx, op, out, ms) do
    json = catalog().json(out)
    text = Jason.encode!(json)
    size = String.length(text)
    summary = "#{op.name}: ok"
    render = op.name in @renderers
    ref = "res_#{ctx.next_ref}"
    blocks = if render, do: auto_blocks(op.name, json, ref), else: []

    cond do
      byte_size(text) > @stored_max ->
        content =
          untrusted(op.name, String.slice(text, 0, @digest_chars)) <>
            "
[truncated: #{size} characters, too large to store: narrow the query (fewer rows or columns)]"

        {:done, %{"ok" => true, "content" => content, "summary" => summary, "ms" => ms}}

      size > @inline_max ->
        content =
          untrusted(op.name, String.slice(text, 0, @digest_chars)) <>
            "\n[truncated: #{size} characters; stored as #{ref}, read more with result_get]"

        {:done, handle(content, summary, ms, ref, text, blocks)}

      render ->
        content =
          untrusted(op.name, text) <>
            "\n[stored as #{ref}: show it with ui_render, resultRef #{ref}]"

        {:done, handle(content, summary, ms, ref, text, blocks)}

      true ->
        {:done,
         %{"ok" => true, "content" => untrusted(op.name, text), "summary" => summary, "ms" => ms}}
    end
  end

  defp handle(content, summary, ms, ref, text, blocks) do
    r = %{
      "ok" => true,
      "content" => content,
      "summary" => summary,
      "ms" => ms,
      "result_ref" => ref,
      "stored" => text
    }

    if blocks == [], do: r, else: Map.put(r, "blocks", blocks)
  end

  # `<` only occurs inside JSON strings here, so < keeps the JSON valid and the data cannot close the block
  defp untrusted(source, text),
    do:
      ~s(<untrusted source="#{source}">) <> String.replace(text, "<", "\\u003c") <> "</untrusted>"

  defp error_result(%Error{} = e) do
    details =
      if e.details in [nil, %{}], do: "", else: " " <> Jason.encode!(catalog().json(e.details))

    %{
      "ok" => false,
      "content" => "error #{e.code}: #{e.message}#{details}",
      "summary" => "#{e.code}: #{e.message}",
      "code" => to_string(e.code)
    }
  end

  defp refused(code, message),
    do: {:done, Map.put(error_result(Error.new(code, message)), "ms", 0)}

  defp done(ok, content, summary, ms),
    do: {:done, %{"ok" => ok, "content" => content, "summary" => summary, "ms" => ms}}

  # runtime references (see the moduledoc)
  defp catalog, do: Module.concat(["Ket", "Ops", "Catalog"])
  defp proposals, do: Module.concat(["Ket", "Ops", "Proposals"])
  defp ops, do: Module.concat(["Ket", "Ops"])
end
