# Insight benchmark runner (02 §16 Q2, Q3, Q4, Q5, Q7): runs the plan's insight ASTs through Ket.Insights.run/2 on the
# generated database and prints p50 / p95 wall time against the plan's budgets. WRITE ONLY: do not run it for a
# measurement until the benchmark is scheduled (see README.md).
#
#   cd server && KET_BENCH_CH_URL=http://ket:ket@127.0.0.1:18123/ket_bench mix run --no-start bench/insights/run.exs
#   (Windows: scripts/dmix run --no-start bench/insights/run.exs)
#
# Env (all optional): KET_BENCH_CH_URL (as in gen.exs), KET_BENCH_ENV (env UUID, as in gen.exs),
#   KET_BENCH_ITER (measured iterations per query, default 20), KET_BENCH_CANON (default ket_canon_<db>),
#   KET_BENCH_ONLY (comma-separated query names to run).
#
# Connections use the production read pool settings (Ket.CH: readonly = 2, max_execution_time = 30 s,
# max_memory_usage = 2 GB), so a query over the limit shows as an error, not as a slow number. One unmeasured
# run per query warms the page cache and the timezone check. A row the query layer rejects with invalid_input
# prints "unsupported" instead of a timing. Q3 runs unsampled (auto_sampling: false) and at SAMPLE 0.1; Q5 relies
# on automatic sampling (02 §10.4).

defmodule InsightBench.Run do
  @moduledoc false

  # {name, plan id, budget p95 ms, AST (JSON shape, string keys)}
  @queries [
    {"trends_dau_30d_1ev", "Q2", 6_000,
     %{
       "kind" => "trends",
       "date_range" => %{"from" => "-30d"},
       "interval" => "day",
       "series" => [%{"event" => "e_1", "math" => "dau"}]
     }},
    {"trends_total_day_rollup", "Q7", 250,
     %{
       "kind" => "trends",
       "date_range" => %{"from" => "-30d"},
       "interval" => "day",
       "series" => [%{"event" => "e_1", "math" => "total"}]
     }},
    {"funnel_3_steps_30d", "Q3", 20_000,
     %{
       "kind" => "funnel",
       "date_range" => %{"from" => "-30d"},
       "series" => [%{"event" => "e_1"}, %{"event" => "e_2"}, %{"event" => "e_3"}],
       "funnel" => %{"window" => %{"value" => 7, "unit" => "day"}},
       "auto_sampling" => false
     }},
    {"funnel_3_steps_30d_sampled", "Q3", 3_000,
     %{
       "kind" => "funnel",
       "date_range" => %{"from" => "-30d"},
       "series" => [%{"event" => "e_1"}, %{"event" => "e_2"}, %{"event" => "e_3"}],
       "funnel" => %{"window" => %{"value" => 7, "unit" => "day"}},
       "sampling" => 0.1
     }},
    {"retention_8_weeks", "Q4", 16_000,
     %{
       "kind" => "retention",
       "date_range" => %{"from" => "-56d"},
       "interval" => "week",
       "series" => [%{"event" => "e_1"}],
       "retention" => %{"periods" => 8}
     }},
    {"stickiness_30d", "Q6", 12_000,
     %{
       "kind" => "stickiness",
       "date_range" => %{"from" => "-30d"},
       "interval" => "day",
       "series" => [%{"event" => "e_1"}]
     }},
    {"lifecycle_30d", "Q6", 12_000,
     %{
       "kind" => "lifecycle",
       "date_range" => %{"from" => "-30d"},
       "interval" => "day",
       "series" => [%{"event" => "e_1"}]
     }},
    # Q5 is "sampled default" (02 §10.3): the planner samples on its own above the threshold (auto_sample)
    {"paths_top50_7d", "Q5", 20_000,
     %{
       "kind" => "paths",
       "date_range" => %{"from" => "-7d"},
       "paths" => %{"edge_limit" => 50}
     }}
  ]

  def run do
    url = System.get_env("KET_BENCH_CH_URL", "http://ket:ket@127.0.0.1:18123/ket_bench")
    env = System.get_env("KET_BENCH_ENV", "00000000-0000-0000-0000-0000000000b1")
    iter = env_int("KET_BENCH_ITER", 20)
    opts = Ket.CH.conn_opts(url)
    db = Keyword.fetch!(opts, :database)
    canon = System.get_env("KET_BENCH_CANON", "ket_canon_" <> db)
    only = System.get_env("KET_BENCH_ONLY")

    {:ok, _} = Application.ensure_all_started(:ch)

    {:ok, conn} =
      Ch.start_link(
        Keyword.merge(opts,
          pool_size: 8,
          settings: [readonly: 2, max_execution_time: 30, max_memory_usage: 2_000_000_000]
        )
      )

    IO.puts("database=#{db} env=#{env} iterations=#{iter}")
    IO.puts("query\tplan\tp50_ms\tp95_ms\tbudget_p95_ms\tverdict")

    for {name, plan_id, budget, ast} <- @queries,
        only == nil or name in String.split(only, ",") do
      # auto_sample as in the insights.query Op (02 §10.4: SAMPLE 0.1 above 100M estimated rows)
      ctx = [
        env_id: env,
        database: db,
        canon_fn: canon,
        timezone: "UTC",
        conn: conn,
        auto_sample: true
      ]

      report(name, plan_id, budget, measure(ast, ctx, iter))
    end
  end

  defp measure(ast, ctx, iter) do
    case Ket.Insights.run(ast, ctx) do
      {:error, %{code: :invalid_input} = e} ->
        {:unsupported, e.message}

      {:error, e} ->
        {:error, e.code}

      {:ok, _} ->
        times =
          for _ <- 1..iter do
            {us, res} = :timer.tc(fn -> Ket.Insights.run(ast, ctx) end)
            {us / 1000, res}
          end

        case Enum.find(times, &match?({_, {:error, _}}, &1)) do
          nil -> {:ok, times |> Enum.map(&elem(&1, 0)) |> Enum.sort()}
          {_, {:error, e}} -> {:error, e.code}
        end
    end
  end

  defp report(name, plan_id, budget, {:ok, sorted}) do
    p50 = percentile(sorted, 0.50)
    p95 = percentile(sorted, 0.95)
    verdict = if p95 <= budget, do: "within", else: "OVER"
    IO.puts("#{name}\t#{plan_id}\t#{round(p50)}\t#{round(p95)}\t#{budget}\t#{verdict}")
  end

  defp report(name, plan_id, budget, {:unsupported, msg}),
    do: IO.puts("#{name}\t#{plan_id}\t-\t-\t#{budget}\tunsupported: #{msg}")

  defp report(name, plan_id, budget, {:error, code}),
    do: IO.puts("#{name}\t#{plan_id}\t-\t-\t#{budget}\terror: #{code}")

  # nearest-rank percentile over the sorted samples
  defp percentile(sorted, p) do
    Enum.at(sorted, max(ceil(p * length(sorted)) - 1, 0))
  end

  defp env_int(name, default) do
    case System.get_env(name) do
      nil -> default
      v -> String.to_integer(v)
    end
  end
end

InsightBench.Run.run()
