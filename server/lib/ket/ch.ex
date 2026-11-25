defmodule Ket.CH do
  @moduledoc """
  ClickHouse pools (01 §6.2): `Ket.CH.Write`, `Ket.CH.Read`, `Ket.CH.Batch` (`ch`, HTTP RowBinary) and
  `Ket.CH.Repo` (`ecto_ch`, low-volume schema-mapped reads), plus the migrator (`Ket.CH.Migrator`).

  The `ket_canon` function is server-global, so a second install (or database) on one ClickHouse server would
  overwrite it: give each its own name with `KET_CH_CANON_FN` (the migrator's `:canon_fn`, `Ket.Query.canon_fn/0`).
  """
  use Boundary, deps: [Ket.Config], exports: [Migrator, Repo]

  alias Ket.CH.Migrator

  @pools [
    {Ket.CH.Write, 4, [async_insert: 0, wait_end_of_query: 1]},
    {Ket.CH.Read, 16, [readonly: 2, max_execution_time: 30, max_memory_usage: 2_000_000_000]},
    {Ket.CH.Batch, 4, [max_execution_time: 600, max_memory_usage: 4_000_000_000]}
  ]

  @doc """
  Supervisor child specs for the pools. `opts` are plain connection options:
  `:hostname`, `:port`, `:scheme`, `:username`, `:password`, `:database`.
  """
  @spec child_specs(keyword) :: [Supervisor.child_spec()]
  def child_specs(opts) do
    pools =
      for {name, size, settings} <- @pools do
        Supervisor.child_spec(
          Ch.child_spec([name: name, pool_size: size, settings: settings] ++ opts),
          id: name
        )
      end

    pools ++ [{Ket.CH.Repo, [pool_size: 2] ++ opts}]
  end

  @doc """
  Inserts a pre-encoded RowBinary block (`rows`, in `columns` order) into `table` of the pool's database (01 §6.3).
  Options: `:conn` (default `Ket.CH.Write`), `:settings` (merged over the pool's). Never raises: a pool that is
  not running or a ClickHouse error is `{:error, reason}`.
  """
  @spec insert_rowbinary(String.t(), [String.t()], iodata(), keyword) :: :ok | {:error, term}
  def insert_rowbinary(table, columns, rows, opts \\ []) do
    sql = "INSERT INTO #{table} (#{Enum.join(columns, ", ")}) FORMAT RowBinary"
    conn = Keyword.get(opts, :conn, Ket.CH.Write)

    case Ch.query(conn, sql, rows, encode: false, settings: Keyword.get(opts, :settings, [])) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc "Connection options from a `KET_CH_URL` like `http://user:pass@host:8123/db`."
  @spec conn_opts(String.t()) :: keyword
  def conn_opts(url) do
    uri = URI.parse(url)
    [user, pass] = Enum.take(String.split(uri.userinfo || "", ":", parts: 2) ++ ["", ""], 2)
    db = String.trim_leading(uri.path || "", "/")

    [
      scheme: uri.scheme,
      hostname: uri.host,
      port: uri.port,
      username: URI.decode(user),
      password: URI.decode(pass),
      database: if(db == "", do: "default", else: db)
    ]
  end

  @doc "True when the database named in `url` has CH migrations to apply (or does not exist yet)."
  @spec pending?(String.t()) :: boolean
  def pending?(url) do
    opts = conn_opts(url)
    {:ok, conn} = Ch.start_link(Keyword.put(opts, :database, "default"))

    try do
      Migrator.pending(conn, database: opts[:database]) != []
    rescue
      _ -> true
    after
      GenServer.stop(conn)
    end
  end

  @doc """
  The CH migration versions `url`'s database lacks (`ket schema status`): all of them when the database or its
  `schema_migrations` table does not exist yet; `{:error, reason}` when unreachable.
  """
  @spec pending_versions(String.t()) :: {:ok, [pos_integer]} | {:error, term}
  def pending_versions(url) do
    with_default_conn(url, fn conn, opts ->
      try do
        Migrator.pending(conn, database: opts[:database])
      rescue
        e in Ch.Error ->
          if missing_schema?(e), do: Migrator.versions(), else: reraise(e, __STACKTRACE__)
      end
    end)
  end

  @doc "Whether `e` is UNKNOWN_TABLE (60) or UNKNOWN_DATABASE (81): a fresh install, not a connection failure."
  @spec missing_schema?(Exception.t()) :: boolean
  def missing_schema?(%Ch.Error{code: code}), do: code in [60, 81]
  def missing_schema?(_), do: false

  @doc """
  One round trip to the server of `url` (`ket doctor`): its version and clock, `%{version: "25.8…", now: DateTime}`.
  """
  @spec ping(String.t()) :: {:ok, %{version: String.t(), now: DateTime.t()}} | {:error, term}
  def ping(url) do
    with_default_conn(url, fn conn, _opts ->
      %{rows: [[version, now]]} =
        Ch.query!(conn, "SELECT version(), toUnixTimestamp64Milli(now64(3))", [], timeout: 5_000)

      %{version: version, now: DateTime.from_unix!(now, :millisecond)}
    end)
  end

  defp with_default_conn(url, fun) do
    opts = conn_opts(url)
    {:ok, conn} = Ch.start_link(Keyword.put(opts, :database, "default"))

    try do
      {:ok, fun.(conn, opts)}
    rescue
      e -> {:error, Exception.message(e)}
    catch
      :exit, reason -> {:error, {:exit, reason}}
    after
      GenServer.stop(conn)
    end
  end

  @doc """
  Runs the migrations for the database named in `url`. The database may not exist yet, so the
  migrator connects to `default`.
  """
  @spec migrate(String.t(), String.t() | nil) :: [pos_integer]
  def migrate(url, cluster, extra \\ []) do
    opts = conn_opts(url)
    {:ok, conn} = Ch.start_link(Keyword.put(opts, :database, "default"))

    try do
      Migrator.run(conn,
        database: opts[:database],
        cluster: cluster,
        dict_user: opts[:username],
        dict_password: opts[:password],
        canon_fn: extra[:canon_fn]
      )
    after
      GenServer.stop(conn)
    end
  end
end
