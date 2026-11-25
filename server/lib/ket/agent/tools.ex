defmodule Ket.Agent.Tools do
  @moduledoc """
  The tools a run offers its model and how a call runs (07 §5.5, §5.7, A1). Tools are the Op registry
  (`Ket.Ops.Catalog`, the MCP tool definitions as OpenAI functions) plus the agent-local tools `agent_plan`,
  `agent_ask` and `result_get` (§3.11). The array is fixed for the run, in a stable order for prompt caching:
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

  A pending call waits for the member (the run goes `awaiting_approval`); a call the model makes with
  `dry_run: true` on an Op that supports it always runs. `ops_call` is judged by the Op it calls. A result over
  16 000 characters is stored as a result handle (`res_<n>`) and the model gets its start plus the ref.
  Op results reach the model wrapped in `<untrusted source="<op>">` (07 §5.14).

  `Ket.Ops` and its catalog are called at runtime (`Module.concat`), as the scripts bridge does: the Ops boundary
  depends on this one for the `agent.*` Ops.
  """
  alias Ket.Agent.Guards
  alias Ket.Error

  @inline_max 16_000
  @digest_chars 4_000
  @page_max 16_000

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
    }
  ]

  @doc "The agent-local tool names."
  def local_names, do: Enum.map(@local, & &1["name"])

  @doc """
  The run's tools: `{tools, index}`, `tools` the OpenAI Chat `tools` array, `index` `%{name => :local | op}`.
  """
  @spec definitions(atom(), Ket.Actor.t()) :: {[map()], %{String.t() => :local | map()}}
  def definitions(mode, actor) do
    ops =
      for t <- catalog().tools(),
          {:ok, _, op} = catalog().fetch(t["name"]),
          offered?(op, mode, actor),
          do: {t, op}

    ops = Enum.sort_by(ops, fn {t, op} -> {group(op), to_string(op.toolset), t["name"]} end)

    tools =
      Enum.map(@local, &function/1) ++
        Enum.map(ops, fn {t, _} ->
          function(%{
            "name" => t["name"],
            "description" => t["description"],
            "parameters" => t["inputSchema"]
          })
        end)

    index =
      Map.merge(
        Map.new(@local, &{&1["name"], :local}),
        Map.new(ops, fn {t, op} -> {t["name"], op} end)
      )

    {tools, index}
  end

  defp offered?(op, mode, actor) do
    :agent in op.exposure and (op.core or op.toolset in [:meta, :docs]) and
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
    * `{:pending, %{op, input, risk}}` — needs the member's approval
    * `{:ask, %{text, choices, allow_free_text}}` — `agent_ask`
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

  defp local(_ctx, name, _args), do: refused(:invalid_input, "#{name}: invalid arguments")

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
        if op.risk == :read or (op.dry_run and args["dry_run"] == true),
          do: run_op(ctx, op, args),
          else: write(ctx.run.mode, ctx, op, args)

      {:error, %Error{} = e} ->
        {:done, Map.put(error_result(e), "ms", 0)}
    end
  end

  defp write(:ask, _ctx, op, _args),
    do: refused(:forbidden, "this run is in ask mode: #{op.name} would change something")

  defp write(:dry_run, ctx, %{dry_run: true} = op, args),
    do: run_op(ctx, op, Map.put(args, "dry_run", true))

  defp write(:dry_run, _ctx, op, _args),
    do: refused(:unsupported_feature, "#{op.name} cannot be simulated, and this run is a dry run")

  # 07 §5.7: auto applies only W Ops with `confirm: :never` (or `:production`, which a non-production env does not
  # trigger: the 07 §4.7 gate in `Ket.Ops`); anything else confirm-marked becomes a proposal
  defp write(:auto, %{production: false} = ctx, %{risk: :write, confirm: c} = op, args)
       when c in [:never, :production],
       do: run_op(ctx, op, args)

  defp write(_mode, _ctx, op, args),
    do: {:pending, %{"op" => op.name, "input" => args, "risk" => to_string(op.risk)}}

  @doc false
  # runs an Op as the run's agent actor (also for #111's approved proposals)
  def run_op(ctx, op, args) do
    args = defaults(op, ctx, args)
    t0 = System.monotonic_time(:millisecond)
    result = ops().run(op.name, ctx.actor, args, [])
    ms = System.monotonic_time(:millisecond) - t0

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
    text = out |> catalog().json() |> Jason.encode!()
    size = String.length(text)
    summary = "#{op.name}: ok"

    if size > @inline_max do
      ref = "res_#{ctx.next_ref}"

      content =
        untrusted(op.name, String.slice(text, 0, @digest_chars)) <>
          "\n[truncated: #{size} characters; stored as #{ref}, read more with result_get]"

      {:done,
       %{
         "ok" => true,
         "content" => content,
         "summary" => summary,
         "ms" => ms,
         "result_ref" => ref,
         "stored" => text
       }}
    else
      {:done,
       %{"ok" => true, "content" => untrusted(op.name, text), "summary" => summary, "ms" => ms}}
    end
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
  defp ops, do: Module.concat(["Ket", "Ops"])
end
