defmodule Ket.Analytics.DuckDB.Owner do
  @moduledoc """
  The node's one handle on the DuckDB file (11 §7.2). It opens the database (DuckDB's file lock makes a second OS
  process fail fast), holds the single writer connection and runs every write in its own process, so writes are
  serialized (DuckDB runs one writer transaction at a time anyway). Reads open their own connection on the shared
  handle (`read/3`): duckdbex runs statements on dirty schedulers, so long scans neither block the BEAM nor the
  writer.

  Every connection runs with `search_path` = the Ket schema (`KET_DUCKDB_PATH`'s database, `ket`) and UTC; the
  database refuses to install or autoload extensions, so a query never downloads code (`json`, `icu`, `parquet` are
  linked in).

  Options: `:name` (default `#{inspect(__MODULE__)}`), `:path` (required), `:database` (schema, default `ket`),
  `:memory_limit` (`"4GB"`, default half the cgroup or RAM limit), `:threads` (default schedulers online),
  `:read_only` (open the file `READ_ONLY`, e.g. a `ket migrate` source: every write fails, nothing is created),
  `:max_reads` (concurrent reads, default 4; more wait in `Ket.Analytics.DuckDB.Gate`).
  """
  use GenServer

  alias Ket.Analytics.DuckDB.{Conn, Gate}

  @doc false
  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Runs `fun.(writer_conn)` in the owner (serialized with every other write)."
  @spec write(GenServer.server(), (reference -> term), timeout) :: term
  def write(owner, fun, timeout \\ 120_000) do
    GenServer.call(owner, {:write, fun}, timeout)
  catch
    :exit, {:noproc, _} -> {:error, :analytics_not_running}
    # a timeout: the write may still finish in the owner (an insert token keeps its retry exact)
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc """
  Rebuilds the database into a fresh file and swaps it in (the physical purge, 11 §4.4): DuckDB frees a deleted
  row's blocks without zeroing them, so only a copy leaves erased values out of the file. `prepare.(conn, schema)`
  runs on the writer with the copy attached (`schema` is its Ket schema, catalog-qualified) before it is closed.
  Serialized with every write; `FORCE CHECKPOINT` first aborts open read transactions. `:ok` or `{:error, _}`.
  """
  @spec rebuild(GenServer.server(), (reference, String.t() -> term), timeout) ::
          :ok | {:error, term}
  def rebuild(owner, prepare, timeout \\ :infinity) do
    GenServer.call(owner, {:rebuild, prepare}, timeout)
  catch
    :exit, {:noproc, _} -> {:error, :analytics_not_running}
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc """
  Runs `fun.(conn)` on a fresh read connection (the caller's process) once the owner's gate has a slot;
  `{:error, _}` when not running or cancelled while waiting (`cancel/2`).
  """
  @spec read(GenServer.server(), (reference -> term)) :: term
  def read(owner, fun) do
    case handle(owner) do
      {db, schema, _path, gate} -> gated(gate, fn -> on_conn(db, schema, fun) end)
      nil -> {:error, :analytics_not_running}
    end
  end

  @doc "Cancels the read of `pid` if it is still waiting for a slot."
  @spec cancel(GenServer.server(), pid) :: :ok
  def cancel(owner, pid) do
    with {_, _, _, gate} <- handle(owner), do: Gate.cancel(gate, pid)
    :ok
  end

  defp gated(gate, fun) do
    case Gate.acquire(gate) do
      {:ok, slot} ->
        try do
          fun.()
        after
          Gate.release(gate, slot)
        end

      :cancelled ->
        {:error, :cancelled}
    end
  end

  defp on_conn(db, schema, fun) do
    {:ok, conn} = Duckdbex.connection(db)

    try do
      setup!(conn, schema)
      fun.(conn)
    after
      Duckdbex.release(conn)
    end
  end

  @doc "True when `owner` holds an open database."
  @spec running?(GenServer.server()) :: boolean
  def running?(owner), do: handle(owner) != nil

  @doc "The schema the owner's database keeps Ket's tables in."
  @spec schema(GenServer.server()) :: String.t() | nil
  def schema(owner), do: with({_, s, _, _} <- handle(owner), do: s)

  @doc "The database file of a running owner."
  @spec path(GenServer.server()) :: String.t() | nil
  def path(owner), do: with({_, _, p, _} <- handle(owner), do: p)

  defp handle(owner) do
    case GenServer.whereis(owner) do
      nil -> nil
      pid -> :persistent_term.get({__MODULE__, pid}, nil)
    end
  end

  @doc """
  Opens a database outside an owner (the boot migrator, before the owner starts). The caller releases it with
  `close/1`.
  """
  @spec open(keyword) :: {:ok, {reference, reference}} | {:error, term}
  # path is operator config (KET_DUCKDB_PATH) or a test's temp file
  # sobelow_skip ["Traversal.FileModule"]
  def open(opts) do
    path = Keyword.fetch!(opts, :path)
    if !opts[:read_only], do: File.mkdir_p!(Path.dirname(path))

    with {:ok, config} <- config(opts),
         {:ok, db} <- Duckdbex.open(path, config),
         {:ok, conn} <- Duckdbex.connection(db) do
      {:ok, {db, conn}}
    end
  end

  @doc "Releases a handle `open/1` returned."
  @spec close({reference, reference}) :: :ok
  def close({db, conn}) do
    Duckdbex.release(conn)
    Duckdbex.release(db)
  end

  @doc "Points a connection at the Ket schema, in UTC, with arrow lambdas."
  @spec setup!(reference, String.t()) :: :ok
  def setup!(conn, schema) do
    # ClickHouse-style `x -> e` lambdas (the compilers' text); DuckDB 2.0 deprecates but still parses them
    for sql <- [
          "SET search_path = '#{schema}'",
          "SET TimeZone = 'UTC'",
          "SET lambda_syntax = 'ENABLE_SINGLE_ARROW'"
        ] do
      {:ok, _} = Duckdbex.query(conn, sql)
    end

    :ok
  end

  defp config(opts) do
    {:ok, config} = Duckdbex.create_config()

    settings = [
      {"threads", opts[:threads] || System.schedulers_online()},
      {"memory_limit", opts[:memory_limit] || default_memory()},
      {"autoinstall_known_extensions", false},
      {"autoload_known_extensions", false},
      {"temp_directory", Path.join(Path.dirname(Keyword.fetch!(opts, :path)), "duckdb_tmp")},
      {"access_mode", if(opts[:read_only], do: "READ_ONLY")}
    ]

    Enum.reduce_while(settings, {:ok, config}, fn
      {_, nil}, acc ->
        {:cont, acc}

      {k, v}, acc ->
        case Duckdbex.set_config_option(config, k, v) do
          :ok -> {:cont, acc}
          {:error, e} -> {:halt, {:error, "DuckDB #{k}: #{inspect(e)}"}}
        end
    end)
  end

  # half the cgroup memory limit, or of the machine's memory (11 §5); nil leaves DuckDB's default
  # fixed kernel paths, not request input
  # sobelow_skip ["Traversal.FileModule"]
  defp default_memory do
    cgroup =
      case File.read("/sys/fs/cgroup/memory.max") do
        {:ok, text} -> parse_int(String.trim(text))
        _ -> nil
      end

    total =
      with {:ok, text} <- File.read("/proc/meminfo"),
           [_, kb] <- Regex.run(~r/MemTotal:\s+(\d+) kB/, text),
           do: String.to_integer(kb) * 1024,
           else: (_ -> nil)

    case Enum.reject([cgroup, total], &is_nil/1) do
      [] -> nil
      limits -> "#{div(Enum.min(limits), 2 * 1024 * 1024)}MB"
    end
  end

  defp parse_int(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  # ---- server ----

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    schema = Keyword.get(opts, :database, "ket")

    if Node.list() != [] and Keyword.get(opts, :single_node_check, true) do
      {:stop,
       "KET_ANALYTICS_DB=duckdb runs on one node; this node is connected to #{inspect(Node.list())}"}
    else
      case open(opts) do
        {:ok, {db, conn}} ->
          create_schema(conn, schema, opts[:read_only])
          setup!(conn, schema)
          {:ok, gate} = Gate.start_link(Keyword.get(opts, :max_reads, 4))

          :persistent_term.put(
            {__MODULE__, self()},
            {db, schema, Keyword.fetch!(opts, :path), gate}
          )

          {:ok, %{db: db, conn: conn, schema: schema, opts: opts}}

        {:error, reason} ->
          {:stop, {:duckdb_open, reason}}
      end
    end
  end

  # a READ_ONLY file cannot take the CREATE SCHEMA (a `ket migrate` source already has it)
  defp create_schema(_conn, _schema, true), do: :ok

  defp create_schema(conn, schema, _read_only) do
    {:ok, _} = Duckdbex.query(conn, "CREATE SCHEMA IF NOT EXISTS #{schema}")
    :ok
  end

  @impl true
  def handle_call({:write, fun}, _from, s) do
    reply =
      try do
        fun.(s.conn)
      rescue
        e ->
          rollback(s.conn)
          {:error, e}
      end

    {:reply, reply, s}
  end

  def handle_call({:rebuild, prepare}, _from, s) do
    path = Keyword.fetch!(s.opts, :path)
    tmp = path <> ".rebuild"

    case copy_into(s, tmp, prepare) do
      :ok -> swap(s, path, tmp)
      {:error, _} = e -> {:reply, e, s}
    end
  end

  @impl true
  def terminate(_reason, s) do
    :persistent_term.erase({__MODULE__, self()})
    Duckdbex.release(s.conn)
    Duckdbex.release(s.db)
  end

  # the temp file sits beside the database file (operator config, KET_DUCKDB_PATH), never input
  # sobelow_skip ["Traversal.FileModule"]
  defp copy_into(s, tmp, prepare) do
    Enum.each([tmp, tmp <> ".wal"], &File.rm/1)
    %{rows: [[name]]} = Conn.exec!(s.conn, "SELECT current_database()")

    # the WAL is empty before the swap: the old instance, kept alive by open reads, never writes it again
    Conn.exec!(s.conn, "FORCE CHECKPOINT")
    Conn.exec!(s.conn, "ATTACH '#{String.replace(tmp, "'", "''")}' AS ket_rebuild")

    Conn.exec!(
      s.conn,
      ~s(COPY FROM DATABASE "#{String.replace(name, ~s("), ~s(""))}" TO ket_rebuild)
    )

    prepare.(s.conn, "ket_rebuild.#{s.schema}")
    Conn.exec!(s.conn, "DETACH ket_rebuild")
    :ok
  rescue
    e ->
      rollback(s.conn)
      Duckdbex.query(s.conn, "DETACH DATABASE IF EXISTS ket_rebuild")
      Enum.each([tmp, tmp <> ".wal"], &File.rm/1)
      {:error, e}
  end

  # rename over the open file (POSIX), open the copy, publish it to readers, then let the old instance go (reads
  # still running on it finish on the old, unlinked file)
  # sobelow_skip ["Traversal.FileModule"]
  defp swap(s, path, tmp) do
    File.rename!(tmp, path)

    case open(s.opts) do
      {:ok, {db, conn}} ->
        setup!(conn, s.schema)
        {_, _, _, gate} = :persistent_term.get({__MODULE__, self()})
        :persistent_term.put({__MODULE__, self()}, {db, s.schema, path, gate})
        Duckdbex.release(s.conn)
        Duckdbex.release(s.db)
        {:reply, :ok, %{s | db: db, conn: conn}}

      {:error, reason} ->
        # the file at `path` is the complete copy: a restart opens it
        {:stop, {:duckdb_open, reason}, {:error, reason}, s}
    end
  end

  defp rollback(conn) do
    case Duckdbex.has_active_transaction(conn) do
      {:ok, true} -> Duckdbex.query(conn, "ROLLBACK")
      _ -> :ok
    end
  end
end
