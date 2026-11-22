# B3 fixture (05 §15, §8.6.3): `flag_exposures` for 1M exposed units over 8 candidate flags, on top of the
# behavior bench database (bench/behavior/gen.exs fills `user_event_counts` for the same user ids). WRITE ONLY: a
# harness, nobody runs it for a measurement until the benchmark is scheduled on the reference hardware.
#
#   cd server && KET_BENCH_CH_URL=http://ket:ket@127.0.0.1:18123/ket_bench_behavior mix run --no-start bench/policies/gen.exs
#   (Windows: scripts/dmix run --no-start bench/policies/gen.exs)
#
# Env (all optional): KET_BENCH_CH_URL, KET_BENCH_UNITS (1_000_000), KET_BENCH_SEED (42),
# KET_BENCH_ENV (00000000-0000-0000-0000-0000000000b1, as the behavior bench).
#
# Shape: unit n is user n of the behavior bench; flag f_(n % 8); variants off/a/b by hash; t0 uniform over the 56
# fit days; 70 % explore-arm SPLIT, 10 % experiment SPLIT, 15 % TARGETING_MATCH, 5 % POLICY (excluded).

defmodule PolicyBench.Gen do
  @moduledoc false

  def run do
    url = System.get_env("KET_BENCH_CH_URL", "http://ket:ket@127.0.0.1:18123/ket_bench_behavior")
    units = String.to_integer(System.get_env("KET_BENCH_UNITS", "1000000"))
    seed = String.to_integer(System.get_env("KET_BENCH_SEED", "42"))
    env = System.get_env("KET_BENCH_ENV", "00000000-0000-0000-0000-0000000000b1")

    opts = Ket.CH.conn_opts(url)
    db = Keyword.fetch!(opts, :database)
    {:ok, _} = Application.ensure_all_started(:ch)
    {:ok, conn} = Ch.start_link(Keyword.merge(opts, timeout: 3_600_000))
    t0 = System.monotonic_time(:millisecond)
    zero = "toUUID('00000000-0000-0000-0000-000000000000')"

    Ch.query!(
      conn,
      """
      INSERT INTO #{db}.flag_exposures (env_id, flag_key, day, user_id, variant, flag_id, experiment_id, first_ts,
        last_ts, exposures, distinct_id, rule_id, flag_version, client_id, retention_days, reason, reason_detail)
      WITH cityHash64(#{seed}, 'k', number) % 100 AS kind,
        toDateTime64(today() - 16 - cityHash64(#{seed}, 'd', number) % 56, 3, 'UTC') AS ts
      SELECT toUUID('#{env}'), concat('f_', toString(number % 8)), toDate(ts),
        reinterpretAsUUID(sipHash128(concat('u:', toString(number)))),
        ['off', 'a', 'b'][1 + cityHash64(#{seed}, 'v', number) % 3],
        toUUID('00000000-0000-0000-0000-0000000000f1'),
        if(kind >= 70 AND kind < 80, toUUID('00000000-0000-0000-0000-0000000000e9'), #{zero}),
        ts, ts, 1, toString(number), if(kind < 70, 'r1#explore', 'r1'), 1, #{zero}, 365,
        multiIf(kind < 80, 'SPLIT', kind < 95, 'TARGETING_MATCH', 'POLICY'), ''
      FROM numbers(#{units})
      """,
      [],
      settings: [insert_deduplicate: 0]
    )

    IO.puts("#{units} exposed units in #{System.monotonic_time(:millisecond) - t0} ms")
  end
end

PolicyBench.Gen.run()
