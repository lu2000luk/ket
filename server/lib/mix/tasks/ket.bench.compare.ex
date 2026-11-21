defmodule Mix.Tasks.Ket.Bench.Compare do
  @shortdoc "Fail when a PR bench regresses vs the main baseline (median > 10 %, p99 > 20 %)"
  @moduledoc """
  `mix ket.bench.compare BASE_DIR PR_DIR` reads every `*.json` run in each directory (written by
  `server/bench/*.exs`, 3 repeated runs), takes the median across runs per scenario, and exits non-zero when the
  PR median is more than 10 % slower or its p99 more than 20 % slower (01 §11.3).
  """
  use Mix.Task
  use Boundary, deps: []

  @limits %{"median" => 0.10, "p99" => 0.20}

  @impl true
  def run([base_dir, pr_dir]) do
    case regressions(load(base_dir), load(pr_dir)) do
      [] ->
        Mix.shell().info("bench gate: no regression")

      found ->
        Enum.each(found, &Mix.shell().error("bench gate: #{&1}"))
        Mix.raise("bench regression")
    end
  end

  def run(_), do: Mix.raise("usage: mix ket.bench.compare BASE_DIR PR_DIR")

  @doc "Pure comparison of two `%{scenario => %{metric => ns}}` maps; returns failure messages."
  def regressions(base, pr) do
    for {name, metrics} <- base,
        {metric, limit} <- @limits,
        old = metrics[metric],
        new = get_in(pr, [name, metric]),
        old > 0 and new / old - 1 > limit do
      "#{name} #{metric} #{Float.round((new / old - 1) * 100, 1)} % slower (limit #{round(limit * 100)} %)"
    end
  end

  defp load(dir) do
    runs =
      dir
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.map(&(&1 |> File.read!() |> Jason.decode!()))

    for name <- runs |> Enum.flat_map(&Map.keys/1) |> Enum.uniq(), into: %{} do
      {name,
       Map.new(Map.keys(@limits), &{&1, median(for r <- runs, v = get_in(r, [name, &1]), do: v)})}
    end
  end

  defp median([]), do: nil

  defp median(vs) do
    sorted = Enum.sort(vs)
    n = length(sorted)
    (Enum.at(sorted, div(n - 1, 2)) + Enum.at(sorted, div(n, 2))) / 2
  end
end
