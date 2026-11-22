# B1 (full recompute, 10M users, D = 256, 28 d: ≤ 15 min, ≤ 2 GB per CH query) and B2 (hourly incremental, users
# active in the last hour: ≤ 2 min), 05 §15. Runs the production statements of `Ket.Behavior.Compute` (the
# statistics pass, then the INSERT … SELECT into user_behavior_vectors) against the gen.exs database and prints
# wall time and the peak memory_usage from system.query_log. Not run in CI; see README.md.
#
#   cd server && KET_BENCH_CH_URL=http://ket:ket@127.0.0.1:18123/ket_bench_behavior mix run --no-start bench/behavior/run.exs
#   (Windows: scripts/dmix run --no-start bench/behavior/run.exs)
#
# Env: KET_BENCH_CH_URL, KET_BENCH_ENV (as gen.exs), KET_BENCH_ITER (3 measured runs per scenario),
# KET_BENCH_ONLY (behavior_full | behavior_incr).

defmodule BehaviorBench.Run do
  @moduledoc false
  alias Ket.Behavior.{Compute, Definition}

  @budgets %{"behavior_full" => 15 * 60_000, "behavior_incr" => 2 * 60_000}
  @memory 2_000_000_000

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

    # D = 256: the 192 head events as named dims, the tail in 64 hash buckets
    {:ok, d} =
      Definition.check(%{
        window_days: 28,
        features:
          Enum.map(0..191, &%{kind: "event_rate", event: "e_#{&1}"}) ++
            [%{kind: "event_hash", buckets: 64, exclude: []}]
      })

    stop = Date.add(Date.utc_today(), 1)
    w = %{start: Date.add(stop, -28), end: stop, since: nil}
    {:ok, norm} = Compute.stats(d, ctx, w)
    IO.puts("statistics pass: #{norm["n"]} users")

    stats =
      Map.merge(norm, %{
        "definition" => d,
        "scale" => elem(Compute.layout(d), 1),
        "pca" => nil,
        "clusters" => nil
      })

    space = "00000000-0000-0000-0000-0000000000c1"
    since = System.os_time(:millisecond) - 3_600_000

    scenarios = [
      {"behavior_full", w},
      {"behavior_incr", %{w | since: since}}
    ]

    for {name, win} <- scenarios, only in [nil, name] do
      times =
        for _ <- 1..iter do
          t0 = System.monotonic_time(:millisecond)
          {:ok, n} = Compute.insert(stats, ctx, win, %{space: space, model_version: 1})
          ms = System.monotonic_time(:millisecond) - t0
          IO.puts("  #{name}: #{n} vectors in #{ms} ms")
          ms
        end

      mem = peak_memory(conn, db)
      p50 = Enum.at(Enum.sort(times), div(iter, 2))
      ok = p50 <= @budgets[name] and (name != "behavior_full" or mem <= @memory)

      IO.puts(
        "#{name}: p50 #{p50} ms (budget #{@budgets[name]} ms), peak memory #{mem} B " <>
          "(budget #{@memory} B) #{if ok, do: "within", else: "OVER"}"
      )
    end
  end

  defp peak_memory(conn, db) do
    Ch.query!(conn, "SYSTEM FLUSH LOGS")

    %{rows: [[mem]]} =
      Ch.query!(conn, """
      SELECT max(memory_usage) FROM system.query_log
      WHERE type = 'QueryFinish' AND event_time > now() - INTERVAL 1 HOUR
        AND query LIKE 'INSERT INTO #{db}.user_behavior_vectors%'
      """)

    mem
  end
end

BehaviorBench.Run.run()
