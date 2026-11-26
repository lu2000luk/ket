defmodule Ket.Agent.Workspace do
  @moduledoc """
  The dashboard workspace a member message carries (08 §13 agent helpers): the scratch in the scratchpad or the
  script files open in the script editor, with how the agent changes them. It reaches the model as a
  `<workspace>` block after the message (the member's own code, not untrusted data); the dashboard reads the
  agent's tool calls back (the source of each `scripts.scratch_run`, the files of each approved
  `script_versions.create`) to update the editor.

  Shapes (string keys, as the `msg.user` payload keeps them):

    * `%{"kind" => "scratch", "source", "lang", "allow_writes", "context" => %{"kind", "id"}}`
    * `%{"kind" => "script", "script_id", "slug", "branch", "files" => %{path => text}, "entry"}`
  """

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

  def text(_ws), do: nil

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
