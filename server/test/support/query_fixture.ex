defmodule Ket.QueryFixture do
  @moduledoc false
  use Boundary, check: [in: false, out: false]

  # A throwaway analytics database migrated with the real migrations, a writer connection and a read pool
  # with the production settings (ClickHouse: `readonly = 2`, 01 §6.2), for the backend of the running
  # Ket.AnalyticsCase (11 §8). Drop with `drop/1` in `on_exit`.
  # DuckDB: a migrated temp file per module (`Ket.DuckDBFixture`); the inserts go through `Ket.Analytics.insert/3`
  # with the same values as the ClickHouse SQL (event uuids are a hash of the id, as sipHash128 there).
  alias Ket.Analytics.CH.Migrator
  alias Ket.Analytics.DuckDB.Values
  alias Ket.Analytics.Schema

  @path Path.expand("../../priv/ch/migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  # a tile's queries queue on one connection: on a loaded machine they wait instead of being dropped
  @conn [
    hostname: @host,
    port: 18_123,
    username: "ket",
    password: "ket",
    queue_target: 5_000,
    queue_interval: 10_000
  ]

  @env "00000000-0000-0000-0000-0000000000e1"
  @other_env "00000000-0000-0000-0000-0000000000e2"

  def env, do: @env
  def conn, do: @conn
  def other_env, do: @other_env

  defp sid(s) when is_binary(s), do: s
  defp sid(n), do: uuid(n || 0)

  def uuid(n),
    do: "00000000-0000-0000-0000-" <> String.pad_leading(Integer.to_string(n, 16), 12, "0")

  def setup_db(backend \\ Ket.Analytics.name())

  def setup_db(:clickhouse) do
    db = "a30_q_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    canon = "ket_canon_#{db}"
    {:ok, w} = Ch.start_link(@conn)

    Migrator.run(w,
      database: db,
      path: @path,
      canon_fn: canon,
      dict_user: "ket",
      dict_password: "ket"
    )

    {:ok, r} =
      Ch.start_link(
        @conn ++
          [settings: [readonly: 2, max_execution_time: 30, max_memory_usage: 2_000_000_000]]
      )

    %{backend: :clickhouse, db: db, canon: canon, w: w, r: r}
  end

  def setup_db(:duckdb) do
    %{duck: owner} = Ket.DuckDBFixture.start()
    %{backend: :duckdb, db: "ket", canon: "ket_canon", w: owner, r: owner}
  end

  @doc "A read connection to the running backend with no database of its own (statements over literals)."
  def read_conn(backend \\ Ket.Analytics.name())

  def read_conn(:clickhouse) do
    {:ok, r} = Ch.start_link(@conn ++ [settings: [readonly: 2]])
    r
  end

  def read_conn(:duckdb), do: Ket.DuckDBFixture.start().duck

  # the DuckDB file goes with the test supervisor
  def drop(%{backend: :duckdb}), do: :ok

  def drop(%{db: db, canon: canon}) do
    {:ok, c} = Ch.start_link(@conn)
    Ch.query!(c, "DROP FUNCTION IF EXISTS #{canon}")
    Ch.query!(c, "DROP DATABASE IF EXISTS #{db}")
  end

  @doc """
  Inserts events. A row is `{id, user_n, event, "2026-03-01 10:00:00", opts}`; `opts`: `props` (map),
  `env`, `session` (uuid n, or a uuid string), `received` (received_at, default `ts`), `bot`, `os`, `country`, `group0`, `group1`, `path` (pathname), `screen` (screen_name).
  """
  def events(%{backend: :duckdb} = fx, rows) do
    cols =
      ~w(env_id ts event uuid distinct_id user_id session_id is_bot retention_days received_at os country_code group_0 group_1 pathname screen_name properties)

    values =
      for {id, user, event, ts, opts} <- rows do
        [
          opts[:env] || @env,
          ts,
          event,
          hash_uuid(id),
          id,
          uuid(user),
          sid(opts[:session]),
          opts[:bot] || 0,
          365,
          opts[:received] || ts
        ] ++
          [opts[:os] || "", opts[:country] || "", opts[:group0] || "", opts[:group1] || ""] ++
          [
            Keyword.get(opts, :path, ""),
            Keyword.get(opts, :screen, ""),
            Jason.encode!(Keyword.get(opts, :props, %{}))
          ]
      end

    insert(fx, "events", cols, values)
  end

  def events(%{db: db, w: w}, rows) do
    selects =
      for {id, user, event, ts, opts} <- rows do
        props = opts |> Keyword.get(:props, %{}) |> Jason.encode!() |> lit()

        """
        SELECT toUUID('#{opts[:env] || @env}'), toDateTime64('#{ts}', 3, 'UTC'), #{lit(event)},
          reinterpretAsUUID(sipHash128('#{id}')), '#{id}', toUUID('#{uuid(user)}'),
          toUUID('#{sid(opts[:session])}'), #{opts[:bot] || 0}, 365, toDateTime64('#{opts[:received] || ts}', 3, 'UTC'),
          #{lit(opts[:os] || "")}, #{lit(opts[:country] || "")}, #{lit(opts[:group0] || "")},
          #{lit(opts[:group1] || "")}, #{lit(Keyword.get(opts, :path, ""))}, #{lit(Keyword.get(opts, :screen, ""))},
          CAST(#{props} AS JSON)
        """
      end

    Ch.query!(
      w,
      """
      INSERT INTO #{db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, is_bot,
        retention_days, received_at, os, country_code, group_0, group_1, pathname, screen_name, properties)
      #{Enum.join(selects, "UNION ALL\n")}
      """,
      [],
      settings: [insert_deduplicate: 0, json_type_escape_dots_in_keys: 1]
    )

    :ok
  end

  @doc "User properties: `{user_n, key, json_value, value_type, version}`."
  def user_props(%{backend: :duckdb} = fx, rows) do
    insert(
      fx,
      "user_properties",
      ~w(env_id user_id key value value_type version is_deleted ts source_uuid),
      for(
        {user, key, value, type, version} <- rows,
        do: [@env, uuid(user), key, value, type, version, 0, now(), Ecto.UUID.generate()]
      )
    )
  end

  def user_props(%{db: db, w: w}, rows) do
    selects =
      for {user, key, value, type, version} <- rows do
        "SELECT toUUID('#{@env}'), toUUID('#{uuid(user)}'), #{lit(key)}, #{lit(value)}, '#{type}', #{version}, 0, now64(3), generateUUIDv4()"
      end

    Ch.query!(
      w,
      """
      INSERT INTO #{db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      #{Enum.join(selects, "\nUNION ALL\n")}
      """
    )
  end

  @doc "Group properties: `{type_index, group_key, key, json_value, value_type, version}`; opts `env`."
  def group_props(fx, rows, opts \\ [])
  def group_props(%{backend: :duckdb} = fx, rows, opts), do: group_props_duck(fx, rows, opts)

  def group_props(%{db: db, w: w}, rows, opts) do
    selects =
      for {i, group, key, value, type, version} <- rows do
        "SELECT toUUID('#{opts[:env] || @env}'), #{i}, #{lit(group)}, #{lit(key)}, #{lit(value)}, '#{type}', #{version}, 0, now64(3)"
      end

    Ch.query!(
      w,
      """
      INSERT INTO #{db}.group_properties (env_id, group_type_index, group_key, key, value, value_type, version, is_deleted, ts)
      #{Enum.join(selects, "\nUNION ALL\n")}
      """
    )
  end

  @doc "Merges user `from` into `to` and reloads the dictionary so `ket_canon` sees it now."
  def merge(%{backend: :duckdb} = fx, from, to) do
    insert(
      fx,
      "user_id_overrides",
      ~w(env_id from_user_id to_user_id from_distinct_id reason version is_deleted created_at),
      [[@env, uuid(from), uuid(to), "x", "identify", 1, 0, now()]]
    )
  end

  def merge(%{db: db, w: w}, from, to) do
    Ch.query!(w, """
    INSERT INTO #{db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    SELECT toUUID('#{@env}'), toUUID('#{uuid(from)}'), toUUID('#{uuid(to)}'), 'x', 'identify', 1, 0, now64(3)
    """)

    Ch.query!(w, "SYSTEM RELOAD DICTIONARY #{db}.user_overrides_dict")
  end

  @doc """
  Runs a test's ClickHouse-flavoured SQL on the fixture's backend (`Ch.query!/4` on ClickHouse). On DuckDB an
  `INSERT INTO t (cols) SELECT …|VALUES …` goes through `Ket.Analytics.insert_select/3` (the writer applies the
  table's layout and rollups, as ClickHouse's MVs do), `SYSTEM …` / `OPTIMIZE …` are no-ops (nothing to reload or
  merge) and anything else is a query through the function shim. Returns the result (`rows`).
  """
  def exec!(fx, sql, params \\ %{}, opts \\ [])

  def exec!(%{backend: :duckdb, w: w}, sql, params, _opts) do
    params = if params == [], do: %{}, else: params
    insert = ~r/\A\s*INSERT INTO\s+(?:\w+\.)?(\w+)\s*\(([^)]*)\)\s*(.*?)\s*\z/s

    cond do
      sql =~ ~r/\A\s*(SYSTEM|OPTIMIZE)\s/i ->
        %{rows: []}

      m = Regex.run(insert, sql) ->
        [_, table, cols, body] = m
        body = if body =~ ~r/\AVALUES\b/i, do: "SELECT * FROM (#{body})", else: body
        columns = cols |> String.split(",") |> Enum.map(&String.trim/1)
        :ok = Ket.Analytics.insert_select(table, {body, params}, columns: columns, conn: w)
        %{rows: []}

      true ->
        Ket.Analytics.query!({sql, params}, conn: w)
    end
  end

  def exec!(%{w: w}, sql, params, opts), do: Ch.query!(w, sql, params, opts)

  @doc """
  A writer connection whose bare table names are the fixture's (ClickHouse: a pool with `database: db`; DuckDB: the
  owner, whose search path is the Ket schema). Run SQL on it with `db_exec!/4`.
  """
  def db_conn(%{backend: :duckdb, w: w}), do: w

  def db_conn(%{db: db}) do
    {:ok, c} = Ch.start_link(@conn ++ [database: db])
    c
  end

  @doc "`exec!/4` on a `db_conn/1` connection."
  def db_exec!(fx, conn, sql, params \\ %{})
  def db_exec!(%{backend: :duckdb} = fx, _conn, sql, params), do: exec!(fx, sql, params)
  def db_exec!(_fx, conn, sql, params), do: Ch.query!(conn, sql, params)

  @doc "A connection to a database without Ket's tables (every insert fails at once)."
  def empty_conn(%{backend: :duckdb}) do
    id = Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    dir = Path.join(System.tmp_dir!(), "ket_duck_empty_#{id}")
    name = :"ket_duck_empty_#{id}"

    ExUnit.Callbacks.start_supervised!(
      {Ket.Analytics.DuckDB.Owner,
       name: name, path: Path.join(dir, "empty.duckdb"), threads: 1, single_node_check: false},
      id: name
    )

    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    name
  end

  def empty_conn(_fx) do
    {:ok, c} = Ch.start_link(@conn ++ [database: "system"])
    c
  end

  @doc "Group properties on DuckDB (same rows as the ClickHouse clause below)."
  def group_props_duck(fx, rows, opts) do
    insert(
      fx,
      "group_properties",
      ~w(env_id group_type_index group_key key value value_type version is_deleted ts),
      for(
        {i, group, key, value, type, version} <- rows,
        do: [opts[:env] || @env, i, group, key, value, type, version, 0, now()]
      )
    )
  end

  @doc """
  Inserts `rows` (value lists in `columns` order, the forms `Ket.Analytics.insert/3` takes) into `table` of the
  fixture database on either backend.
  """
  def insert(%{db: db, w: w}, table, columns, rows) do
    types = Map.new(Schema.table(table).columns, &{&1.name, &1.type})

    Ket.Analytics.insert!("#{db}.#{table}", rows,
      columns: columns,
      types: Enum.map(columns, &Map.fetch!(types, &1)),
      conn: w
    )
  end

  @doc "A string literal in the backend's SQL (ClickHouse escapes with backslashes, DuckDB doubles quotes)."
  def str(%{backend: :duckdb}, s), do: "'" <> String.replace(s, "'", "''") <> "'"
  def str(_fx, s), do: lit(s)

  @doc "Now at millisecond precision (version and ts columns)."
  def now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond)

  # the event uuid of an id (ClickHouse: reinterpretAsUUID(sipHash128(id)); any stable hash serves)
  defp hash_uuid(id),
    do: :crypto.hash(:md5, to_string(id)) |> Values.uuid()

  defp lit(s),
    do:
      "'" <>
        (s |> to_string() |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")) <> "'"
end
