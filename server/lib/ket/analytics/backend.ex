defmodule Ket.Analytics.Backend do
  @moduledoc """
  An analytics database backend (11 §3.2). `Ket.Analytics` picks one from `KET_ANALYTICS_DB` and forwards every
  call; no other context talks to a database driver.

  `conn` options take a pool atom (`:read`, `:write`, `:batch`) or a backend connection (tests pass their own).
  Statements are `{sql, params}` with params by name; the SQL comes from `Ket.Analytics.Dialect` helpers, so it is
  in the backend's own dialect. Write options: `:columns` (insert order), `:types` (logical types, the
  ClickHouse type names of `Ket.Analytics.Schema`), `:token` (idempotency token: a replayed insert with the same
  token and rows is dropped), `:settings` (backend settings, ignored by a backend without them), `:mark` (delete and
  update: a DSR write whose erased values the physical purge must remove from storage; `physical_purge: :rewrite`).
  """
  alias Ket.Analytics.{Capabilities, Error, Result}

  @type conn :: :read | :write | :batch | GenServer.server()
  @type stmt :: {iodata, map | list}
  @type table :: String.t() | atom
  @type rows :: [list]

  # lifecycle; `boot` is the parsed `config :ket, :boot`
  @callback name() :: :clickhouse | :duckdb | :doris
  @callback configured?(boot :: keyword) :: boolean
  @callback child_specs(boot :: keyword) :: [Supervisor.child_spec()]
  @callback migrate(boot :: keyword) :: [pos_integer]
  @callback pending?(boot :: keyword) :: boolean
  @callback pending_versions(boot :: keyword) :: {:ok, [pos_integer]} | {:error, term}
  @callback server_info(boot :: keyword) ::
              {:ok, %{version: String.t(), now: DateTime.t()}} | {:error, term}
  @callback running?() :: boolean
  @callback ping(conn, timeout) :: :ok | {:error, term}
  @callback capabilities() :: Capabilities.t()
  @callback dialect() :: module
  @callback database(boot :: keyword) :: String.t()

  # writes
  @callback encode(rows, types :: [String.t()]) :: iodata
  @callback row_env(encoded_row :: binary) :: binary
  @callback insert(table, rows, opts :: keyword) :: :ok | {:error, term}
  @callback insert_encoded(table, iodata, opts :: keyword) :: :ok | {:error, term}
  @callback insert_select(table, stmt, opts :: keyword) :: :ok | {:error, term}
  @callback delete(table, where :: stmt, opts :: keyword) :: :ok | {:error, term}
  @callback update(table, set :: String.t(), where :: stmt, opts :: keyword) ::
              :ok | {:error, term}
  @callback purge_physical(table, opts :: keyword) :: :ok | {:error, term}

  # the batcher's boot check (02 §6.6): the table has the columns a writer sends
  @callback verify_columns(table, columns :: [String.t()], types :: [String.t()], opts :: keyword) ::
              :ok | {:error, {expected :: list, actual :: list}}

  # reads
  @callback query(stmt, opts :: keyword) :: {:ok, Result.t()} | {:error, Error.t() | term}
  @callback query!(stmt, opts :: keyword) :: Result.t()
  @callback stream(stmt, opts :: keyword, (Enumerable.t() -> term)) ::
              {:ok, term} | {:error, term}
  @callback estimate(stmt, opts :: keyword) :: {:ok, map} | {:error, term}
  @callback cancel(query_id :: String.t(), opts :: keyword) :: :ok
  @callback progress(query_id_prefix :: String.t(), opts :: keyword) :: map
  @callback describe(table, opts :: keyword) :: {:ok, [[String.t()]]} | {:error, term}

  # the backend's own health for the KRM self-report (26 §10.3): `{metric, labels, value}` in the `ket.analytics.*`
  # namespace; what cannot be read is left out (never an error)
  @callback health(opts :: keyword) :: [{String.t(), %{String.t() => String.t()}, number}]

  # a backup copy of an embedded database (`Ket.Analytics.backup/1`); `{:ok, :none}` on a server backend
  @callback backup(opts :: keyword) :: {:ok, term} | {:error, term}

  # SQL editor isolation (02 §10.7.4)
  @callback editor_ensure(env_id :: String.t(), opts :: keyword) ::
              {:ok, keyword} | {:error, term}
  @callback editor_drop(env_id :: String.t(), opts :: keyword) :: :ok | {:error, term}
  @callback editor_forget(env_id :: String.t(), opts :: keyword) :: :ok
  @callback editor_check(sql :: String.t(), env_id :: String.t()) :: :ok | {:error, term}

  # a share's scope (21 §9.1, `Ket.Analytics.Scope`): users with row policies, or filtered views
  @callback scope_ensure(Ket.Analytics.Scope.t(), opts :: keyword) ::
              {:ok, Ket.Analytics.Scope.creds()} | {:error, term}
  @callback scope_forget(Ket.Analytics.Scope.t(), opts :: keyword) :: :ok
  @callback scope_sweep(keep :: [String.t()], opts :: keyword) ::
              {:ok, non_neg_integer} | {:error, term}
  @callback scope_version() :: String.t()

  # export files written for Ket to upload (`COPY … TO`, Doris paged rows; 11 §4.4; #195, #198): `{:ok, %{path,
  # bytes}}`; `{:object, destination, path}` is a destination the database writes itself (Doris `INTO OUTFILE`:
  # `{:ok, %{files: names}}`) or `{:error, :unsupported}`. A backend that writes to destinations itself
  # (ClickHouse `INSERT INTO FUNCTION`, `Ket.Pipelines.Export`) answers `{:error, :unsupported}`.
  @callback export(
              stmt,
              target :: String.t() | {:object, map, String.t()},
              format :: {atom, atom},
              opts :: keyword
            ) ::
              {:ok, map} | {:error, term}
  @doc """
  `verify_columns/4` from a `describe/2` result: the described `[name, type]` rows must be `columns` with `types`,
  in order (a `JSON(...)` column is sent as `String`). A describe error raises (the batcher's boot check).
  """
  @spec verify_described({:ok, [list]} | {:error, term}, [String.t()], [String.t()]) ::
          :ok | {:error, {list, list}}
  def verify_described({:ok, rows}, columns, types) do
    actual =
      for [name, type | _] <- rows,
          do: {name, if(String.starts_with?(type, "JSON"), do: "String", else: type)}

    expected = Enum.zip(columns, types)
    if actual == expected, do: :ok, else: {:error, {expected, actual}}
  end

  def verify_described({:error, e}, _columns, _types) when is_exception(e), do: raise(e)

  def verify_described({:error, e}, _columns, _types),
    do: raise(RuntimeError, "analytics describe failed: #{inspect(e)}")
end
