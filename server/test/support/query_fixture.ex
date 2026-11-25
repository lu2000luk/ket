defmodule Ket.QueryFixture do
  @moduledoc false
  use Boundary, check: [in: false, out: false]

  # A throwaway analytics database migrated with the real migrations, a writer connection and a read pool
  # with the production settings (ClickHouse: `readonly = 2`, 01 §6.2), for the backend of the running
  # Ket.AnalyticsCase (11 §8). Drop with `drop/1` in `on_exit`.
  # shortcut: only ClickHouse has a fixture; #193 adds the DuckDB clause of setup_db/1, drop/1 and the inserts.
  alias Ket.Analytics.CH.Migrator

  @path Path.expand("../../priv/ch/migrations", __DIR__)
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]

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

  @doc "A read connection to the running backend with no database of its own (statements over literals)."
  def read_conn(backend \\ Ket.Analytics.name())

  def read_conn(:clickhouse) do
    {:ok, r} = Ch.start_link(@conn ++ [settings: [readonly: 2]])
    r
  end

  def drop(%{db: db, canon: canon}) do
    {:ok, c} = Ch.start_link(@conn)
    Ch.query!(c, "DROP FUNCTION IF EXISTS #{canon}")
    Ch.query!(c, "DROP DATABASE IF EXISTS #{db}")
  end

  @doc """
  Inserts events. A row is `{id, user_n, event, "2026-03-01 10:00:00", opts}`; `opts`: `props` (map),
  `env`, `session` (uuid n, or a uuid string), `bot`, `os`, `country`, `group0`, `group1`, `path` (pathname), `screen` (screen_name).
  """
  def events(%{db: db, w: w}, rows) do
    selects =
      for {id, user, event, ts, opts} <- rows do
        props = opts |> Keyword.get(:props, %{}) |> Jason.encode!() |> lit()

        """
        SELECT toUUID('#{opts[:env] || @env}'), toDateTime64('#{ts}', 3, 'UTC'), #{lit(event)},
          reinterpretAsUUID(sipHash128('#{id}')), '#{id}', toUUID('#{uuid(user)}'),
          toUUID('#{sid(opts[:session])}'), #{opts[:bot] || 0}, 365, toDateTime64('#{ts}', 3, 'UTC'),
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
  def group_props(%{db: db, w: w}, rows, opts \\ []) do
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
  def merge(%{db: db, w: w}, from, to) do
    Ch.query!(w, """
    INSERT INTO #{db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    SELECT toUUID('#{@env}'), toUUID('#{uuid(from)}'), toUUID('#{uuid(to)}'), 'x', 'identify', 1, 0, now64(3)
    """)

    Ch.query!(w, "SYSTEM RELOAD DICTIONARY #{db}.user_overrides_dict")
  end

  defp lit(s),
    do:
      "'" <>
        (s |> to_string() |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")) <> "'"
end
