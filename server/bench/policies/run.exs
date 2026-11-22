# B3 (policy delta fit, 8 flags, 1M exposed units: ≤ 3 min ClickHouse, Elixir stats ≤ 50 ms; 05 §15). Runs the
# production `Ket.Policies.Fit.run/5` (statements of `Ket.Policies.SQL`, the estimators, and in observational mode
# the propensity sample and Newton fits) against the gen.exs database and prints wall time per scenario, then the
# estimators alone over one fit's statistics rows. Not run in CI; see README.md.
#
#   cd server && KET_BENCH_CH_URL=http://ket:ket@127.0.0.1:18123/ket_bench_behavior mix run --no-start bench/policies/run.exs
#   (Windows: scripts/dmix run --no-start bench/policies/run.exs)
#
# Env: KET_BENCH_CH_URL, KET_BENCH_ENV (as gen.exs), KET_BENCH_ITER (3 measured runs per scenario),
# KET_BENCH_ONLY (policy_fit_randomized | policy_fit_observational).

defmodule PolicyBench.Run do
  @moduledoc false
  alias Ket.Behavior.{Compute, Definition}
  alias Ket.Policies.{Deltas, Fit, SQL}

  @budget_ch 3 * 60_000
  @budget_elixir 50

  def run do
    url = System.get_env("KET_BENCH_CH_URL", "http://ket:ket@127.0.0.1:18123/ket_bench_behavior")
    env = System.get_env("KET_BENCH_ENV", "00000000-0000-0000-0000-0000000000b1")
    iter = String.to_integer(System.get_env("KET_BENCH_ITER", "3"))
    only = System.get_env("KET_BENCH_ONLY")

    opts = Ket.CH.conn_opts(url)
    db = Keyword.fetch!(opts, :database)
    {:ok, _} = Application.ensure_all_started(:ch)
    {:ok, conn} = Ch.start_link(Keyword.merge(opts, timeout: 3_600_000))
    ctx = %{conn: conn, database: db, canon_fn: "ket_canon_" <> db, env_id: env}

    # the behavior bench's D = 256 space with its normalization pass
    {:ok, d} =
      Definition.check(%{
        window_days: 28,
        features:
          Enum.map(0..191, &%{kind: "event_rate", event: "e_#{&1}"}) ++
            [%{kind: "event_hash", buckets: 64, exclude: []}]
      })

    stop = Date.add(Date.utc_today(), 1)
    {:ok, norm} = Compute.stats(d, ctx, %{start: Date.add(stop, -28), end: stop, since: nil})

    stats =
      Map.merge(norm, %{
        "definition" => d,
        "pca" => nil,
        "clusters" => nil,
        "dim_names" => Definition.names(d)
      })

    model = %Ket.Behavior.Model{model_version: 1, stats: stats}
    flags = Enum.map(0..7, &"f_#{&1}")
    controls = Map.new(flags, &{&1, "off"})

    for mode <- ["randomized", "observational"],
        name = "policy_fit_" <> mode,
        only in [nil, name] do
      definition = %{
        "candidates" =>
          Enum.map(flags, &%{"flag" => &1, "variants" => ["off", "a", "b"], "control" => "off"}),
        "delta_source" => mode,
        "use_clusters" => false
      }

      times =
        for _ <- 1..iter do
          t0 = System.monotonic_time(:millisecond)
          {:ok, out} = Fit.run(definition, controls, model, ctx)
          ms = System.monotonic_time(:millisecond) - t0
          IO.puts("  #{name}: state #{out.diagnostics["state"]} in #{ms} ms")
          ms
        end

      p50 = Enum.at(Enum.sort(times), div(iter, 2))
      IO.puts("#{name}: p50 #{p50} ms end to end (budget #{@budget_ch} ms ClickHouse)")
    end

    spec = %{
      flags: flags,
      variants: List.duplicate(["off", "a", "b"], 8),
      sources: [1],
      stats: stats,
      clusters: false,
      today: Date.utc_today(),
      lookback_days: 56
    }

    {:ok, rows} = SQL.stats(ctx, spec)
    dims = length(Definition.names(d))
    {us, _} = :timer.tc(fn -> estimators(rows, length(flags), dims) end)

    IO.puts(
      "policy_fit estimators: #{div(us, 1000)} ms over #{length(rows)} rows (budget #{@budget_elixir} ms)"
    )
  end

  defp estimators(rows, flags, dims) do
    for g <- 1..flags, x <- ["a", "b"] do
      pick = fn v -> rows |> Enum.filter(&(&1.g == g and &1.variant == v)) |> Deltas.sum(dims) end
      Deltas.cuped(pick.("off"), pick.(x))
    end
  end
end

PolicyBench.Run.run()
