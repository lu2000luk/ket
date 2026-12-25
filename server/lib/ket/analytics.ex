defmodule Ket.Analytics do
  @moduledoc """
  The one seam to the analytics database (11 §3, R-25). Every analytics call in `lib/` goes through here; only the
  backend modules (`Ket.Analytics.CH`, ...) talk to a driver. The backend is `KET_ANALYTICS_DB` (`analytics_db` in
  `config :ket, :boot`, default `clickhouse`); the functions mirror `Ket.Analytics.Backend` without the backend.

  Connections: `conn:` takes a pool atom (`:read`, the default for reads; `:write`, the default for writes;
  `:batch` for long jobs) or a backend connection a test started. Statements are `{sql, params}`; build the SQL
  with the active `dialect/0` (`Ket.Analytics.Dialect`). Errors are `%Ket.Analytics.Error{}` with a neutral
  `kind`, or the transport's reason (an unreachable pool), which `Ket.Error.ch_unavailable/2` turns into
  `unavailable`.

  `Ket.Analytics.Schema` describes every table (columns, logical types, keys, TTLs, headers) from the migrations;
  `Ket.Analytics.Capabilities` says what the backend can do. Code branches on capabilities, never on `name/0`.
  """
  use Boundary,
    deps: [Ket.CH, Ket.Cluster, Ket.Config, Ket.Error, Ket.Repo, Ket.Trace],
    exports: [
      Backend,
      Capabilities,
      Dialect,
      Dialect.CH,
      Dialect.Doris,
      Dialect.DuckDB,
      Error,
      Freeze,
      Janitor,
      Migrate,
      Jobs.Backup,
      Result,
      Rollups,
      Schema,
      Scope
    ]

  alias Ket.Analytics.{Capabilities, Error, Freeze, Janitor, Result, Scope}
  alias Ket.Analytics.CH.Migrator
  alias Ket.Analytics.Jobs.Backup

  @backends %{
    clickhouse: Ket.Analytics.CH,
    doris: Ket.Analytics.Doris,
    duckdb: Ket.Analytics.DuckDB
  }
  @override :ket_analytics_backend
  @used {__MODULE__, :overrides}

  @doc "The backend names `KET_ANALYTICS_DB` accepts (each later backend issue adds its own)."
  @spec names() :: [atom]
  def names, do: Map.keys(@backends)

  @doc "The active backend module (`KET_ANALYTICS_DB`, default `clickhouse`)."
  @spec backend(keyword) :: module
  # read per call (an ETS lookup), so tests and `ket migrate` can point a node at another backend
  def backend(boot \\ boot()), do: Map.fetch!(@backends, boot[:analytics_db] || :clickhouse)

  @doc """
  Runs `fun` with `name` as this process's backend: every call here that does not take a boot config (the
  dialect, queries, writes) uses it, the node's `KET_ANALYTICS_DB` stays as it is. The shared analytics suite
  and the per-dialect golden SQL (11 §8) use it; `ket migrate` reads one backend while writing another.
  """
  @spec with_backend(atom, (-> result)) :: result when result: var
  def with_backend(name, fun) do
    prev = put_backend(name)

    try do
      fun.()
    after
      put_backend(prev)
    end
  end

  @doc "Sets (`nil` clears) this process's backend override of `with_backend/2`; returns the previous one."
  @spec put_backend(atom | nil) :: atom | nil
  def put_backend(nil), do: Process.delete(@override)

  def put_backend(name) do
    unless Map.has_key?(@backends, name),
      do: raise(ArgumentError, "unknown analytics backend #{inspect(name)}: #{inspect(names())}")

    # the lookup below costs nothing on a node that never overrides
    unless :persistent_term.get(@used, false), do: :persistent_term.put(@used, true)
    Process.put(@override, name)
  end

  @doc """
  Wraps `fun` so it runs under this process's backend override wherever it is called (a hot refresh, a watchdog
  spawned without `$callers`). Processes started with `$callers` (`Task`) inherit the override anyway.
  """
  @spec bind((-> result)) :: (-> result) when result: var
  def bind(fun) do
    case override() do
      nil -> fun
      name -> fn -> with_backend(name, fun) end
    end
  end

  # this process's override, else the nearest `$callers` (Task processes) or `$ancestors` one's (a GenServer a test
  # started under its own supervisor)
  defp override do
    if :persistent_term.get(@used, false) do
      Process.get(@override) ||
        Enum.find_value(
          Process.get(:"$callers", []) ++ Process.get(:"$ancestors", []),
          &caller_override/1
        )
    end
  end

  defp caller_override(pid) when not is_pid(pid), do: nil

  defp caller_override(pid) do
    case :erlang.process_info(pid, {:dictionary, @override}) do
      {{:dictionary, @override}, name} when is_atom(name) and name != :undefined -> name
      _ -> nil
    end
  end

  @doc "The active backend's name: `:clickhouse`, `:duckdb` or `:doris`."
  @spec name() :: atom
  def name, do: backend().name()

  @spec capabilities() :: Capabilities.t()
  def capabilities, do: backend().capabilities()

  @doc "The `Ket.Analytics.Dialect` module of the active backend."
  @spec dialect() :: module
  def dialect, do: backend().dialect()

  @doc "The analytics database this install migrated (`ket` unless the connection URL names one)."
  @spec database(keyword) :: String.t()
  def database(boot \\ boot()), do: backend(boot).database(boot)

  # ---- lifecycle ----

  @doc "True when the boot config names an analytics database (else this node runs without one)."
  @spec configured?(keyword) :: boolean
  def configured?(boot \\ boot()), do: backend(boot).configured?(boot)

  @doc "The pools and owner processes of the backend, started after its migrations (`Ket.Boot`)."
  @spec child_specs(keyword) :: [Supervisor.child_spec()]
  def child_specs(boot), do: backend(boot).child_specs(boot)

  @doc "Applies pending migrations (idempotent, forward-only); returns the applied versions."
  @spec migrate(keyword) :: [pos_integer]
  def migrate(boot), do: backend(boot).migrate(boot)

  @doc "True when migrations are pending (or the database does not exist yet)."
  @spec pending?(keyword) :: boolean
  def pending?(boot), do: backend(boot).pending?(boot)

  @doc """
  The migration versions the database of `boot` lacks (`ket schema status`): all of them when it does not exist
  yet; `{:error, reason}` when it is unreachable.
  """
  @spec pending_versions(keyword) :: {:ok, [pos_integer]} | {:error, term}
  def pending_versions(boot \\ boot()), do: backend(boot).pending_versions(boot)

  @doc "One round trip to the database of `boot` (`ket doctor`, `ket migrate`): `%{version, now}`."
  @spec server_info(keyword) :: {:ok, %{version: String.t(), now: DateTime.t()}} | {:error, term}
  def server_info(boot \\ boot()), do: backend(boot).server_info(boot)

  @doc "True when this node runs the backend's pools."
  @spec running?() :: boolean
  def running?, do: backend().running?()

  @doc "The newest analytics schema version this build ships (every backend has the same versions, 11 §6.2)."
  @spec schema_version() :: pos_integer | nil
  def schema_version, do: List.last(Migrator.versions())

  @doc "`:ok` when `conn` (`:read` or `:write`) answers within `timeout` ms."
  @spec ping(Ket.Analytics.Backend.conn(), timeout) :: :ok | {:error, term}
  def ping(conn, timeout \\ 5_000), do: backend().ping(conn, timeout)

  # ---- writes ----

  @doc "Encodes `rows` for `insert_encoded/3` (opaque bytes; the batcher sizes and hashes them)."
  @spec encode([list], [String.t()]) :: iodata
  def encode(rows, types), do: backend().encode(rows, types)

  @doc "The 16-byte `env_id` (first column) of one row `encode/2` produced."
  @spec row_env(binary) :: binary
  def row_env(row), do: backend().row_env(row)

  @doc "Inserts `rows` (value lists in `:columns` order, `:types` per column). Options: see the moduledoc."
  @spec insert(String.t() | atom, [list], keyword) :: :ok | {:error, term}
  def insert(table, rows, opts), do: gated(fn -> backend().insert(table, rows, opts) end)

  @doc "Like `insert/3`, raising the error."
  @spec insert!(String.t() | atom, [list], keyword) :: :ok
  def insert!(table, rows, opts) do
    case insert(table, rows, opts) do
      :ok -> :ok
      {:error, %Error{} = e} -> raise e
      {:error, e} when is_exception(e) -> raise e
      {:error, e} -> raise RuntimeError, "analytics insert failed: #{inspect(e)}"
    end
  end

  @doc "Inserts rows `encode/2` produced. `:token` makes a replay with the same rows a no-op."
  @spec insert_encoded(String.t() | atom, iodata, keyword) :: :ok | {:error, term}
  def insert_encoded(table, data, opts),
    do: gated(fn -> backend().insert_encoded(table, data, opts) end)

  @doc """
  An insert token from the rows themselves (`<node>:<table>:<sha256>`), for writers that retry a buffer after an
  error: a retry of a write that did commit (a timeout) is then dropped instead of doubling the rows. nil on
  ClickHouse (`insert_dedup: :token`), whose writers never sent one: there it would also drop a legitimate
  identical batch inside the dedup window.
  """
  @spec content_token(String.t() | atom, iodata) :: String.t() | nil
  def content_token(table, data) do
    if capabilities().insert_dedup == :token do
      nil
    else
      hash = :crypto.hash(:sha256, data) |> binary_part(0, 16) |> Base.encode16(case: :lower)
      "#{node()}:#{table}:#{hash}"
    end
  end

  @doc "`INSERT INTO table [(columns)] <select>`; `columns:` names the select's columns (default: all, in order)."
  @spec insert_select(String.t() | atom, Ket.Analytics.Backend.stmt(), keyword) ::
          :ok | {:error, term}
  def insert_select(table, stmt, opts \\ []),
    do: gated(fn -> backend().insert_select(table, stmt, opts) end)

  @doc "Deletes the rows matching `where`, waited for: they are invisible when it returns."
  @spec delete(String.t() | atom, Ket.Analytics.Backend.stmt(), keyword) :: :ok | {:error, term}
  def delete(table, where, opts \\ []), do: gated(fn -> backend().delete(table, where, opts) end)

  @doc """
  Updates the rows matching `where` (`set` is the `col = expr, ...` list), waited for. `from:` adds a FROM clause
  (`UPDATE t SET c = o.x FROM (…) AS o WHERE …`) on the backends with synchronous updates.
  """
  @spec update(String.t() | atom, String.t(), Ket.Analytics.Backend.stmt(), keyword) ::
          :ok | {:error, term}
  def update(table, set, where, opts \\ []),
    do: gated(fn -> backend().update(table, set, where, opts) end)

  @doc """
  `:ok` when `table` has the `columns` (of logical `types`) a writer sends, else `{:error, {expected, actual}}`
  (02 §6.6 risk; the batcher's boot check). Options: `:conn` (default `:read`).
  """
  @spec verify_columns(String.t() | atom, [String.t()], [String.t()], keyword) ::
          :ok | {:error, {list, list}}
  def verify_columns(table, columns, types, opts \\ []),
    do: backend().verify_columns(table, columns, types, opts)

  @doc "Physically removes deleted rows of `table` (06 §5.6.2)."
  @spec purge_physical(String.t() | atom, keyword) :: :ok | {:error, term}
  def purge_physical(table, opts \\ []),
    do: gated(fn -> backend().purge_physical(table, opts) end)

  # the write freeze (11 §10.5): every write is refused like an unavailable database until it lifts
  defp gated(fun) do
    if Freeze.frozen?(),
      do:
        {:error,
         %Error{kind: :frozen, message: "analytics writes are frozen (ket analytics freeze)"}},
      else: fun.()
  end

  # ---- reads ----

  @doc "Runs one statement. Options: `:conn` (default `:read`), `:settings`, `:timeout`, backend options."
  @spec query(Ket.Analytics.Backend.stmt(), keyword) :: {:ok, Result.t()} | {:error, term}
  def query(stmt, opts \\ []) do
    # 13 §15.2 `analytics.query`: a client span with the backend and the ClickHouse query id when one is set
    span = Ket.Trace.start_span("analytics.query", query_attrs(opts), :client)
    result = backend().query(stmt, opts)
    Ket.Trace.end_span(span, if(match?({:ok, _}, result), do: [], else: [error: "query failed"]))
    result
  end

  defp query_attrs(opts) do
    query_id = opts |> Keyword.get(:settings, []) |> settings_query_id()

    %{"db.system.name" => backend_name(), "ket.query_id" => query_id}
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp settings_query_id(settings) when is_list(settings) or is_map(settings),
    do: settings[:query_id]

  defp settings_query_id(_), do: nil

  defp backend_name, do: backend() |> Module.split() |> List.last() |> String.downcase()

  @doc "Like `query/2`, raising the error."
  @spec query!(Ket.Analytics.Backend.stmt(), keyword) :: Result.t()
  def query!(stmt, opts \\ []), do: backend().query!(stmt, opts)

  @doc """
  Streams a large result: `fun` gets the enumerable of chunks (`chunk.data` is one part of the body in the
  `:format` asked for) and its return value comes back as `{:ok, value}`.
  """
  @spec stream(Ket.Analytics.Backend.stmt(), keyword, (Enumerable.t() -> term)) ::
          {:ok, term} | {:error, term}
  def stream(stmt, opts, fun), do: backend().stream(stmt, opts, fun)

  @doc "The planner's row estimate of a statement."
  @spec estimate(Ket.Analytics.Backend.stmt(), keyword) :: {:ok, map} | {:error, term}
  def estimate(stmt, opts \\ []), do: backend().estimate(stmt, opts)

  @doc "Cancels a running statement by query id (`prefix: true`: every id starting with it). Never fails."
  @spec cancel(String.t(), keyword) :: :ok
  def cancel(id, opts \\ []), do: backend().cancel(id, opts)

  @doc "Progress of the running statements whose query id starts with `prefix` (`%{}` when unknown)."
  @spec progress(String.t(), keyword) :: map
  def progress(prefix, opts \\ []), do: backend().progress(prefix, opts)

  @doc "The columns of `table` as `[name, logical type]` rows (the ingest boot check, `Ket.Ingest.Rows.verify/2`)."
  @spec describe(String.t() | atom, keyword) :: {:ok, [list]} | {:error, term}
  def describe(table, opts \\ []), do: backend().describe(table, opts)

  @doc """
  A backup of an embedded analytics database (`{:ok, path}`); `{:ok, :none}` on a server backend, which its own
  tooling backs up. Options: `:keep` (copies kept), `:dir`, `:conn`.
  """
  @spec backup(keyword) :: {:ok, term} | {:error, term}
  def backup(opts \\ []), do: backend().backup(opts)

  @doc """
  The backend's own health as `{metric, labels, value}` (`ket.analytics.*`, 26 §10.3; the KRM self-report): ClickHouse
  running queries, merges, memory tracking, connections, parts per table (top 20) and replication queue; DuckDB file
  and WAL size, memory against `memory_limit` and the owner's queue; Doris frontends and backends (alive, version,
  tablets, disk use). `opts`: `conn`, `database` (and DuckDB `path`, `owner`). What cannot be read is left out.
  """
  @spec health(keyword) :: [{String.t(), %{String.t() => String.t()}, number}]
  def health(opts \\ []) do
    backend().health(opts)
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc "This context's `Ket.Jobs` contribution: the hourly TTL janitor and the daily embedded backup (`ch_maint`)."
  def jobs, do: [crontab: [Janitor.cron(), Backup.cron()]]

  @doc """
  True when Ket drives exports (`Ket.Pipelines.Export.Local`): the database cannot write every destination kind
  itself, so it writes a file Ket uploads (`export/4`: DuckDB `COPY`, Doris rows paged through Ket) or writes the
  kinds it can (Doris `INTO OUTFILE` to S3); false when it writes every destination itself (ClickHouse table
  functions, capability `server_export` with all four kinds).
  """
  @spec copies_exports?() :: boolean
  def copies_exports?, do: Enum.sort(capabilities().server_export) != [:azure, :file, :s3, :url]

  @doc """
  Writes the rows of `stmt` as `{format, compression}` to the local file `path`, or, for
  `{:object, destination, path}`, straight to the destination when the database writes that kind itself (Doris
  `INTO OUTFILE`: `{:ok, %{files: names}}`; else `{:error, :unsupported}`). See `copies_exports?/0`. Options:
  `:conn`, `:timeout`, `:order` (the columns a backend that pages the rows orders them by).
  """
  @spec export(
          Ket.Analytics.Backend.stmt(),
          String.t() | {:object, map, String.t()},
          {atom, atom},
          keyword
        ) ::
          {:ok, map} | {:error, term}
  def export(stmt, path, format, opts \\ []),
    do: backend().export(stmt, path, format, opts)

  # ---- SQL editor isolation (02 §10.7.4) ----

  @doc "The env's editor credentials (`:username`, `:password`, `:database`), creating them first if needed."
  @spec editor_ensure(String.t(), keyword) :: {:ok, keyword} | {:error, term}
  def editor_ensure(env, opts), do: backend().editor_ensure(env, opts)

  @spec editor_drop(String.t(), keyword) :: :ok | {:error, term}
  def editor_drop(env, opts), do: backend().editor_drop(env, opts)

  @doc "Forgets this node's ready mark of one env's editor objects."
  @spec editor_forget(String.t(), keyword) :: :ok
  def editor_forget(env, opts), do: backend().editor_forget(env, opts)

  @doc "`:ok` when the backend's isolation lets `sql` run for `env_id` (a parse-tree check where it has one)."
  @spec editor_check(String.t(), String.t()) :: :ok | {:error, term}
  def editor_check(sql, env_id), do: backend().editor_check(sql, env_id)

  # ---- shares (21 §9.1) ----

  @doc """
  The connection options of a share's scope (`Ket.Analytics.Scope`), its users, policies and views created first if
  needed: `%{sql, query, database}`, `sql` for a raw query over the editor's views, `query` with `database` for SQL
  Ket compiled over the tables. Fills `:database`, `:secret` and `:cluster` from the boot config.
  """
  @spec scope_ensure(Scope.t(), keyword) :: {:ok, Scope.creds()} | {:error, term}
  def scope_ensure(scope, opts \\ []), do: backend().scope_ensure(scope, scope_opts(opts))

  @doc "Forgets this node's ready mark of a scope: the server no longer knows its users."
  @spec scope_forget(Scope.t(), keyword) :: :ok
  def scope_forget(scope, opts \\ []), do: backend().scope_forget(scope, scope_opts(opts))

  @doc "Drops the objects of every scope not in `keep`; returns how many scopes went."
  @spec scope_sweep([Scope.t()], keyword) :: {:ok, non_neg_integer} | {:error, term}
  def scope_sweep(keep, opts \\ []) do
    b = backend()
    b.scope_sweep(Enum.map(keep, &Scope.hex(&1, b.scope_version())), scope_opts(opts))
  end

  defp scope_opts(opts) do
    boot = boot()

    Keyword.merge(
      [database: database(boot), secret: boot[:secret_key_base], cluster: boot[:ch_cluster]],
      opts
    )
  end

  defp boot do
    boot = Application.get_env(:ket, :boot, [])

    case override() do
      nil -> boot
      name -> Keyword.put(boot, :analytics_db, name)
    end
  end
end
