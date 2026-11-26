defmodule Ket.Users.Identity.Store do
  @moduledoc false
  # ClickHouse side of identity (02 §7.1 `user_id_overrides`). Ids are 16-byte binaries. The latest version of a key
  # wins and an `is_deleted` row (unmerge) maps the id to itself, as in the `user_id_overrides_latest` view (spike
  # S-I1); both are reported here as `nil` (no override) with that row's version, so a new decision outranks it.
  # Connections: `config :ket, Ket.Users, ch: pool` for both, else `:write` / `:read`.

  alias Ket.Users.Identity

  @types ~w(UUID UUID UUID String Int8 UInt64 UInt8 UInt8) ++ ["DateTime64(3, 'UTC')"]
  @columns ~w(env_id from_user_id to_user_id from_distinct_id reason version squashed is_deleted created_at)
  @to "argMax(if(is_deleted = 1, from_user_id, to_user_id), version)"

  @doc "The latest mapping of each of `ids` that has a row: `%{from => {to | nil, version, from_distinct_id}}`."
  def latest!(_env, []), do: %{}

  def latest!(env, ids) do
    """
    SELECT from_user_id, #{@to}, max(version), argMax(from_distinct_id, version)
    FROM user_id_overrides WHERE env_id = {env:UUID} AND from_user_id IN {ids:Array(UUID)}
    GROUP BY from_user_id
    """
    |> rows!(env, ids)
    |> mappings()
  end

  @doc "The ids whose latest mapping is one of `tos` (bloom index `idx_to`), same shape as `latest!/2`."
  def pointing_to!(env, tos) do
    """
    SELECT from_user_id, #{@to} AS target, max(version), argMax(from_distinct_id, version)
    FROM user_id_overrides
    WHERE env_id = {env:UUID} AND from_user_id IN (
      SELECT from_user_id FROM user_id_overrides WHERE env_id = {env:UUID} AND to_user_id IN {ids:Array(UUID)})
    GROUP BY from_user_id
    HAVING target IN {ids:Array(UUID)}
    """
    |> rows!(env, tos)
    |> mappings()
  end

  @doc """
  Rows are `[env, from, to, from_distinct_id, reason_code, version, squashed, is_deleted, created_at]`. Server-side
  batched (`async_insert`) across the concurrent identity callers, and it returns once the rows are in a part, so a
  decision is durable and readable when this returns.
  """
  def insert!([]), do: :ok

  def insert!(rows) do
    Ket.Analytics.insert!("user_id_overrides", rows,
      conn: pool(:write),
      columns: @columns,
      types: @types,
      settings: [async_insert: 1, wait_for_async_insert: 1]
    )

    # merges and chain_flatten rows: insight results over unique users are stale
    for env <- rows |> Enum.map(&hd/1) |> Enum.uniq(),
        do: Identity.overrides_changed(Ecto.UUID.load!(env))

    :ok
  end

  @doc "`$identify` / `$create_alias` events received in `[since_ms, until_ms)`, oldest first (+ received_at µs)."
  def identity_events!(env, since_ms, until_ms) do
    sql = """
    SELECT event, anonymous_id, app_user_id, toString(properties), identity_verified,
      toUnixTimestamp64Micro(received_at)
    FROM events
    WHERE env_id = {env:UUID} AND event IN ('$identify', '$create_alias')
      AND received_at >= fromUnixTimestamp64Milli({since:Int64})
      AND received_at < fromUnixTimestamp64Milli({until:Int64})
    ORDER BY received_at, uuid
    """

    Ket.Analytics.query!({sql, %{"env" => str(env), "since" => since_ms, "until" => until_ms}},
      conn: pool(:read)
    ).rows
  end

  @doc "16-byte ids of the envs with identity events received in `[since_ms, until_ms)` (minmax `idx_received`)."
  def identity_envs!(since_ms, until_ms) do
    sql = """
    SELECT DISTINCT env_id FROM events
    WHERE event IN ('$identify', '$create_alias')
      AND received_at >= fromUnixTimestamp64Milli({since:Int64})
      AND received_at < fromUnixTimestamp64Milli({until:Int64})
    """

    for [env] <-
          Ket.Analytics.query!({sql, %{"since" => since_ms, "until" => until_ms}},
            conn: pool(:read)
          ).rows,
        do: bin(env)
  end

  defp rows!(sql, env, ids),
    do:
      Ket.Analytics.query!({sql, %{"env" => str(env), "ids" => Enum.map(ids, &str/1)}},
        conn: pool(:read)
      ).rows

  defp mappings(rows) do
    Map.new(rows, fn [from, to, v, d] ->
      {from, to} = {bin(from), bin(to)}
      {from, {if(to != from, do: to), v, d}}
    end)
  end

  @doc "True when an analytics connection is configured or the analytics pools run on this node."
  def available?,
    do: Application.get_env(:ket, Ket.Users, [])[:ch] != nil or Ket.Analytics.running?()

  defp pool(kind) do
    Application.get_env(:ket, Ket.Users, [])[:ch] ||
      if kind == :write, do: :write, else: :read
  end

  defp str(<<_::128>> = b), do: Ecto.UUID.cast!(b)
  defp bin(<<_::128>> = b), do: b
  defp bin(s) when is_binary(s), do: Ecto.UUID.dump!(s)
end
