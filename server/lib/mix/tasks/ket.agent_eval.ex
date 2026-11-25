defmodule Mix.Tasks.Ket.AgentEval do
  @shortdoc "Run the agent eval suite: replay the cassettes ($0), or live with a developer key"
  @moduledoc """
  `mix ket.agent_eval [--only <globs>] [--rehash] [--baseline]` replays the agent eval cases of
  `bench/agent-evals/` against their recorded cassettes through bench/mock-provider: no model provider, no key, $0
  (07 §6, OD-72). It is the same suite `mix test` runs (`server/test/agent_eval/agent_eval_test.exs`).

  `mix ket.agent_eval --live [--record] [--only <globs>] [--model-mode smart|fast] [--target <type>/<model>]
  [--max-usd 5] [--yes]` runs the cases against a real provider with the key in `KET_EVAL_PROVIDER_KEY` (manual only,
  never in CI). It prints a cost ceiling (the selected cases' `limits.max_cost_micros`) and asks before starting;
  `--max-usd` stops starting new cases once that much was spent (default 5). `--target` is the provider's api type and
  optionally a model (`anthropic`, `openai/sol-6.2`, `google`, `openrouter/<model>`); without a model the OD-66
  defaults apply. `--record` rewrites the cassettes of the cases it ran; the report goes to
  `bench/agent-evals/report/<date>-<target>.json`. Commit both.

  `--only` takes comma-separated globs over case ids (`flags/*`, `safety/**`). `--rehash` rewrites the request hashes
  of replayed, passing cassettes (for hand-written cassettes and deliberate prompt changes whose recorded answers
  still hold; in safety and injection it only fills missing hashes, a stale one needs `--live --record`);
  `--baseline` rewrites `bench/agent-evals/baseline.json` from this run.
  """
  use Mix.Task
  use Boundary, deps: []

  @switches [
    live: :boolean,
    record: :boolean,
    rehash: :boolean,
    baseline: :boolean,
    only: :string,
    model_mode: :string,
    target: :string,
    max_usd: :float,
    yes: :boolean
  ]
  @cases Path.expand("../../../../bench/agent-evals/cases", __DIR__)
  @default_case_micros 300_000

  @impl true
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    if opts[:model_mode] not in [nil, "smart", "fast"],
      do: Mix.raise("--model-mode is smart or fast")

    if opts[:live], do: confirm_live!(opts)

    env = [
      {"KET_EVAL_LIVE", flag(opts[:live])},
      {"KET_EVAL_RECORD", flag(opts[:record])},
      {"KET_EVAL_REHASH", flag(opts[:rehash])},
      {"KET_EVAL_BASELINE", flag(opts[:baseline])},
      {"KET_EVAL_ONLY", opts[:only]},
      {"KET_EVAL_MODEL_MODE", opts[:model_mode]},
      {"KET_EVAL_TARGET", opts[:target]},
      {"KET_EVAL_MAX_USD", opts[:max_usd] && to_string(opts[:max_usd])}
    ]

    for {k, v} <- env, v, do: System.put_env(k, v)
    Mix.Task.run("test", ["test/agent_eval/agent_eval_test.exs", "--include", "agent_eval"])
  end

  defp flag(true), do: "1"
  defp flag(_), do: nil

  defp confirm_live!(opts) do
    if System.get_env("KET_EVAL_PROVIDER_KEY") in [nil, ""],
      do: Mix.raise("--live needs your provider key in KET_EVAL_PROVIDER_KEY")

    files =
      [@cases, "**", "*.yaml"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.filter(&selected?(case_id(&1), opts[:only]))

    ceiling =
      Enum.sum(
        for f <- files do
          case Regex.run(~r/max_cost_micros:\s*(\d+)/, File.read!(f)) do
            [_, n] -> String.to_integer(n)
            nil -> @default_case_micros
          end
        end
      )

    cap = opts[:max_usd] || 5.0

    Mix.shell().info(
      "live agent evals: #{length(files)} case(s), at most $#{Float.round(ceiling / 1_000_000, 2)} " <>
        "by their limits; spending stops at $#{cap} (--max-usd). Target: #{opts[:target] || "OD-66 default"}."
    )

    unless opts[:yes] || Mix.shell().yes?("Start the live run on your key?"),
      do: Mix.raise("aborted")
  end

  defp case_id(path), do: path |> Path.relative_to(@cases) |> Path.rootname()

  @doc "Whether case `id` matches the comma-separated `--only` globs (`*` within a segment, `**` across); nil = all."
  @spec selected?(String.t(), String.t() | nil) :: boolean()
  def selected?(_id, nil), do: true
  def selected?(_id, ""), do: true

  def selected?(id, globs) do
    globs
    |> String.split(",", trim: true)
    |> Enum.any?(fn g ->
      re =
        g
        |> String.trim()
        |> Regex.escape()
        |> String.replace("\\*\\*", ".*")
        |> String.replace("\\*", "[^/]*")

      Regex.match?(~r/\A#{re}\z/, id)
    end)
  end
end
