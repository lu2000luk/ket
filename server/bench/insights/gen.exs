# Insight benchmark fixture: synthetic events shaped like dataset ds-1b (02 §16). WRITE ONLY: this script is
# a harness, nobody runs it for a measurement until the benchmark is scheduled (see README.md).
#
#   cd server && KET_BENCH_CH_URL=http://ket:ket@127.0.0.1:18123/ket_bench mix run --no-start bench/insights/gen.exs
#   (Windows: scripts/dmix run --no-start bench/insights/gen.exs)
#
# Env (all optional):
#   KET_BENCH_CH_URL   ClickHouse URL; its path is the database (default http://ket:ket@127.0.0.1:18123/ket_bench)
#   KET_BENCH_EVENTS   rows to generate (default 1_000_000_000, the ds-1b size; 1_000_000 for a smoke run)
#   KET_BENCH_BATCH    rows per INSERT ... SELECT (default 10_000_000)
#   KET_BENCH_SEED     hash seed, same seed = same data (default 42)
#   KET_BENCH_ENV      environment UUID the rows belong to (default 00000000-0000-0000-0000-0000000000b1)
#
# Generation runs inside ClickHouse (numbers() + hashes), so the client only sends SQL and no row crosses the
# wire. Shape, from §16: 90 days, 20M users, 200 event names with a heavy head, 12 properties per event on
# average, 3 % `$autocapture` events with an element chain. Approximations, all on purpose: the event draw is
# log-uniform (about Zipf s = 1), not s = 1.1; identity follows ds-1b: users 1..2M are merged (anonymous then
# identified, one `user_id_overrides` row each, written after the events), 2M..5M are identified only, the other
# 15M stay anonymous. The squash is absent (rows keep their pre-merge `user_id`). The plan's `mix ket.bench.gen` is the
# RowBinary writer that replaces this when it exists; the data shape stays the same.

defmodule InsightBench.Gen do
  @moduledoc false

  alias Ket.Analytics.CH.Migrator

  @start_unix 1_785_542_400
  @span_ms 90 * 86_400 * 1_000
  @users 20_000_000
  @identified 5_000_000
  @merged 2_000_000

  def run do
    url = System.get_env("KET_BENCH_CH_URL", "http://ket:ket@127.0.0.1:18123/ket_bench")
    total = env_int("KET_BENCH_EVENTS", 1_000_000_000)
    batch = env_int("KET_BENCH_BATCH", 10_000_000)
    seed = env_int("KET_BENCH_SEED", 42)
    env = System.get_env("KET_BENCH_ENV", "00000000-0000-0000-0000-0000000000b1")

    opts = Ket.CH.conn_opts(url)
    db = Keyword.fetch!(opts, :database)
    {:ok, _} = Application.ensure_all_started(:ch)
    {:ok, admin} = Ch.start_link(Keyword.put(opts, :database, "default"))

    # the migrator creates the database with the production DDL; its canon function gets a bench-only name
    Migrator.run(admin,
      database: db,
      canon_fn: "ket_canon_" <> db,
      dict_user: opts[:username],
      dict_password: opts[:password]
    )

    {:ok, conn} = Ch.start_link(Keyword.merge(opts, pool_size: 4, timeout: 3_600_000))
    t0 = System.monotonic_time(:millisecond)

    for first <- Stream.iterate(0, &(&1 + batch)) |> Enum.take_while(&(&1 < total)) do
      n = min(batch, total - first)
      Ch.query!(conn, insert_sql(db, env, seed, first, n), [], settings: [insert_deduplicate: 0])
      IO.puts("#{first + n}/#{total} rows, #{elapsed(t0)} s")
    end

    Ch.query!(conn, overrides_sql(db, env))
    IO.puts("#{@merged} identity merges written")

    IO.puts("done: #{total} rows in #{db}, #{elapsed(t0)} s")
  end

  defp insert_sql(db, env, seed, first, n) do
    """
    INSERT INTO #{db}.events (env_id, ts, event, uuid, distinct_id, user_id, anonymous_id, app_user_id,
      session_id, is_bot,
      retention_days, received_at, os, country_code, group_0, properties)
    WITH
      cityHash64(#{seed}, 'ts', number) AS h_ts,
      cityHash64(#{seed}, 'user', number) AS h_user,
      1 + h_user % #{@users} AS user_n,
      -- anonymous phase: everyone above @identified, and half the events of merged users (before they identify)
      (user_n > #{@identified} OR (user_n <= #{@merged} AND cityHash64(#{seed}, 'phase', number) % 2 = 0)) AS is_anon,
      cityHash64(#{seed}, 'ev', number) AS h_ev,
      multiIf(h_ev % 1000 < 30, '$autocapture',
        concat('e_', toString(toUInt32(floor(pow(200, bitShiftRight(h_ev, 10) % 1000000 / 1000000.0)))))) AS event_name
    SELECT
      toUUID('#{env}'),
      toDateTime64(fromUnixTimestamp64Milli(toInt64(#{@start_unix * 1000} + h_ts % #{@span_ms})), 3, 'UTC'),
      event_name,
      reinterpretAsUUID(sipHash128(concat(toString(number), 'uuid'))),
      if(is_anon, concat('a', toString(user_n)), concat('u', toString(user_n))),
      reinterpretAsUUID(sipHash128(if(is_anon, concat('a:', toString(user_n)), concat('u:', toString(user_n))))),
      if(is_anon, concat('a', toString(user_n)), if(user_n <= #{@merged}, concat('a', toString(user_n)), '')),
      if(is_anon, '', concat('u', toString(user_n))),
      reinterpretAsUUID(sipHash128(concat(toString(user_n), toString(intDiv(h_ts % #{@span_ms}, 1800000))))),
      toUInt8(cityHash64(#{seed}, 'bot', number) % 100 < 1),
      365,
      toDateTime64(fromUnixTimestamp64Milli(toInt64(#{@start_unix * 1000} + h_ts % #{@span_ms})), 3, 'UTC'),
      ['ios', 'android', 'web', 'mac', 'win'][1 + cityHash64(#{seed}, 'os', number) % 5],
      ['US', 'DE', 'IT', 'FR', 'GB', 'BR', 'IN', 'JP'][1 + cityHash64(#{seed}, 'cc', number) % 8],
      if(cityHash64(#{seed}, 'grp', number) % 10 = 0, concat('org_', toString(cityHash64(#{seed}, 'grp', number) % 500)), ''),
      CAST(concat('{',
        arrayStringConcat(arrayMap(k -> concat('"p', toString(k), '":', toString(cityHash64(#{seed}, 'p', number, k) % 1000)), range(12)), ','),
        if(event_name = '$autocapture', ',"$elements_chain":"div>button:nth-child(2)"', ''),
        '}') AS JSON)
    FROM numbers(#{first}, #{n})
    """
  end

  defp overrides_sql(db, env) do
    """
    INSERT INTO #{db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version,
      squashed, is_deleted, created_at)
    SELECT toUUID('#{env}'),
      reinterpretAsUUID(sipHash128(concat('a:', toString(number)))),
      reinterpretAsUUID(sipHash128(concat('u:', toString(number)))),
      concat('a', toString(number)), 'identify', 1, 0, 0, now64(3)
    FROM numbers(1, #{@merged})
    """
  end

  defp env_int(name, default) do
    case System.get_env(name) do
      nil -> default
      v -> v |> String.replace("_", "") |> String.to_integer()
    end
  end

  defp elapsed(t0), do: div(System.monotonic_time(:millisecond) - t0, 1000)
end

InsightBench.Gen.run()
