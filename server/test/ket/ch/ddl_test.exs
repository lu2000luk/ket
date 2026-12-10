defmodule Ket.CH.DDLTest do
  # Applies the real migrations (priv/ch/migrations) to a fresh database and checks dedup, sentinels,
  # rollups and the override dictionary. The cluster test needs deploy/compose/ch-cluster.yml: --only ch_cluster
  use ExUnit.Case, async: false

  alias Ket.Analytics.CH.Migrator

  @path Path.expand("../../../priv/ch/migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, username: "ket", password: "ket"]
  @opts [dict_user: "ket", dict_password: "ket"]

  # ket_canon is a server-global function: each throwaway database gets its own so ket_dev's is never touched
  defp opts(db), do: [canon_fn: "ket_canon_#{db}"] ++ @opts

  @env "00000000-0000-0000-0000-0000000000e1"
  @u1 "00000000-0000-0000-0000-0000000000a1"
  @u2 "00000000-0000-0000-0000-0000000000a2"
  @d1 "00000000-0000-0000-0000-0000000000d1"
  @zero "00000000-0000-0000-0000-000000000000"
  @session "01890a5d-ac96-774b-bcce-b302099a8057"

  @tables ~w(user_id_overrides events user_properties users user_event_counts user_devices user_platforms group_properties
             cohort_members user_kv_changes sessions event_hourly web_hourly crash_occurrences feedback
             ai_requests flag_exposures ingest_warnings heatmap_points group_activity revenue_events
             user_behavior_vectors script_invocations script_logs flag_eval_counts policy_assignments
             ai_bodies ai_spend_daily ai_spend_15m ai_satisfaction_estimates ai_eval_results
             ai_semantic_cache release_sessions release_health_daily
             feedback_texts consent_records object_refs otel_spans otel_traces otel_logs otel_metrics
             request_traces deliveries ad_spend audience_list_members broadcast_recipients imported_aggregates
             krm_samples krm_rollups krm_series edge_http_logs)

  test "applies on a single node, is idempotent, dedups, keeps sentinels, rolls up" do
    db = "a25_ddl_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    {:ok, conn} = Ch.start_link(Keyword.put(@conn, :port, 18_123))
    on_exit(fn -> drop(db, 18_123) end)
    o = [database: db, path: @path] ++ opts(db)

    versions = Migrator.run(conn, o)
    # versions are increasing, not contiguous: parallel work reserves number ranges
    assert versions == Enum.sort(versions) and versions != []
    assert Migrator.run(conn, o) == []

    # a failure part-way re-runs earlier statements: every statement must be idempotent
    Ch.query!(conn, "TRUNCATE TABLE #{db}.schema_migrations")
    assert Migrator.run(conn, o) == versions

    assert Enum.sort(tables(conn, db)) == Enum.sort(@tables ++ views())

    assert q(
             conn,
             "SELECT count() FROM system.tables WHERE database = '#{db}' AND name = 'events_dist'"
           ) == [[0]]

    assert q(conn, engine_sql(db, "events")) == [["ReplacingMergeTree"]]

    check_rollups(conn, db)
    check_dedup(conn, db, fn -> :ok end)
    check_overrides(conn, db, [conn])
    check_properties(conn, db)

    # DSR: sessions (and the user summaries) are deletable by user_id
    for t <- ~w(sessions users user_devices),
        do: Ch.query!(conn, "DELETE FROM #{db}.#{t} WHERE user_id IN (toUUID('#{@u1}'))")

    assert q(conn, "SELECT count() FROM #{db}.sessions") == [[0]]
  end

  @tag :ch_cluster
  test "applies on a 3-replica cluster with replicated engines and a Distributed events table" do
    db = "a25_cl_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"

    [c1, c2, c3] =
      for port <- 19_123..19_125, do: elem(Ch.start_link(Keyword.put(@conn, :port, port)), 1)

    on_exit(fn -> drop(db, 19_123, " ON CLUSTER ket_cluster SYNC") end)
    opts = [database: db, cluster: "ket_cluster", path: @path] ++ opts(db)

    versions = Migrator.run(c1, opts)
    assert versions != []
    assert Migrator.run(c1, opts) == []

    sync = fn ->
      for c <- [c2, c3],
          t <- ~w(events user_id_overrides),
          do: Ch.query!(c, "SYSTEM SYNC REPLICA #{db}.#{t}")
    end

    for c <- [c1, c2, c3] do
      assert q(c, engine_sql(db, "events")) == [["ReplicatedReplacingMergeTree"]]
      assert q(c, engine_sql(db, "events_dist")) == [["Distributed"]]
      assert q(c, engine_sql(db, "user_id_overrides")) == [["ReplicatedReplacingMergeTree"]]
      assert q(c, engine_sql(db, "users")) == [["ReplicatedAggregatingMergeTree"]]

      assert [[ddl]] =
               q(
                 c,
                 "SELECT create_table_query FROM system.tables WHERE database = '#{db}' AND name = 'events_dist'"
               )

      assert ddl =~ "cityHash64(env_id, distinct_id)"
    end

    check_rollups(c1, db)
    check_dedup(c1, db, sync)

    for c <- [c2, c3],
        do:
          assert(
            q(c, "SELECT count() FROM #{db}.events") == q(c1, "SELECT count() FROM #{db}.events")
          )

    # reads through the Distributed table see the local rows (one shard)
    assert q(c1, "SELECT count() FROM #{db}.events_dist") == [[4]]
    check_overrides(c1, db, [c1, c2, c3], sync)
  end

  defp check_rollups(conn, db) do
    ev(conn, db, [
      row("pv1", @u1, @session, @d1, "$pageview", "2026-11-20 10:05:10"),
      row("ac1", @u1, @session, @d1, "$autocapture", "2026-11-20 10:20:00"),
      row("pv2", @u2, @zero, @zero, "$pageview", "2026-11-20 11:00:00"),
      row("bot", @u2, @zero, @zero, "$pageview", "2026-11-20 10:00:00", 1)
    ])

    assert q(conn, """
           SELECT event, toString(hour), sum(count), uniqMerge(users) FROM #{db}.event_hourly
           GROUP BY event, hour ORDER BY event, hour
           """) == [
             ["$autocapture", "2026-11-20 10:00:00", 1, 1],
             ["$pageview", "2026-11-20 10:00:00", 1, 1],
             ["$pageview", "2026-11-20 11:00:00", 1, 1]
           ]

    assert q(
             conn,
             "SELECT sum(pageviews), uniqMerge(visitors), uniqMerge(sessions) FROM #{db}.web_hourly"
           ) ==
             [[2, 2, 1]]

    # the zero session id (none) never enters sessions (OD-65); the real one aggregates
    assert q(conn, "SELECT count() FROM #{db}.sessions WHERE session_id = toUUID('#{@zero}')") ==
             [[0]]

    assert q(conn, """
           SELECT toString(session_id), sum(event_count), sum(pageview_count), toString(min(start_ts)),
                  toString(max(end_ts)), argMinMerge(entry_pathname), argMaxMerge(exit_url)
           FROM #{db}.sessions GROUP BY session_id
           """) == [
             [
               @session,
               2,
               1,
               "2026-11-20 10:05:10.000",
               "2026-11-20 10:20:00.000",
               "/pv1",
               "https://x/ac1"
             ]
           ]

    assert q(
             conn,
             "SELECT toString(user_id), sum(event_count) FROM #{db}.users GROUP BY user_id ORDER BY user_id"
           ) ==
             [[@u1, 2], [@u2, 1]]

    assert q(
             conn,
             "SELECT toString(device_id), sum(event_count) FROM #{db}.user_devices GROUP BY device_id"
           ) ==
             [[@d1, 2]]

    # counts every event, bots included (02 §7.3 has no is_bot filter)
    assert q(conn, """
           SELECT toString(user_id), event, sum(count) FROM #{db}.user_event_counts
           GROUP BY user_id, event ORDER BY user_id, event
           """) == [[@u1, "$autocapture", 1], [@u1, "$pageview", 1], [@u2, "$pageview", 2]]
  end

  defp check_dedup(conn, db, sync) do
    # retried copies: same sort key (env, event, date, user hash, uuid), different ts/received_at, separate parts
    ev(conn, db, [row("pv1", @u1, @session, @d1, "$pageview", "2026-11-20 10:40:00")])
    ev(conn, db, [row("pv1", @u1, @session, @d1, "$pageview", "2026-11-20 10:50:00")])
    ev(conn, db, [row("pv2", @u2, @zero, @zero, "$pageview", "2026-11-20 11:30:00")])
    Ch.query!(conn, "OPTIMIZE TABLE #{db}.events FINAL")
    sync.()

    # duplicate rate 0 after OPTIMIZE; zero-session rows with distinct uuids stay distinct (plain value)
    assert q(
             conn,
             "SELECT count(), uniqExact(env_id, event, toDate(ts), distinct_id, uuid) FROM #{db}.events"
           ) ==
             [[4, 4]]

    assert q(conn, "SELECT count() FROM #{db}.events WHERE session_id = toUUID('#{@zero}')") == [
             [2]
           ]

    # Rollups are approximate by design (plan: retried events are double counted in the MV-fed rollups; the
    # exact path reads deduped events). events is deduped above; event_hourly still holds the 3 retried copies.
    assert q(conn, "SELECT count() FROM #{db}.events WHERE event = '$pageview' AND is_bot = 0") ==
             [[2]]

    assert q(conn, "SELECT sum(count) FROM #{db}.event_hourly WHERE event = '$pageview'") == [[5]]
  end

  defp check_overrides(conn, db, conns, sync \\ fn -> :ok end) do
    {a, b, c} = {uuid(1), uuid(2), uuid(3)}

    ov = fn to, version, deleted ->
      Ch.query!(conn, """
      INSERT INTO #{db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
      SELECT toUUID('#{@env}'), toUUID('#{a}'), toUUID('#{to}'), 'anon', 'identify', #{version}, #{deleted}, now64(3)
      """)
    end

    canon = fn c ->
      Ch.query!(c, "SYSTEM RELOAD DICTIONARY #{db}.user_overrides_dict")

      # the per-database canonical function resolves through the dictionary
      q(c, "SELECT toString(ket_canon_#{db}(toUUID('#{a}')))") |> hd() |> hd()
    end

    ov.(c, 2, 0)
    ov.(b, 1, 0)
    sync.()
    # the superseded version sits in another part: the dictionary still returns the newest
    assert Enum.map(conns, canon) == List.duplicate(c, length(conns))

    ov.(c, 3, 1)
    sync.()
    # unmerge: the id maps to itself again, immediately
    assert Enum.map(conns, canon) == List.duplicate(a, length(conns))

    assert [[fq]] =
             q(conn, "SELECT create_query FROM system.functions WHERE name = 'ket_canon_#{db}'")

    assert fq =~ "#{db}.user_overrides_dict"
  end

  # 02 §9.2: $set (1<<62 | ts) beats $set_once, the later $set wins, $unset is a tombstone version
  defp check_properties(conn, db) do
    set = fn key, value, version, deleted ->
      Ch.query!(conn, """
      INSERT INTO #{db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      SELECT toUUID('#{@env}'), toUUID('#{@u1}'), '#{key}', '#{value}', 'string', #{version}, #{deleted}, now64(3), generateUUIDv4()
      """)
    end

    base = Bitwise.bsl(1, 62)
    set.("plan", "once", Bitwise.bsl(1, 62) - 1 - 100, 0)
    set.("plan", "pro", base + 200, 0)
    set.("plan", "free", base + 100, 0)
    set.("gone", "x", base + 100, 0)
    set.("gone", "x", base + 300, 1)

    assert q(conn, """
           SELECT key, value FROM #{db}.user_properties FINAL WHERE is_deleted = 0 ORDER BY key
           """) == [["plan", "pro"]]
  end

  defp uuid(n), do: "00000000-0000-0000-0000-00000000f00#{n}"

  defp row(id, user, session, device, event, ts, bot \\ 0) do
    """
    SELECT toUUID('#{@env}'), toDateTime64('#{ts}', 3, 'UTC'), '#{event}', reinterpretAsUUID(sipHash128('#{id}')),
      '#{id}', toUUID('#{user}'), toUUID('#{session}'), toUUID('#{device}'), 'x', '/#{id}', 'https://x/#{id}',
      #{bot}, 365, toDateTime64('#{ts}', 3, 'UTC'), 'mac', 'DE'
    """
  end

  defp ev(conn, db, rows) do
    Ch.query!(
      conn,
      """
      INSERT INTO #{db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, device_id, host,
        pathname, url, is_bot, retention_days, received_at, os, country_code)
      #{Enum.join(rows, "UNION ALL\n")}
      """,
      [],
      settings: [insert_deduplicate: 0]
    )
  end

  defp q(conn, sql), do: Ch.query!(conn, sql).rows

  defp engine_sql(db, t),
    do: "SELECT engine FROM system.tables WHERE database = '#{db}' AND name = '#{t}'"

  defp tables(conn, db),
    do: conn |> q("SELECT name FROM system.tables WHERE database = '#{db}'") |> List.flatten()

  defp views,
    do:
      ~w(user_id_overrides_latest users_mv user_event_counts_mv user_devices_mv user_platforms_mv sessions_mv event_hourly_mv
           web_hourly_mv group_activity_mv schema_migrations user_overrides_dict ai_spend_daily_mv ai_spend_15m_mv
           release_health_daily_mv otel_traces_mv)

  defp drop(db, port, suffix \\ "") do
    {:ok, c} = Ch.start_link(Keyword.put(@conn, :port, port))
    Ch.query!(c, "DROP FUNCTION IF EXISTS ket_canon_#{db}#{String.replace(suffix, " SYNC", "")}")
    Ch.query!(c, "DROP DATABASE IF EXISTS #{db}#{suffix}")
  end
end
