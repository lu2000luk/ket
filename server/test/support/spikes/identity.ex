defmodule Ket.Spikes.Identity do
  @moduledoc """
  Spikes S8 and S-I1 (02 §8, §18): the `events` and `user_id_overrides` DDL from 02 §7, a
  deterministic ClickHouse-side data generator, and the 02 §8.4 literal-mapping squash.
  Shared by ExUnit (`test/ket/spikes/`) and `bench/s8_squash.exs`, `bench/s_i1_dict.exs`.

  Generated data: `envs` environments, `users` persons per env. Person `i` of env `e` has the
  anonymous id `A(e, i) = sipHash128(e, 'a', i)` and the app-user id `U(e, i) = sipHash128(e, 'u', i)`.
  Every `merge_every`-th person identified: its events alternate between `A` and `U` per pass over
  the users (so give at least `2 × envs × users` rows), and
  `user_id_overrides` holds `A → U`. Everyone else only has anonymous events. Events spread over
  `days` days from 2026-08-01, so they span several month partitions.
  """
  use Boundary, check: [in: false, out: false]

  alias Ket.Analytics.CH.Migrator

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @max_pairs 50_000
  @big_query [max_query_size: 268_435_456, mutations_sync: 0]

  # 02 §7.2 verbatim except the engine template and `{settings}` (block columns for lightweight UPDATE).
  @events_ddl """
  CREATE TABLE IF NOT EXISTS {database}.{table} {on_cluster}
  (
    env_id            UUID,
    ts                DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
    event             LowCardinality(String),
    uuid              UUID,
    distinct_id       String CODEC(ZSTD(1)),
    user_id           UUID,
    anonymous_id      String CODEC(ZSTD(1)),
    app_user_id       String CODEC(ZSTD(1)),
    session_id        UUID,
    device_id         UUID,
    client_id         UUID,
    os                LowCardinality(String),
    os_version        LowCardinality(String),
    browser           LowCardinality(String),
    browser_version   LowCardinality(String),
    device_type       LowCardinality(String),
    device_model      LowCardinality(String),
    device_manufacturer LowCardinality(String),
    app_version       LowCardinality(String),
    app_build         LowCardinality(String),
    lib               LowCardinality(String),
    lib_version       LowCardinality(String),
    locale            LowCardinality(String),
    timezone          LowCardinality(String),
    country_code      LowCardinality(String),
    region            LowCardinality(String),
    city              LowCardinality(String),
    url               String CODEC(ZSTD(3)),
    host              LowCardinality(String),
    pathname          String CODEC(ZSTD(3)),
    referrer          String CODEC(ZSTD(3)),
    referring_domain  LowCardinality(String),
    utm_source        LowCardinality(String),
    utm_medium        LowCardinality(String),
    utm_campaign      LowCardinality(String),
    utm_content       LowCardinality(String),
    utm_term          LowCardinality(String),
    screen_name       LowCardinality(String),
    group_0           String CODEC(ZSTD(1)),
    group_1           String CODEC(ZSTD(1)),
    group_2           String CODEC(ZSTD(1)),
    group_3           String CODEC(ZSTD(1)),
    group_4           String CODEC(ZSTD(1)),
    properties        JSON(max_dynamic_paths = 512),
    user_set          String CODEC(ZSTD(3)),
    identity_verified UInt8,
    consent           UInt16,
    is_bot            UInt8,
    ip                IPv6 DEFAULT toIPv6('::'),
    ts_offset_ms      Int32 CODEC(T64, ZSTD(1)),
    received_at       DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
    retention_days    UInt16,

    INDEX idx_user        user_id      TYPE bloom_filter(0.01) GRANULARITY 4,
    INDEX idx_session     session_id   TYPE bloom_filter(0.01) GRANULARITY 4,
    INDEX idx_app_user    app_user_id  TYPE bloom_filter(0.01) GRANULARITY 4,
    INDEX idx_uuid        uuid         TYPE bloom_filter(0.001) GRANULARITY 4,
    INDEX idx_received    received_at  TYPE minmax GRANULARITY 1,
    INDEX idx_pathname    pathname     TYPE tokenbf_v1(8192, 3, 0) GRANULARITY 4,
    INDEX idx_conv        properties.`$ai_conversation_id`::String TYPE bloom_filter GRANULARITY 4
  )
  ENGINE = {engine}ReplacingMergeTree
  PARTITION BY toYYYYMM(ts)
  ORDER BY (env_id, event, toDate(ts), cityHash64(distinct_id), uuid)
  SAMPLE BY cityHash64(distinct_id)
  TTL toDateTime(ts) + toIntervalDay(retention_days)
  SETTINGS index_granularity = 8192, non_replicated_deduplication_window = 1000{settings}
  """

  # 02 §7.1
  @overrides_ddl """
  CREATE TABLE IF NOT EXISTS {database}.user_id_overrides {on_cluster}
  (
    env_id           UUID,
    from_user_id     UUID,
    to_user_id       UUID,
    from_distinct_id String CODEC(ZSTD(1)),
    reason           Enum8('identify' = 1, 'alias' = 2, 'merge' = 3, 'chain_flatten' = 4),
    version          UInt64,
    squashed         UInt8 DEFAULT 0,
    is_deleted       UInt8 DEFAULT 0,
    created_at       DateTime64(3, 'UTC')
  )
  ENGINE = {engine}ReplacingMergeTree(version, is_deleted)
  ORDER BY (env_id, from_user_id)
  SETTINGS non_replicated_deduplication_window = 1000
  """

  # S-I1 fix for the 02 §7.1 [verify]: the dictionary must not see raw versions (see docs/spikes/S-I1-S-I3.md).
  @latest_view_ddl """
  CREATE VIEW IF NOT EXISTS {database}.user_id_overrides_latest {on_cluster} AS
  SELECT env_id, from_user_id,
    argMax(if(is_deleted = 1, from_user_id, to_user_id), version) AS to_user_id,
    max(created_at) AS created_at
  FROM {database}.user_id_overrides
  GROUP BY env_id, from_user_id
  """

  @doc """
  Creates `database`, `user_id_overrides`, the `user_id_overrides_latest` view and the events table. Options: `:cluster` (nil = single
  node), `:table` (default `"events"`), `:lightweight` (adds the block number/offset columns that
  lightweight `UPDATE` needs).
  """
  def setup!(conn, db, opts \\ []) do
    vars = vars(db, opts)
    settings = if opts[:lightweight], do: lw_settings(), else: ""
    run!(conn, "CREATE DATABASE IF NOT EXISTS {database} {on_cluster}", vars)
    run!(conn, @overrides_ddl, vars)
    run!(conn, @latest_view_ddl, vars)
    run!(conn, @events_ddl, Map.put(vars, "settings", settings))
  end

  @doc """
  Creates the override dictionary `database.name`. Options:

    * `:source` - `:plan`: 02 §7.1 as written (the table, `WHERE is_deleted = 0 AND …`);
      `:latest` (default): the `user_id_overrides_latest` view, which resolves versions with `argMax`
      and maps an unmerged id to itself
    * `:layout` - `:complex_key_hashed` (02 §7.1), `:hashed_array` (`HASHED_ARRAY()`, 02 §8 risks; `SHARDS` is refused with `UPDATE_FIELD`),
      `:env_hashed_array` (`COMPLEX_KEY_HASHED_ARRAY()` keyed `(env_id, from_user_id)`)
    * `:lifetime` - `{min, max}` seconds, default `{20, 40}`; `:update_lag` (15); `:window` (`"90 DAY"`)
    * `:user`, `:password` - for the local `CLICKHOUSE` source (default `ket`/`ket`)
  """
  def dictionary!(conn, db, name, opts \\ []) do
    o =
      Keyword.merge(
        [lifetime: {20, 40}, update_lag: 15, window: "90 DAY", user: "ket", password: "ket"],
        opts
      )

    {min, max} = o[:lifetime]
    {table, where} = source(o[:source] || :latest, "created_at > now() - INTERVAL #{o[:window]}")
    {cols, key, layout} = layout(o[:layout] || :complex_key_hashed)

    Ch.query!(conn, """
    CREATE DICTIONARY #{db}.#{name} (#{cols}from_user_id UUID, to_user_id UUID)
    PRIMARY KEY #{key}
    SOURCE(CLICKHOUSE(TABLE '#{table}' DB '#{db}' USER '#{o[:user]}' PASSWORD '#{o[:password]}'
      WHERE '#{where}' UPDATE_FIELD 'created_at' UPDATE_LAG #{o[:update_lag]}))
    LIFETIME(MIN #{min} MAX #{max})
    LAYOUT(#{layout})
    """)
  end

  defp source(:plan, window), do: {"user_id_overrides", "is_deleted = 0 AND " <> window}
  defp source(:latest, window), do: {"user_id_overrides_latest", window}

  defp layout(:complex_key_hashed), do: {"", "from_user_id", "COMPLEX_KEY_HASHED()"}
  defp layout(:hashed_array), do: {"", "from_user_id", "HASHED_ARRAY()"}

  defp layout(:env_hashed_array),
    do: {"env_id UUID, ", "env_id, from_user_id", "COMPLEX_KEY_HASHED_ARRAY()"}

  defp lw_settings, do: ", enable_block_number_column = 1, enable_block_offset_column = 1"

  @doc """
  Inserts `rows` events and the matching overrides (`created_at` two hours ago, so the squash picks
  them up). Options: `:rows`, `:envs` (2), `:users` (per env), `:merge_every` (5), `:days` (90),
  `:table`, `:overrides` (default true).
  """
  def generate!(conn, db, opts) do
    p = gen_params(opts)
    table = opts[:table] || "events"

    Ch.query!(
      conn,
      """
      INSERT INTO #{db}.#{table} (env_id, ts, event, uuid, distinct_id, user_id, anonymous_id,
        app_user_id, session_id, properties, user_set, received_at, retention_days)
      SELECT reinterpretAsUUID(sipHash128('env', e)),
        toDateTime64('2026-08-01 00:00:00', 3, 'UTC') + toIntervalMillisecond(sipHash64(n) % ({days:UInt32} * 86400000)) AS t,
        ['$pageview', '$autocapture', 'signup', 'purchase'][n % 4 + 1],
        reinterpretAsUUID(sipHash128('ev', n)),
        if(ident, concat('u', toString(i)), concat('a', toString(i))),
        reinterpretAsUUID(sipHash128(e, if(ident, 'u', 'a'), i)),
        concat('a', toString(i)),
        if(ident, concat('u', toString(i)), ''),
        reinterpretAsUUID(sipHash128('s', e, i)),
        concat('{"n":', toString(n), ',"plan":"', ['free', 'pro'][n % 2 + 1], '"}'),
        '', t, 3650
      FROM (SELECT number AS n, n % {envs:UInt32} AS e, intDiv(n, {envs:UInt32}) % {users:UInt64} AS i,
              (i % {merge_every:UInt32} = 0) AND (intDiv(n, {envs:UInt32} * {users:UInt64}) % 2 = 1) AS ident
            FROM numbers_mt({rows:UInt64}))
      """,
      p,
      settings: [max_insert_threads: 4]
    )

    if Keyword.get(opts, :overrides, true), do: generate_overrides!(conn, db, opts)
    :ok
  end

  @doc "Inserts the `A(e, i) → U(e, i)` overrides for every merged person (see the moduledoc)."
  def generate_overrides!(conn, db, opts) do
    p = gen_params(opts)

    Ch.query!(
      conn,
      """
      INSERT INTO #{db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id,
        reason, version, created_at)
      SELECT reinterpretAsUUID(sipHash128('env', e)), reinterpretAsUUID(sipHash128(e, 'a', i)),
        reinterpretAsUUID(sipHash128(e, 'u', i)), concat('a', toString(i)), 'identify', 1,
        now64(3) - INTERVAL 2 HOUR
      FROM (SELECT number % {envs:UInt32} AS e, intDiv(number, {envs:UInt32}) * {merge_every:UInt32} AS i
            FROM numbers_mt({count:UInt64}))
      """,
      Map.put(p, "count", p["envs"] * div(p["users"] + p["merge_every"] - 1, p["merge_every"])),
      settings: [max_insert_threads: 4]
    )
  end

  defp gen_params(opts) do
    %{
      "rows" => opts[:rows] || 0,
      "envs" => opts[:envs] || 2,
      "users" => Keyword.fetch!(opts, :users),
      "merge_every" => opts[:merge_every] || 5,
      "days" => opts[:days] || 90
    }
  end

  @doc """
  `{count, checksum}` of the events table: an order-independent hash of `(uuid, user_id)`.
  With `canonical: true` it is the checksum the table must have after a full squash, computed by
  joining the current overrides (latest version, not deleted).
  """
  def checksum(conn, db, opts \\ []) do
    table = opts[:table] || "events"

    sql =
      if opts[:canonical] do
        """
        SELECT count(), groupBitXor(cityHash64(e.uuid, if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), e.user_id, o.to_user_id)))
        FROM #{db}.#{table} AS e
        LEFT JOIN (SELECT env_id, from_user_id, to_user_id FROM #{db}.user_id_overrides FINAL) AS o
          ON e.env_id = o.env_id AND e.user_id = o.from_user_id
        SETTINGS join_use_nulls = 0
        """
      else
        "SELECT count(), groupBitXor(cityHash64(uuid, user_id)) FROM #{db}.#{table}"
      end

    [[count, sum]] = Ch.query!(conn, sql).rows
    {count, sum}
  end

  @doc """
  The 02 §8.4 squash. Steps: (1) read pending overrides (`squashed = 0`, older than 1 h) in pages
  of 10k; (2) find the month partitions that hold their `from` ids, group the pairs by partition
  across all envs and issue one statement per partition (more only past #{@max_pairs} pairs) with
  the literal mapping; (3) wait until every replica in `:replicas` finished; (4) mark the overrides
  `squashed = 1` with a new version row.

  Options: `:cluster`, `:table`, `:mode` (`:mutation` = `ALTER … UPDATE`, `:lightweight` =
  `UPDATE … SET`), `:replicas` (connections to wait on; default `[conn]`).
  Returns `%{overrides: n, partitions: [id], statements: n, discover_ms: ms, squash_ms: ms}`.
  """
  def squash!(conn, db, opts \\ []) do
    table = opts[:table] || "events"
    replicas = opts[:replicas] || [conn]
    overrides = pending(conn, db)
    {discover_us, by_partition} = :timer.tc(fn -> partitions(conn, db, table, overrides) end)

    {squash_us, statements} =
      :timer.tc(fn ->
        n =
          for {partition, pairs} <- Enum.sort(by_partition),
              chunk <- Enum.chunk_every(pairs, @max_pairs),
              reduce: 0 do
            n ->
              Ch.query!(conn, statement(db, table, partition, chunk, opts), [],
                settings: @big_query
              )

              n + 1
          end

        Enum.each(replicas, &await_mutations!(&1, db, table))
        n
      end)

    mark_squashed!(conn, db, overrides)

    %{
      overrides: length(overrides),
      partitions: Map.keys(by_partition) |> Enum.sort(),
      statements: statements,
      discover_ms: div(discover_us, 1000),
      squash_ms: div(squash_us, 1000)
    }
  end

  @doc "The literal-mapping statement for one partition (02 §8.4). Pairs are `{env, from, to}` UUID strings."
  def statement(db, table, partition, pairs, opts) do
    Enum.each(pairs, fn {e, f, t} ->
      for u <- [e, f, t], not Regex.match?(@uuid, u), do: raise(ArgumentError, u)
    end)

    froms = Enum.map_join(pairs, ",", fn {_, f, _} -> "'#{f}'" end)
    tos = Enum.map_join(pairs, ",", fn {_, _, t} -> "'#{t}'" end)
    keys = Enum.map_join(pairs, ",", fn {e, f, _} -> "('#{e}','#{f}')" end)
    # transform() has no UUID/UInt128 overload on 25.8, so the mapping goes through String.
    set =
      "user_id = toUUID(transform(toString(user_id), [#{froms}], [#{tos}], toString(user_id)))"

    where = "IN PARTITION ID '#{partition}' WHERE (env_id, user_id) IN (#{keys})"

    case opts[:mode] || :mutation do
      :mutation ->
        on_cluster = if c = opts[:cluster], do: "ON CLUSTER #{c}", else: ""
        "ALTER TABLE #{db}.#{table} #{on_cluster} UPDATE #{set} #{where}"

      :lightweight ->
        "UPDATE #{db}.#{table} SET #{set} #{where}"
    end
  end

  defp pending(conn, db) do
    Stream.unfold(0, fn offset ->
      rows =
        Ch.query!(
          conn,
          """
          SELECT toString(env_id), toString(from_user_id), toString(to_user_id)
          FROM #{db}.user_id_overrides FINAL
          WHERE squashed = 0 AND created_at < now() - INTERVAL 1 HOUR
          ORDER BY env_id, from_user_id LIMIT 10000 OFFSET {o:UInt64}
          """,
          %{"o" => offset}
        ).rows

      if rows == [], do: nil, else: {rows, offset + 10_000}
    end)
    |> Enum.flat_map(fn rows -> Enum.map(rows, &List.to_tuple/1) end)
  end

  # partition id => pairs whose `from` id has rows in that partition
  defp partitions(conn, db, table, overrides) do
    overrides
    |> Enum.chunk_every(10_000)
    |> Enum.flat_map(fn chunk ->
      by_from = Map.new(chunk, fn {_, f, _} = pair -> {f, pair} end)

      Ch.query!(
        conn,
        "SELECT DISTINCT _partition_id, toString(user_id) FROM #{db}.#{table} WHERE user_id IN {f:Array(UUID)}",
        %{"f" => Map.keys(by_from)},
        multipart: true
      ).rows
      |> Enum.map(fn [p, f] -> {p, Map.fetch!(by_from, f)} end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp mark_squashed!(_conn, _db, []), do: :ok

  defp mark_squashed!(conn, db, overrides) do
    for chunk <- Enum.chunk_every(overrides, 10_000) do
      Ch.query!(
        conn,
        """
        INSERT INTO #{db}.user_id_overrides
        SELECT env_id, from_user_id, to_user_id, from_distinct_id, reason, version + 1, 1, is_deleted, created_at
        FROM #{db}.user_id_overrides FINAL WHERE squashed = 0 AND from_user_id IN {f:Array(UUID)}
        """,
        %{"f" => Enum.map(chunk, &elem(&1, 1))},
        multipart: true
      )
    end

    :ok
  end

  @doc "Polls `system.mutations` on `conn` until no mutation of `table` is pending; raises on a failure."
  def await_mutations!(
        conn,
        db,
        table,
        deadline \\ System.monotonic_time(:millisecond) + 3_600_000
      ) do
    %{rows: [[pending, fail]]} =
      Ch.query!(
        conn,
        "SELECT countIf(NOT is_done), anyIf(latest_fail_reason, latest_fail_reason != '') FROM system.mutations WHERE database = {d:String} AND table = {t:String}",
        %{"d" => db, "t" => table}
      )

    cond do
      fail != "" ->
        raise "mutation failed: #{fail}"

      pending == 0 ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "mutations still pending"

      true ->
        Process.sleep(200)
        await_mutations!(conn, db, table, deadline)
    end
  end

  defp vars(db, opts) do
    db
    |> Migrator.vars(opts[:cluster])
    |> Map.put("table", opts[:table] || "events")
  end

  defp run!(conn, sql, vars), do: Ch.query!(conn, Migrator.render(sql, vars))
end
