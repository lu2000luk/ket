# B1/B2 fixture (05 §15, 02 §9.6): `user_event_counts` rows for 10M users over 28 days, plus raw events of the
# last hour for the incremental pass. WRITE ONLY: a harness, nobody runs it for a measurement until the benchmark
# is scheduled on the reference hardware (see README.md).
#
#   cd server && KET_BENCH_CH_URL=http://ket:ket@127.0.0.1:18123/ket_bench_behavior mix run --no-start bench/behavior/gen.exs
#   (Windows: scripts/dmix run --no-start bench/behavior/gen.exs)
#
# Env (all optional): KET_BENCH_CH_URL, KET_BENCH_USERS (10_000_000), KET_BENCH_ROWS_PER_USER (24: distinct
# (event, day) pairs per user), KET_BENCH_ACTIVE (50_000 users with an event in the last hour), KET_BENCH_SEED (42),
# KET_BENCH_ENV (00000000-0000-0000-0000-0000000000b1), KET_BENCH_BATCH (50_000_000 rows per INSERT).
#
# Shape: 300 event names with a log-uniform head (the top 192 are the space's named dims, the rest land in 64
# hash buckets), counts 1..20 per (user, event, day), days uniform over the 28 days before today (UTC).

defmodule BehaviorBench.Gen do
  @moduledoc false

  alias Ket.Analytics.CH.Migrator

  def run do
    url = System.get_env("KET_BENCH_CH_URL", "http://ket:ket@127.0.0.1:18123/ket_bench_behavior")
    users = env_int("KET_BENCH_USERS", 10_000_000)
    per_user = env_int("KET_BENCH_ROWS_PER_USER", 24)
    active = env_int("KET_BENCH_ACTIVE", 50_000)
    seed = env_int("KET_BENCH_SEED", 42)
    batch = env_int("KET_BENCH_BATCH", 50_000_000)
    env = System.get_env("KET_BENCH_ENV", "00000000-0000-0000-0000-0000000000b1")

    opts = Ket.CH.conn_opts(url)
    db = Keyword.fetch!(opts, :database)
    {:ok, _} = Application.ensure_all_started(:ch)
    {:ok, admin} = Ch.start_link(Keyword.put(opts, :database, "default"))

    Migrator.run(admin,
      database: db,
      canon_fn: "ket_canon_" <> db,
      dict_user: opts[:username],
      dict_password: opts[:password]
    )

    {:ok, conn} = Ch.start_link(Keyword.merge(opts, pool_size: 2, timeout: 3_600_000))
    total = users * per_user
    t0 = System.monotonic_time(:millisecond)

    for first <- Stream.iterate(0, &(&1 + batch)) |> Enum.take_while(&(&1 < total)) do
      n = min(batch, total - first)

      Ch.query!(conn, counts_sql(db, env, seed, users, first, n), [],
        settings: [insert_deduplicate: 0]
      )

      IO.puts("#{first + n}/#{total} user_event_counts rows, #{elapsed(t0)} s")
    end

    Ch.query!(conn, events_sql(db, env, seed, users, active), [],
      settings: [insert_deduplicate: 0]
    )

    IO.puts("#{active} last-hour events; done in #{elapsed(t0)} s")
  end

  defp counts_sql(db, env, seed, users, first, n) do
    """
    INSERT INTO #{db}.user_event_counts (env_id, user_id, event, day, count, retention_days)
    WITH cityHash64(#{seed}, 'ev', number) AS h
    SELECT toUUID('#{env}'),
      reinterpretAsUUID(sipHash128(concat('u:', toString(number % #{users})))),
      concat('e_', toString(toUInt32(floor(pow(300, bitShiftRight(h, 10) % 1000000 / 1000000.0))))),
      today() - (cityHash64(#{seed}, 'day', number) % 28),
      1 + cityHash64(#{seed}, 'n', number) % 20,
      365
    FROM numbers(#{first}, #{n})
    """
  end

  # raw events received in the last hour: the users the incremental pass rescores
  defp events_sql(db, env, seed, users, active) do
    """
    INSERT INTO #{db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, is_bot, retention_days,
      received_at, properties)
    SELECT toUUID('#{env}'), now64(3) - toIntervalSecond(number % 3000), 'e_1',
      reinterpretAsUUID(sipHash128(concat(toString(number), 'b2'))), concat('u', toString(number)),
      reinterpretAsUUID(sipHash128(concat('u:', toString(cityHash64(#{seed}, 'act', number) % #{users})))),
      toUUID('00000000-0000-0000-0000-000000000000'), 0, 365, now64(3), CAST('{}' AS JSON)
    FROM numbers(#{active})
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

BehaviorBench.Gen.run()
