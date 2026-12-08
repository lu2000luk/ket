defmodule Ket.Agent.Workspace do
  @moduledoc """
  The dashboard workspace a member message carries (08 §13 agent helpers, 15 §8.2): the scratch in the scratchpad,
  the script files open in the script editor, the SQL editor's query or the query builder's state, with how the
  agent changes them. It reaches the model as a
  `<workspace>` block after the message (the member's own code, not untrusted data); the dashboard reads the
  agent's tool calls back (the source of each `scripts.scratch_run`, the files of each approved
  `script_versions.create`) to update the editor.

  Shapes (string keys, as the `msg.user` payload keeps them):

    * `%{"kind" => "scratch", "source", "lang", "allow_writes", "context" => %{"kind", "id"}}`
    * `%{"kind" => "script", "script_id", "slug", "branch", "files" => %{path => text}, "entry"}`
    * `%{"kind" => "sql", "query", "dialect", "selection", "error", "last_result_meta"}`
    * `%{"kind" => "query_builder", "state", "generated_query", "error"}`
    * `%{"kind" => "ui_kit", "project_id", "item", "path", "ui_kind", "branch", "entry", "files", "preview",
      "problems", "site_image"}` (19 §12): `preview` true when the editor can run the dashboard-side tools
      `ui_preview_snapshot` and `ui_a11y_check`; `site_image` a screenshot of the customer's site to match, sent
      to the model as an image

  The SQL and UI Kit kinds change only through `workspace_propose` (a card the member accepts into the page); the agent's own
  queries run read-only as the member.
  """

  @dialects ~w(ketql clickhouse duckdb doris)
  @sql_tools "Read the schema with sql_schema; check a query with sql_translate and sql_estimate and look up values " <>
               "with sql_column_values (through ops_call); run it with sql_query, read-only as the member (its rows " <>
               "come back to you; show them with ui_render)."
  @accept_rule "The member sees the diff against the page and accepts it or rejects it; the run waits for the " <>
                 "answer. Accepting changes only the page: nothing is saved or run. After an accept, run the query " <>
                 "with sql_query when the member wants results; on an error, fix it and propose again. Saving it " <>
                 "as an insight, adding it to a dashboard or scheduling it stay ordinary proposals."

  @doc "The text block for workspace `ws`, or nil for anything else."
  @spec text(term()) :: String.t() | nil
  def text(%{"kind" => "scratch"} = ws) do
    lang = if ws["lang"] == "js", do: "js", else: "ts"
    writes = ws["allow_writes"] == true
    source = ws["source"] || ""
    f = fence(source)

    """
    <workspace kind="scratch" lang="#{lang}">
    The member is in the scratchpad: a script body run once as them (top-level await, `return` gives the result, \
    utils.scratchpad.user(id) / .event / .flag / .cohort / .insight / .crash / .session load entities, \
    utils.scratchpad.current() the context). To write or change the scratch, call ops_call with name \
    scripts.scratch_run and input {source: <the complete new source>, lang: "#{lang}"#{context_arg(ws)}}: the \
    dashboard puts the source you run into the member's editor and shows its console. Then read the run's events \
    with ops_call scripts.scratch_stream {run_id, wait_ms: 15000}; on an error or a wrong result fix the source and \
    run it again (at most 5 runs), then say what the scratch does and what it returned.
    #{writes_rule(writes)}
    Current source:
    #{f}#{lang}
    #{source}
    #{f}
    </workspace>
    """
  end

  def text(%{"kind" => "script"} = ws) do
    files = if is_map(ws["files"]), do: ws["files"], else: %{}
    name = ws["slug"] || ws["script_id"] || "the script"

    listing =
      files
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("\n", fn {path, body} -> "--- #{path}\n```\n#{body}\n```" end)

    """
    <workspace kind="script" script_id="#{ws["script_id"]}" branch="#{ws["branch"]}">
    The member has script #{name} open in the script editor; the files below are the editor's buffer (it may hold \
    unsaved edits). To change the script: type-check the complete files with scripts_typecheck, then propose them \
    with script_versions_create {script_id: "#{ws["script_id"]}", files, message}; the member sees the diff against \
    the buffer and, by approving the card, accepts it into the editor. Test the new version with scripts_test_cases \
    (sampled events, recorded invocations or fixtures) and report the result; propose scripts_deploy only after a \
    passing test, and only when the member asked for a deploy.
    Files (entry #{ws["entry"] || "index.ts"}):
    #{listing}
    </workspace>
    """
  end

  def text(%{"kind" => "sql"} = ws) do
    query = str(ws["query"])
    dialect = if ws["dialect"] in @dialects, do: ws["dialect"], else: "ketql"
    f = fence(query)

    """
    <workspace kind="sql" dialect="#{dialect}">
    The member has the SQL editor open; the query below is the editor's buffer (it may hold unsaved edits). \
    #{@sql_tools}
    To change the editor, call workspace_propose {text: <the complete new query>, dialect: "#{dialect}", summary}.
    #{@accept_rule}
    #{selection(ws["selection"])}#{error_line(ws["error"])}#{result_line(ws["last_result_meta"])}Current query:
    #{f}sql
    #{query}
    #{f}
    </workspace>
    """
  end

  def text(%{"kind" => "query_builder"} = ws) do
    state = if is_map(ws["state"]), do: Jason.encode!(ws["state"]), else: "{}"
    query = str(ws["generated_query"])
    f = fence(state <> query)

    """
    <workspace kind="query_builder">
    The member has the visual query builder open; its state is below (the sql_build format), with the KetQL it \
    builds. #{@sql_tools}
    To change the builder, call workspace_propose {state: <the complete new builder state>, summary}; a query the \
    builder cannot express goes to the SQL editor instead: workspace_propose {text, dialect: "ketql", summary}.
    #{@accept_rule}
    #{error_line(ws["error"])}Builder state:
    #{f}json
    #{state}
    #{f}
    Generated KetQL:
    #{f}sql
    #{query}
    #{f}
    </workspace>
    """
  end

  def text(%{"kind" => "ui_kit"} = ws) do
    files = if is_map(ws["files"]), do: ws["files"], else: %{}
    path = str(ws["path"])
    kind = str(ws["ui_kind"])

    listing =
      files
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("\n", fn {p, body} ->
        f = fence(body)
        "--- #{p}\n#{f}\n#{body}\n#{f}"
      end)

    """
    <workspace kind="ui_kit" project_id="#{ws["project_id"]}" item="#{path}" ui_kind="#{kind}" branch="#{ws["branch"]}">
    The member has UI Kit item #{path} (a #{kind}) open in the UI Kit editor; the files below are the editor's \
    buffer (it may hold unsaved edits), paths relative to the item. Starters: ops_call ui_kit.starters \
    {project_id, kind: "#{kind}"}. Compile: ops_call ui_kit.compile {project_id: "#{ws["project_id"]}", \
    item: "#{path}", ref: "#{ws["branch"]}", files: [{path, content}, ...]} with every file you change (delete: true \
    removes one); fix every error diagnostic and compile again.
    #{ui_tools(ws["preview"] == true)}
    Then propose the result with workspace_propose {files: {path: complete new content} for the changed and new \
    files, delete: [paths], summary, checks: the check result in one line, screenshots: the ids of the \
    snapshots that show it (a snapshot result starts "screenshot <id>:")}. The member sees the diff and the screenshots and accepts it into the editor (nothing \
    is saved: Save commits it). Fix rounds: at most 3; then propose what you have and say what still fails.
    #{problems(ws["problems"])}Files (entry #{ws["entry"] || "index.tsx"}):
    #{listing}
    </workspace>
    """
  end

  def text(_ws), do: nil

  @doc "`v` when it is a base64 PNG, JPEG or WebP data URL of at most 2 MB (a screenshot), else nil."
  @spec image(term()) :: String.t() | nil
  def image(v) when is_binary(v) and byte_size(v) <= 2_000_000 do
    if Regex.match?(~r"\Adata:image/(png|jpeg|webp);base64,[A-Za-z0-9+/=]+\z", v), do: v
  end

  def image(_v), do: nil

  defp ui_tools(true),
    do:
      "The editor is open, so you can see the UI: ui_preview_snapshot {files, device, scheme, fixture} renders " <>
        "the buffer with your changed files over it and returns a screenshot; ui_a11y_check {files, scheme} runs " <>
        "the accessibility checks (contrast, target size, names, alt text, dialog labels, focus trap, reduced " <>
        "motion) inside the preview. After a clean compile, snapshot light and dark at phone and desktop and run " <>
        "the check in both schemes; fix what looks wrong or fails."

  defp ui_tools(_),
    do:
      "No preview is open: the compile diagnostics (kind contract, budget, tsc) are the checks; screenshots are " <>
        "not available."

  defp problems([_ | _] = ps) do
    lines =
      ps
      |> Enum.filter(&is_binary/1)
      |> Enum.take(50)
      |> Enum.map_join("\n", &("- " <> String.slice(&1, 0, 500)))

    "Problems the editor shows now:\n#{lines}\n"
  end

  defp problems(_ps), do: ""

  defp str(s) when is_binary(s), do: s
  defp str(_s), do: ""

  defp selection(s) when is_binary(s) and s != "" do
    f = fence(s)
    "Selected text:\n#{f}sql\n#{String.slice(s, 0, 8_000)}\n#{f}\n"
  end

  defp selection(_s), do: ""

  defp error_line(%{"message" => m} = e) when is_binary(m),
    do: "Last error#{position(e)}: #{String.slice(m, 0, 2_000)}\n"

  defp error_line(m) when is_binary(m) and m != "",
    do: "Last error: #{String.slice(m, 0, 2_000)}\n"

  defp error_line(_e), do: ""

  defp position(%{"line" => l, "column" => c}) when is_integer(l) and is_integer(c),
    do: " (line #{l}, column #{c})"

  defp position(%{"line" => l}) when is_integer(l), do: " (line #{l})"
  defp position(_e), do: ""

  defp result_line(%{} = meta) when map_size(meta) > 0,
    do: "Last result: #{meta |> Jason.encode!() |> String.slice(0, 2_000)}\n"

  defp result_line(_meta), do: ""

  # a fence longer than any backtick run in `body`, so pasted text cannot close the block early
  defp fence(body) do
    longest =
      ~r/`+/
      |> Regex.scan(to_string(body))
      |> Enum.map(&byte_size(hd(&1)))
      |> Enum.max(fn -> 0 end)

    String.duplicate("`", max(3, longest + 1))
  end

  defp context_arg(%{"context" => %{"kind" => k, "id" => id}})
       when is_binary(k) and is_binary(id),
       do: ~s(, context: {kind: "#{k}", id: "#{id}"})

  defp context_arg(_ws), do: ""

  defp writes_rule(true),
    do:
      "Writes: the member allowed them. Keep runs read-only unless the task needs a change; then pass " <>
        "allow_writes: true, which makes the run a card the member approves first."

  defp writes_rule(false),
    do: "Writes: not allowed. Keep every run read-only (no allow_writes)."
end
