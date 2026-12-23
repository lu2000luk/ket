defmodule Ket.Analytics.Migrate do
  @moduledoc """
  The analytics half of `ket migrate <from> <to>` (11 §10.4): copies every Ket table from one analytics database to
  another (`clickhouse`, `duckdb`, `doris`, same kind allowed), resumable and verified, never writing the source.
  `Ket.Migrate.Analytics` is the command around it (prompts, plan screen, progress); this module only moves data.

  A side is a boot keyword list like `config :ket, :boot` (`analytics_db` plus that backend's `ch_*`, `duckdb_*` or
  `doris_*` keys). `connect/2` opens it with its own connections, never the node's pools: a ClickHouse source runs
  with `readonly = 2` and a DuckDB source is opened `READ_ONLY`, so the source cannot be written even by mistake.

    * **Tables.** Base tables (every `Ket.Analytics.Schema` table except the rollup targets of
      `Ket.Analytics.Rollups`, `Distributed` and cluster-only ones) are copied in keyset batches over the bare
      columns of their ClickHouse `ORDER BY` (`WHERE key > last ORDER BY key LIMIT n`; rows that tie with the last
      key of a full batch join that batch, so no row is skipped or doubled). ClickHouse sources are read `FINAL`,
      tombstones (`is_deleted = 1`) are not copied. Values pass through the logical types of the schema.
    * **Writes** go through the target backend's bulk path (`insert/3`) with the token
      `migrate:<run>:<table>:<batch>`, so a batch replayed after an interruption is a no-op on every backend; the
      target's write path also rebuilds the rollups (ClickHouse MVs, the DuckDB and Doris writers).
    * **Rollups.** Rebuilt from the copied base rows, then (`exact_rollups?/2` pairs) completed from the source,
      since rollups keep history the base tables' TTL already dropped. ClickHouse to ClickHouse: each rollup is
      emptied and its merged states (`FINAL`) are copied as RowBinary, so the target holds the source's states.
      ClickHouse or DuckDB to DuckDB: per key the source's finalized values (`-Merge` / `arg_max(c, c__k)` per
      column; a `uniq` becomes the `<col>__seed` count, exact per bucket) are compared with the rebuilt ones and the
      difference is merged in (a missing key whole; sums and uniq counts by the part the rebuild lacks; min, max
      and arg_* by the source value). Other pairs (a Doris target, DuckDB or Doris to ClickHouse, Doris to DuckDB)
      carry only the rebuilt keys: the command asks for `--accept-rollup-loss`.
    * **Checkpoint.** Table `ket_migrate_runs (run_id, table_name, last_key, rows_done, batches, done, ...)` in the
      target, written after each batch (the batch token makes a repeat harmless). A run that exists is resumed from
      `last_key`; `restart/2` empties the target's Ket tables.
    * **Verify.** Per base table the row counts and a checksum over up to 1 000 keys sampled evenly over the key
      range (sha256 of each row's normalized logical values); per rollup the number of finalized keys (`ok` when
      equal).

  Options of `copy/4`: `:tables` (names to limit to), `:batch_rows` (default 50 000), `:progress` (`fun.(event)`),
  `:stop_after` (stop after that many batches: tests simulate an interruption).
  """

  alias Ket.Analytics.{CH, Doris, DuckDB, Result, Rollups, Schema}
  alias Ket.Analytics.DuckDB.{Layout, Owner}
  alias Ket.Analytics.Schema.Parser

  @backends %{clickhouse: CH, duckdb: DuckDB, doris: Doris}
  @runs "ket_migrate_runs"
  @batch_rows 50_000
  @samples 1_000
  @timeout 600_000
  @key_type "DateTime64(3, 'UTC')"
  @finch Ket.Analytics.Migrate.Finch
  @doris_session "SET time_zone = '+00:00', query_timeout = 3600, insert_timeout = 3600"

  defstruct [:kind, :backend, :boot, :conn, :stop, :role]

  @type side :: %__MODULE__{
          kind: :clickhouse | :duckdb | :doris,
          backend: module,
          boot: keyword,
          conn: term,
          stop: (-> term),
          role: :source | :target
        }

  # ---- sides ------------------------------------------------------------------------------------------------------

  @doc "The kinds `ket migrate` moves between."
  @spec kinds() :: [atom]
  def kinds, do: Map.keys(@backends)

  @doc "`%{version, now}` of a side's server, without opening the side (the CLI's connection test)."
  @spec ping(keyword) :: {:ok, map} | {:error, term}
  def ping(boot) do
    if boot[:analytics_db] == :duckdb, do: duck_ping(boot), else: backend(boot).server_info(boot)
  end

  # an existing file is opened read-only (a source is never written); a missing one is a new target
  # sobelow_skip ["Traversal.FileModule"]
  defp duck_ping(boot) do
    if File.exists?(boot[:duckdb_path] || "") do
      with {:ok, side} <- connect(boot, :source) do
        try do
          %Result{rows: [[v]]} = query!(side, "SELECT version()", %{})
          {:ok, %{version: v, now: DateTime.utc_now()}}
        after
          close(side)
        end
      end
    else
      {:ok, %{version: "new file", now: DateTime.utc_now()}}
    end
  end

  @doc "The capabilities of a side's backend."
  @spec capabilities(keyword) :: Ket.Analytics.Capabilities.t()
  def capabilities(boot), do: backend(boot).capabilities()

  @doc """
  Applies the target's migrations (the command migrates the target itself, 11 §10.3); returns the applied versions.
  Run before `connect/2` of the target: its database may not exist yet.
  """
  @spec migrate_target(keyword) :: {:ok, [pos_integer]} | {:error, String.t()}
  def migrate_target(boot) do
    {:ok, backend(boot).migrate(boot)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "Opens one side (`:source` read-only). Close it with `close/1`."
  @spec connect(keyword, :source | :target) :: {:ok, side} | {:error, String.t()}
  def connect(boot, role) when role in [:source, :target] do
    kind = boot[:analytics_db]

    case open(kind, boot, role) do
      {:ok, conn, stop} ->
        {:ok,
         %__MODULE__{
           kind: kind,
           backend: Map.fetch!(@backends, kind),
           boot: boot,
           conn: conn,
           stop: stop,
           role: role
         }}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "Closes a side."
  @spec close(side) :: :ok
  def close(%__MODULE__{stop: stop}) do
    stop.()
    :ok
  catch
    :exit, _ -> :ok
  end

  defp backend(boot), do: Map.fetch!(@backends, boot[:analytics_db] || :clickhouse)

  @doc """
  What names a side's database, for the same-database check: `{kind, host, port, database}` (host lower-cased,
  loopback names as `127.0.0.1`, the scheme's port when the URL has none), `{:duckdb, absolute path}`.
  """
  @spec identity(keyword) :: tuple
  def identity(boot) do
    case boot[:analytics_db] || :clickhouse do
      :duckdb ->
        {:duckdb, Path.expand(boot[:duckdb_path] || "")}

      kind ->
        uri = URI.parse(if(kind == :doris, do: boot[:doris_url], else: boot[:ch_url]) || "")
        db = backend(boot).database(boot)
        {kind, host_id(uri.host), uri.port || 9030, String.trim_trailing(db, "/")}
    end
  end

  defp host_id(host) do
    h = (host || "") |> String.downcase() |> String.trim_leading("[") |> String.trim_trailing("]")
    if h in ["localhost", "::1", "0.0.0.0"], do: "127.0.0.1", else: h
  end

  defp open(:clickhouse, boot, role) do
    settings = if role == :source, do: [readonly: 2], else: []
    opts = Ket.CH.conn_opts(boot[:ch_url])

    {:ok, pid} =
      Ch.start_link(opts ++ [pool_size: 2, settings: settings, timeout: @timeout])

    {:ok, pid, fn -> GenServer.stop(pid) end}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp open(:duckdb, boot, role) do
    path = boot[:duckdb_path]

    if role == :source and not File.exists?(path || ""),
      do: {:error, "#{path} does not exist"},
      else: start_owner(path, boot, role)
  end

  defp open(:doris, boot, _role) do
    opts = Doris.conn_opts(boot, boot[:doris_url])

    {:ok, sql} =
      MyXQL.start_link([pool_size: 2, after_connect: {Doris, :session, [@doris_session]}] ++ opts)

    {:ok, %{sql: sql, http: %{Doris.http(boot) | finch: finch()}}, fn -> GenServer.stop(sql) end}
  end

  defp open(kind, _boot, _role), do: {:error, "unknown analytics kind #{inspect(kind)}"}

  # not linked: a file another process holds fails the open, which is an answer, not a crash
  defp start_owner(path, boot, role) do
    opts = [
      path: path,
      database: "ket",
      threads: boot[:duckdb_threads],
      memory_limit: boot[:duckdb_memory_limit],
      single_node_check: false,
      read_only: role == :source
    ]

    case GenServer.start(Owner, opts) do
      {:ok, pid} -> {:ok, pid, fn -> GenServer.stop(pid) end}
      {:error, reason} -> {:error, "cannot open #{path}: #{inspect(reason)}"}
    end
  end

  defp finch do
    case Finch.start_link(name: @finch) do
      {:ok, pid} -> Process.unlink(pid)
      {:error, {:already_started, _}} -> :ok
    end

    @finch
  end

  @doc "The migration versions a side's database lacks (`[]` when its schema is current)."
  @spec pending(side) :: {:ok, [pos_integer]} | {:error, String.t()}
  def pending(%__MODULE__{kind: :clickhouse, conn: c} = s),
    do: safely(fn -> CH.Migrator.pending(c, database: database(s)) end)

  def pending(%__MODULE__{kind: :duckdb, conn: owner}),
    do: safely(fn -> Owner.read(owner, &DuckDB.Migrator.pending(&1, database: "ket")) end)

  def pending(%__MODULE__{kind: :doris, conn: c} = s),
    do: safely(fn -> Doris.Migrator.pending(c.sql, database: database(s)) end)

  defp safely(fun) do
    case fun.() do
      {:error, reason} -> {:error, inspect(reason)}
      versions -> {:ok, versions}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp database(%__MODULE__{backend: b, boot: boot}), do: b.database(boot)

  @doc "The on-disk size of a side's Ket data in bytes, when the backend can tell (the DuckDB disk check)."
  @spec size_bytes(side) :: non_neg_integer | nil
  def size_bytes(%__MODULE__{kind: :clickhouse} = s) do
    sql = "SELECT sum(bytes_on_disk) FROM system.parts WHERE active AND database = {db:String}"

    case query(s, sql, %{"db" => database(s)}) do
      {:ok, %Result{rows: [[n]]}} when is_integer(n) -> n
      _ -> nil
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  def size_bytes(%__MODULE__{kind: :duckdb, boot: boot}) do
    case File.stat(boot[:duckdb_path] || "") do
      {:ok, %{size: n}} -> n
      _ -> nil
    end
  end

  def size_bytes(_side), do: nil

  # ---- tables -----------------------------------------------------------------------------------------------------

  @doc "The base tables `ket migrate` copies, in creation order (`only`: limit to these names)."
  @spec base_tables([String.t()] | nil) :: [String.t()]
  def base_tables(only \\ nil) do
    rollups = rollup_tables()

    for t <- Schema.tables(),
        spec = Schema.table(t),
        spec.engine != "Distributed",
        not spec.cluster_only,
        t not in rollups,
        only == nil or t in only,
        do: t
  end

  @doc "The rollup tables (rebuilt from the base tables, reseeded on a DuckDB target)."
  @spec rollup_tables([String.t()] | nil) :: [String.t()]
  def rollup_tables(only \\ nil),
    do: for(s <- Rollups.specs(), only == nil or s.target in only, uniq: true, do: s.target)

  @doc "The keyset columns of a base table: the bare columns of its `ORDER BY`, in order."
  @spec key_columns(String.t()) :: [String.t()]
  def key_columns(table) do
    spec = Schema.table(table)
    names = MapSet.new(Schema.columns(table))

    (spec.order_by || "")
    |> String.trim()
    |> String.trim_leading("(")
    |> String.trim_trailing(")")
    |> Parser.split_top(?,)
    |> Enum.flat_map(fn part ->
      # an expression keys on the columns inside it (`toDate(ts)` -> ts); words before `(` are functions
      ~r/\b([a-z_][a-z0-9_]*)\b(?!\s*\()/
      |> Regex.scan(part, capture: :all_but_first)
      |> List.flatten()
      |> Enum.filter(&MapSet.member?(names, &1))
    end)
    |> Enum.uniq()
  end

  @doc "Rows of a table on a side (base tables: `FINAL` where the engine merges, without tombstones)."
  @spec count(side, String.t()) :: {:ok, non_neg_integer} | {:error, term}
  def count(side, table) do
    case query(side, "SELECT count(*) FROM #{from(side, table)}#{live(table, " WHERE ")}", %{}) do
      {:ok, %Result{rows: [[n]]}} -> {:ok, to_int(n)}
      {:ok, other} -> {:error, {:unexpected, other.rows}}
      error -> error
    end
  end

  defp from(%__MODULE__{} = s, table) do
    t = quote_ident(s, table)

    if Schema.table(table).engine == "MergeTree" or s.kind == :doris,
      do: t,
      else: s.backend.dialect().final(t)
  end

  defp live(table, prefix) do
    if "is_deleted" in Schema.columns(table), do: prefix <> "is_deleted = 0", else: ""
  end

  defp quote_ident(s, name), do: s.backend.dialect().quote_ident(name)

  defp query(%__MODULE__{} = s, sql, params) do
    # the target's statements write (checkpoints, truncates); a DuckDB owner reads only without `write: true`
    s.backend.query({sql, params}, conn: s.conn, timeout: @timeout, write: s.role == :target)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp query!(s, sql, params) do
    case query(s, sql, params) do
      {:ok, r} -> r
      {:error, e} when is_exception(e) -> raise e
      {:error, e} -> raise RuntimeError, "analytics statement failed: #{inspect(e)}"
    end
  end

  @doc "Tables of `tables` with rows on the side (the target must have none, unless it holds a run)."
  @spec non_empty(side, [String.t()]) :: [{String.t(), non_neg_integer}]
  def non_empty(side, tables) do
    for t <- tables, {:ok, n} <- [count(side, t)], n > 0, do: {t, n}
  end

  # ---- checkpoint -------------------------------------------------------------------------------------------------

  @doc "Creates the checkpoint table on the target (idempotent)."
  @spec ensure_runs(side) :: :ok
  def ensure_runs(%__MODULE__{role: :target} = s) do
    query!(s, runs_ddl(s), %{})
    :ok
  end

  defp runs_ddl(%{kind: :clickhouse}),
    do: """
    CREATE TABLE IF NOT EXISTS #{@runs} (run_id String, table_name String, last_key String, rows_done UInt64,
      batches UInt64, done UInt8, started_at DateTime64(3, 'UTC'), updated_at DateTime64(3, 'UTC'))
    ENGINE = ReplacingMergeTree(updated_at) ORDER BY (run_id, table_name)
    """

  defp runs_ddl(%{kind: :duckdb}),
    do: """
    CREATE TABLE IF NOT EXISTS #{@runs} (run_id VARCHAR, table_name VARCHAR, last_key VARCHAR, rows_done UBIGINT,
      batches UBIGINT, done UTINYINT, started_at TIMESTAMP, updated_at TIMESTAMP, PRIMARY KEY (run_id, table_name))
    """

  defp runs_ddl(%{kind: :doris, boot: boot}),
    do: """
    CREATE TABLE IF NOT EXISTS #{@runs} (run_id VARCHAR(64), table_name VARCHAR(128), last_key STRING,
      rows_done BIGINT, batches BIGINT, done TINYINT, started_at DATETIME(3), updated_at DATETIME(3))
    UNIQUE KEY(run_id, table_name) DISTRIBUTED BY HASH(run_id) BUCKETS 1
    PROPERTIES ("replication_num" = "#{boot[:doris_replication] || 1}")
    """

  @doc "The checkpoints on the target: `%{run_id => %{table => checkpoint}}`."
  @spec runs(side) :: %{String.t() => %{String.t() => map}}
  def runs(%__MODULE__{} = s) do
    from = if s.kind == :clickhouse, do: "#{@runs} FINAL", else: @runs

    sql =
      "SELECT run_id, table_name, last_key, rows_done, batches, done, started_at FROM #{from} ORDER BY started_at, run_id"

    case query(s, sql, %{}) do
      {:ok, %Result{rows: rows}} ->
        rows
        |> Enum.group_by(&hd/1, fn [_, t, k, n, b, d, at] ->
          {t,
           %{
             last_key: if(k in [nil, ""], do: nil, else: k),
             rows_done: to_int(n),
             batches: to_int(b),
             done: to_int(d) == 1,
             started_at: at
           }}
        end)
        |> Map.new(fn {run, list} -> {run, Map.new(list)} end)

      {:error, _} ->
        %{}
    end
  end

  @doc "The run to resume on the target: its id and checkpoints, or nil."
  @spec last_run(side) :: {String.t(), map} | nil
  def last_run(side) do
    side
    |> runs()
    |> Enum.max_by(
      fn {_, tables} ->
        tables |> Map.values() |> Enum.map(&inspect(&1.started_at)) |> Enum.max()
      end,
      &>=/2,
      fn -> nil end
    )
  end

  defp save(s, run, table, ckpt) do
    verb = if s.kind == :duckdb, do: "INSERT OR REPLACE INTO", else: "INSERT INTO"

    sql =
      "#{verb} #{@runs} (run_id, table_name, last_key, rows_done, batches, done, started_at, updated_at) " <>
        "VALUES ({r:String}, {t:String}, {k:String}, {n:UInt64}, {b:UInt64}, {d:UInt8}, " <>
        "{s:DateTime64(3, 'UTC')}, {u:DateTime64(3, 'UTC')})"

    query!(s, sql, %{
      "r" => run,
      "t" => table,
      "k" => ckpt.last_key || "",
      "n" => ckpt.rows_done,
      "b" => ckpt.batches,
      "d" => if(ckpt.done, do: 1, else: 0),
      "s" => ckpt.started_at,
      "u" => now()
    })

    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond)

  @doc "Empties every Ket table and the checkpoints on the target (`--restart`)."
  @spec restart(side, [String.t()]) :: :ok
  def restart(%__MODULE__{role: :target} = s, tables) do
    for t <- tables ++ [@runs] do
      sql =
        if s.kind == :duckdb,
          do: "DELETE FROM #{quote_ident(s, t)}",
          else: "TRUNCATE TABLE #{quote_ident(s, t)}"

      query!(s, sql, %{})
    end

    :ok
  end

  @doc "A new run id."
  @spec new_run() :: String.t()
  def new_run, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  # ---- copy -------------------------------------------------------------------------------------------------------

  @doc """
  Copies the base tables of `opts[:tables]` (all by default) from `from` to `to` under run `run`, resuming each from
  its checkpoint in `ckpts` (`last_run/1`), then reseeds the rollups. Returns `{:ok, summary}` or
  `{:error, :interrupted | reason, summary}`.
  """
  @spec copy(side, side, String.t(), map, keyword) :: {:ok, map} | {:error, term, map}
  def copy(
        %__MODULE__{role: :source} = from,
        %__MODULE__{role: :target} = to,
        run,
        ckpts,
        opts \\ []
      ) do
    ensure_runs(to)
    budget = Keyword.get(opts, :stop_after, :infinity)

    result =
      Enum.reduce_while(base_tables(opts[:tables]), {:ok, %{tables: %{}, budget: budget}}, fn t,
                                                                                              {:ok,
                                                                                               acc} ->
        ckpt = Map.get(ckpts, t) || fresh()

        case copy_table(from, to, run, t, ckpt, acc.budget, opts) do
          {:ok, ckpt, budget} ->
            {:cont,
             {:ok, %{acc | tables: Map.put(acc.tables, t, ckpt.rows_done), budget: budget}}}

          {:interrupted, ckpt} ->
            {:halt, {:interrupted, %{acc | tables: Map.put(acc.tables, t, ckpt.rows_done)}}}
        end
      end)

    case result do
      {:ok, acc} ->
        reseeded = reseed(from, to, run, opts)
        {:ok, %{tables: acc.tables, reseeded: reseeded}}

      {:interrupted, acc} ->
        {:error, :interrupted, %{tables: acc.tables, reseeded: %{}}}
    end
  rescue
    e -> {:error, Exception.message(e), %{tables: %{}, reseeded: %{}}}
  end

  defp fresh, do: %{last_key: nil, rows_done: 0, batches: 0, done: false, started_at: now()}

  defp copy_table(_from, _to, _run, _table, %{done: true} = ckpt, budget, _opts),
    do: {:ok, ckpt, budget}

  defp copy_table(from, to, run, table, ckpt, budget, opts) do
    cols = Schema.columns(table)
    types = Schema.types(table)
    key = key_columns(table)
    n = Keyword.get(opts, :batch_rows, @batch_rows)
    progress = Keyword.get(opts, :progress, fn _ -> :ok end)
    plan = %{table: table, cols: cols, types: types, key: key, key_idx: key_idx(cols, key)}
    progress.(%{phase: :copy, table: table, rows_done: ckpt.rows_done})
    copy_batches(from, to, run, plan, ckpt, budget, n, progress)
  end

  defp key_idx(cols, key), do: Enum.map(key, fn k -> Enum.find_index(cols, &(&1 == k)) end)

  defp copy_batches(_from, _to, _run, _plan, ckpt, 0, _n, _progress), do: {:interrupted, ckpt}

  defp copy_batches(from, to, run, plan, ckpt, budget, n, progress) do
    last = ckpt.last_key && decode_key(ckpt.last_key, key_types(plan))

    case next_batch(from, plan, last, n) do
      {[], _} ->
        ckpt = %{ckpt | done: true}
        save(to, run, plan.table, ckpt)
        progress.(%{phase: :copy, table: plan.table, rows_done: ckpt.rows_done, done: true})
        {:ok, ckpt, budget}

      {rows, last_key} ->
        token = "migrate:#{run}:#{plan.table}:#{ckpt.batches}"
        :ok = write(to, plan, rows, token)

        ckpt = %{
          ckpt
          | last_key: encode_key(last_key, key_types(plan)),
            rows_done: ckpt.rows_done + length(rows),
            batches: ckpt.batches + 1
        }

        save(to, run, plan.table, ckpt)
        progress.(%{phase: :copy, table: plan.table, rows_done: ckpt.rows_done})
        budget = if budget == :infinity, do: :infinity, else: budget - 1
        copy_batches(from, to, run, plan, ckpt, budget, n, progress)
    end
  end

  defp key_types(plan), do: Enum.map(plan.key_idx, &Enum.at(plan.types, &1))

  # a full batch ends inside a key: the rows that tie with its last key are read whole and join it
  defp next_batch(from, plan, last, n) do
    rows = select(from, plan, after_pred(from, plan, last), "LIMIT #{n}")

    cond do
      rows == [] ->
        {[], nil}

      length(rows) < n ->
        {rows, row_key(plan, List.last(rows))}

      true ->
        k = row_key(plan, List.last(rows))
        head = Enum.reject(rows, &(row_key(plan, &1) == k))
        {head ++ select(from, plan, eq_pred(from, plan, k), ""), k}
    end
  end

  defp row_key(plan, row), do: Enum.map(plan.key_idx, &Enum.at(row, &1))

  # rows in the logical (insert) form, ordered by the key
  defp select(s, plan, {pred, params}, tail) do
    exprs = Enum.zip_with(plan.cols, plan.types, &select_expr(s, &1, &2))
    # a backup's environment filter (`pages/3`)
    {fpred, fparams} = Map.get(plan, :filter, {"", %{}})
    params = Map.merge(params, fparams)
    where = Enum.reject([pred, fpred, live_pred(plan.table)], &(&1 == ""))
    where = if where == [], do: "", else: " WHERE " <> Enum.join(where, " AND ")
    order = Enum.map_join(plan.key, ", ", &quote_ident(s, &1))

    sql =
      "SELECT #{Enum.join(exprs, ", ")} FROM #{from(s, plan.table)}#{where} ORDER BY #{order} #{tail}"

    %Result{rows: rows} = query!(s, sql, params)
    Enum.map(rows, &Enum.zip_with(&1, plan.types, fn v, t -> to_insert(v, t) end))
  end

  defp live_pred(table), do: live(table, "")

  # JSON columns come back as their text on every backend
  defp select_expr(s, col, type) do
    q = quote_ident(s, col)

    if json?(type) do
      case s.kind do
        :clickhouse -> "toJSONString(#{q})"
        :duckdb -> "CAST(#{q} AS VARCHAR)"
        :doris -> "CAST(#{q} AS STRING)"
      end
    else
      q
    end
  end

  defp after_pred(_s, _plan, nil), do: {"", %{}}

  defp after_pred(s, plan, last) do
    {terms, params} = key_terms(s, plan, last)
    {lexicographic(terms), params}
  end

  defp eq_pred(s, plan, k) do
    {terms, params} = key_terms(s, plan, k)
    {Enum.map_join(terms, " AND ", fn {c, p} -> "#{c} = #{p}" end), params}
  end

  defp key_terms(s, plan, values) do
    plan.key
    |> Enum.zip(Enum.zip(key_types(plan), values))
    |> Enum.with_index()
    |> Enum.map_reduce(%{}, fn {{col, {type, v}}, i}, acc ->
      name = "k#{i}"
      {{quote_ident(s, col), "{#{name}:#{param_type(type)}}"}, Map.put(acc, name, param(v, type))}
    end)
  end

  # (a, b, c) > (x, y, z) spelled out, so every backend reads it the same way
  defp lexicographic([{c, p}]), do: "#{c} > #{p}"

  defp lexicographic([{c, p} | rest]),
    do: "(#{c} > #{p} OR (#{c} = #{p} AND #{lexicographic(rest)}))"

  defp write(to, plan, rows, token) do
    case to.backend.insert(plan.table, rows,
           conn: to.conn,
           columns: plan.cols,
           types: Enum.map(plan.types, &insert_type/1),
           token: token,
           settings: insert_settings(to, plan.table),
           timeout: @timeout
         ) do
      :ok -> :ok
      {:error, e} when is_exception(e) -> raise e
      {:error, e} -> raise RuntimeError, "insert into #{plan.table} failed: #{inspect(e)}"
    end
  end

  defp insert_settings(%{kind: :clickhouse}, table) do
    if Enum.any?(Schema.types(table), &json?/1),
      do: [
        input_format_binary_read_json_as_string: 1,
        json_type_escape_dots_in_keys: 1,
        type_json_skip_duplicated_paths: 1
      ],
      else: []
  end

  defp insert_settings(_to, _table), do: []

  # ---- backup reads (13 §3.2, #251) -------------------------------------------------------------------------------

  @doc """
  A source side over connections that are already open, nothing started or stopped: `conn: :read` reads through
  the node's own pools (a live backup), a fixture's connection in tests.
  """
  @spec side(atom, term, keyword) :: side
  def side(kind, conn, boot \\ []),
    do: %__MODULE__{
      kind: kind,
      backend: Map.fetch!(@backends, kind),
      boot: boot,
      conn: conn,
      stop: fn -> :ok end,
      role: :source
    }

  @doc """
  The rows of a base table in key order, as a lazy stream of pages (lists of rows in the logical insert form of
  `Schema.columns/1`), without tombstones; `:env_ids` (raw 16-byte ids) limits it to those environments' rows,
  `:batch_rows` sets the page size.
  """
  @spec pages(side, String.t(), keyword) :: Enumerable.t()
  def pages(%__MODULE__{} = s, table, opts \\ []) do
    cols = Schema.columns(table)
    key = key_columns(table)
    n = Keyword.get(opts, :batch_rows, @batch_rows)

    plan = %{
      table: table,
      cols: cols,
      types: Schema.types(table),
      key: key,
      key_idx: key_idx(cols, key),
      filter: env_filter(s, opts[:env_ids])
    }

    Stream.unfold({:next, nil}, fn
      :done ->
        nil

      {:next, last} ->
        case next_batch(s, plan, last, n) do
          {[], _} -> nil
          {rows, k} -> {rows, if(length(rows) < n, do: :done, else: {:next, k})}
        end
    end)
  end

  @doc """
  A checksum of every row of a base table that does not depend on their order and is equal on every backend holding
  the same rows (hex; the sum of the rows' SHA-256 in the comparison form of `verify/3`).
  """
  @spec table_digest(side, String.t()) :: String.t()
  def table_digest(%__MODULE__{} = s, table) do
    types = Schema.types(table)

    s
    |> pages(table)
    |> Stream.concat()
    |> Enum.reduce(0, fn row, sum ->
      check = Enum.zip_with(row, types, &to_check/2)
      <<n::256>> = :crypto.hash(:sha256, :erlang.term_to_binary(check, [:deterministic]))
      sum + n
    end)
    |> rem(2 ** 256)
    |> Integer.to_string(16)
    |> String.downcase()
  end

  @doc "Rows `pages/3` yields for the same `env_ids`."
  @spec rows(side, String.t(), [binary] | nil) :: non_neg_integer
  def rows(%__MODULE__{} = s, table, env_ids) do
    {pred, params} = env_filter(s, env_ids)
    where = Enum.reject([pred, live_pred(table)], &(&1 == ""))
    where = if where == [], do: "", else: " WHERE " <> Enum.join(where, " AND ")
    %Result{rows: [[n]]} = query!(s, "SELECT count(*) FROM #{from(s, table)}#{where}", params)
    to_int(n)
  end

  @doc """
  The finalized rows of a rollup (one per logical key: the keys, then per aggregate its value, and its key for
  `arg_*`, uniq as counts; the 11 §10.4 reseed form), in key order, as a lazy stream of pages; `:env_ids` as
  `pages/3`. `final_columns/1` names the columns.
  """
  @spec final_pages(side, String.t(), keyword) :: Enumerable.t()
  def final_pages(%__MODULE__{} = s, target, opts \\ []) do
    plan = rollup_plan(Enum.find(Rollups.specs(), &(&1.target == target)))
    n = Keyword.get(opts, :batch_rows, @batch_rows)
    {fpred, fparams} = env_filter(s, opts[:env_ids])
    nk = length(plan.keys)

    Stream.unfold({:next, nil}, fn
      :done ->
        nil

      {:next, last} ->
        {pred, params} = if last, do: after_keys(s, plan, last), else: {"", %{}}
        pred = [fpred, pred] |> Enum.reject(&(&1 == "")) |> Enum.join(" AND ")

        case finals(s, plan, {pred, Map.merge(fparams, params)}, "LIMIT #{n}") do
          [] ->
            nil

          rows ->
            {rows, if(length(rows) < n, do: :done, else: {:next, Enum.take(List.last(rows), nk)})}
        end
    end)
  end

  @doc "Finalized keys `final_pages/3` yields for the same `env_ids`."
  @spec final_rows(side, String.t(), [binary] | nil) :: non_neg_integer
  def final_rows(%__MODULE__{} = s, target, env_ids) do
    plan = rollup_plan(Enum.find(Rollups.specs(), &(&1.target == target)))
    {pred, params} = env_filter(s, env_ids)
    where = if pred == "", do: "", else: " WHERE " <> pred
    keys = Enum.map_join(plan.keys, ", ", &quote_ident(s, &1))

    sql =
      "SELECT count(*) FROM (SELECT #{keys} FROM #{quote_ident(s, target)}#{where} GROUP BY #{keys}) AS k"

    %Result{rows: [[n]]} = query!(s, sql, params)
    to_int(n)
  end

  @doc "The column names of `final_pages/3` rows: keys, then per aggregate its value (and `<c>__k` for `arg_*`)."
  @spec final_columns(String.t()) :: [String.t()]
  def final_columns(target) do
    plan = rollup_plan(Enum.find(Rollups.specs(), &(&1.target == target)))

    plan.keys ++
      Enum.flat_map(plan.spec.aggs, fn {c, agg} ->
        if elem(agg, 0) in [:arg_max, :arg_min, :arg_max_if, :arg_min_if],
          do: [to_string(c), "#{c}__k"],
          else: [to_string(c)]
      end)
  end

  defp env_filter(_s, nil), do: {"", %{}}
  defp env_filter(_s, []), do: {"1 = 0", %{}}

  defp env_filter(s, env_ids) do
    {terms, params} =
      env_ids
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {id, i}, acc ->
        {"{e#{i}:UUID}", Map.put(acc, "e#{i}", param(id, "UUID"))}
      end)

    {"#{quote_ident(s, "env_id")} IN (#{Enum.join(terms, ", ")})", params}
  end

  # ---- restore writes (13 §8.3, §8.5, #253) ------------------------------------------------------------------------

  @doc """
  A target side over connections that are already open (a restore into the node's own pools, `conn: :write`, or a
  fixture's connection in tests); nothing started or stopped.
  """
  @spec target(atom, term, keyword) :: side
  def target(kind, conn, boot \\ []), do: %{side(kind, conn, boot) | role: :target}

  @doc """
  Writes `rows` of base table `table` (logical insert form, `columns` a subset of `Schema.columns/1` in row order)
  through the target backend's bulk path with `token`, so a batch written again after an interruption is a no-op.
  The target's write path rebuilds the rollups.
  """
  @spec write_rows(side, String.t(), [String.t()], [list], String.t()) :: :ok
  def write_rows(%__MODULE__{} = to, table, columns, rows, token) do
    types = Map.new(Enum.zip(Schema.columns(table), Schema.types(table)))
    plan = %{table: table, cols: columns, types: Enum.map(columns, &types[&1])}
    write(to, plan, rows, token)
  end

  @doc """
  Merges finalized rollup rows (the `final_pages/3` form a backup holds) into a DuckDB target, as `reseed/4` does
  from a live source: per key, what the rebuilt rollup lacks. Returns the keys merged; other targets keep the
  rollups rebuilt from the restored base rows (0).
  """
  @spec merge_finals(side, String.t(), [list], String.t()) :: non_neg_integer
  def merge_finals(%__MODULE__{kind: :duckdb} = to, target, [_ | _] = finals, token) do
    plan = rollup_plan(Enum.find(Rollups.specs(), &(&1.target == target)))
    nk = length(plan.keys)
    first = Enum.take(hd(finals), nk)
    last = Enum.take(List.last(finals), nk)

    have =
      Map.new(finals(to, plan, between_keys(to, plan, first, last), ""), fn row ->
        {key_norm(Enum.take(row, nk)), row}
      end)

    seeds =
      finals
      |> Enum.map(&delta(plan, &1, Map.get(have, key_norm(Enum.take(&1, nk)))))
      |> Enum.reject(&is_nil/1)

    if seeds != [], do: write_seeds(to, plan, seeds, token)
    length(seeds)
  end

  def merge_finals(_to, _target, _finals, _token), do: 0

  @doc """
  Deletes the rows of `env_ids` (raw 16-byte ids) from every table of `tables` that has `env_id`, waited for (the
  scoped delete of a `replace` restore, 13 §8.3).
  """
  @spec delete_envs(side, [String.t()], [binary]) :: :ok
  def delete_envs(%__MODULE__{} = s, tables, env_ids) do
    {pred, params} = env_filter(s, env_ids)

    for t <- tables, "env_id" in Schema.columns(t) do
      case s.backend.delete(t, {pred, params}, conn: s.conn, timeout: @timeout) do
        :ok -> :ok
        {:error, e} when is_exception(e) -> raise e
        {:error, e} -> raise RuntimeError, "delete from #{t} failed: #{inspect(e)}"
      end
    end

    :ok
  end

  # ---- rollup reseed (DuckDB targets) -----------------------------------------------------------------------------

  @doc "True when `ket migrate` carries the rollups' full history between these kinds (`reseed/4`)."
  @spec exact_rollups?(atom, atom) :: boolean
  def exact_rollups?(from, to),
    do: {from, to} in [clickhouse: :clickhouse, clickhouse: :duckdb, duckdb: :duckdb]

  @doc """
  Completes the rebuilt rollups from the source (`exact_rollups?/2` pairs): ClickHouse to ClickHouse copies the
  states, a DuckDB target merges in what the rebuild lacks. Returns `%{table => keys copied or merged}` (empty
  for other pairs).
  """
  @spec reseed(side, side, String.t(), keyword) :: %{String.t() => non_neg_integer}
  def reseed(
        %__MODULE__{kind: :clickhouse} = from,
        %__MODULE__{kind: :clickhouse} = to,
        _run,
        opts
      ) do
    n = Keyword.get(opts, :batch_rows, @batch_rows)
    progress = Keyword.get(opts, :progress, fn _ -> :ok end)

    for spec <- Rollups.specs(),
        opts[:tables] == nil or spec.target in opts[:tables],
        into: %{} do
      progress.(%{phase: :reseed, table: spec.target})
      # the MVs rebuilt part of it from the copied rows: the source's states replace that
      query!(to, "TRUNCATE TABLE #{quote_ident(to, spec.target)}", %{})
      {spec.target, copy_states(from, to, rollup_plan(spec), nil, 0, n)}
    end
  end

  def reseed(%__MODULE__{kind: fk} = from, %__MODULE__{kind: :duckdb} = to, run, opts)
      when fk in [:clickhouse, :duckdb] do
    n = Keyword.get(opts, :batch_rows, @batch_rows)
    progress = Keyword.get(opts, :progress, fn _ -> :ok end)

    for spec <- Rollups.specs(),
        opts[:tables] == nil or spec.target in opts[:tables],
        into: %{} do
      progress.(%{phase: :reseed, table: spec.target})
      {spec.target, reseed_spec(from, to, run, spec, n)}
    end
  end

  def reseed(_from, _to, _run, _opts), do: %{}

  defp reseed_spec(from, to, run, spec, n),
    do: reseed_batches(from, to, run, rollup_plan(spec), nil, 0, 0, n)

  defp rollup_plan(spec) do
    keys = for {k, _} <- spec.group, do: to_string(k)
    types = Map.new(Schema.table(spec.target).columns, &{&1.name, &1.type})
    %{keys: keys, key_types: Enum.map(keys, &types[&1]), spec: spec, types: types}
  end

  # ClickHouse to ClickHouse: the merged states of one page of keys, as RowBinary, byte for byte
  defp copy_states(from, to, plan, last, copied, n) do
    table = quote_ident(from, plan.spec.target)
    keys = Enum.map_join(plan.keys, ", ", &quote_ident(from, &1))
    {pred, params} = if last, do: after_keys(from, plan, last), else: {"", %{}}
    where = if pred == "", do: "", else: " WHERE " <> pred

    %Result{rows: page} =
      query!(
        from,
        "SELECT #{keys} FROM #{table} FINAL#{where} ORDER BY #{keys} LIMIT #{n}",
        params
      )

    if page == [] do
      copied
    else
      hi = page |> List.last() |> Enum.zip_with(plan.key_types, &to_insert(&1, &2))
      {upto, hparams} = upto_keys(from, plan, hi)
      range = [pred, upto] |> Enum.reject(&(&1 == "")) |> Enum.join(" AND ")
      cols = Enum.map_join(Schema.columns(plan.spec.target), ", ", &quote_ident(from, &1))

      {:ok, %{data: data}} =
        Ch.query(
          from.conn,
          "SELECT #{cols} FROM #{table} FINAL WHERE #{range}",
          Map.merge(params, hparams),
          format: "RowBinary",
          decode: false,
          timeout: @timeout
        )

      {:ok, _} =
        Ch.query(to.conn, "INSERT INTO #{table} (#{cols}) FORMAT RowBinary", data,
          encode: false,
          timeout: @timeout
        )

      copy_states(from, to, plan, hi, copied + length(page), n)
    end
  end

  # NOT key > hi, with its own parameter names
  defp upto_keys(s, plan, hi) do
    {gt, params} = after_keys(s, plan, hi)

    {"NOT (" <> Regex.replace(~r/\{k(\d+):/, gt, "{hk\\1:") <> ")",
     Map.new(params, fn {k, v} -> {"h" <> k, v} end)}
  end

  defp reseed_batches(from, to, run, plan, last, i, seeded, n) do
    {pred, params} = if last, do: after_keys(from, plan, last), else: {"", %{}}
    finals = finals(from, plan, {pred, params}, "LIMIT #{n}")

    if finals == [] do
      seeded
    else
      nk = length(plan.keys)
      first = Enum.take(hd(finals), nk)
      last = Enum.take(List.last(finals), nk)

      have =
        Map.new(finals(to, plan, between_keys(to, plan, first, last), ""), fn row ->
          {key_norm(Enum.take(row, nk)), row}
        end)

      seeds =
        finals
        |> Enum.map(&delta(plan, &1, Map.get(have, key_norm(Enum.take(&1, nk)))))
        |> Enum.reject(&is_nil/1)

      if seeds != [],
        do: write_seeds(to, plan, seeds, "migrate:#{run}:seed:#{plan.spec.target}:#{i}")

      reseed_batches(from, to, run, plan, last, i + 1, seeded + length(seeds), n)
    end
  end

  # what a source row adds to the target's finalized row of its key (nil: nothing); a missing key is the whole row
  defp delta(_plan, row, nil), do: row

  defp delta(plan, row, have) do
    nk = length(plan.keys)
    {keys, sv} = Enum.split(row, nk)
    {_, tv} = Enum.split(have, nk)

    {vals, changed?, [], []} =
      Enum.reduce(plan.spec.aggs, {[], false, sv, tv}, fn {c, agg}, {acc, ch, s, t} ->
        {vals, diff?, s, t} = merge_agg(elem(agg, 0), inner_type(plan.types[to_string(c)]), s, t)
        {acc ++ vals, ch or diff?, s, t}
      end)

    if changed?, do: keys ++ vals
  end

  # sums and uniq counts: the part the rebuild lacks; min, max, any and arg_*: the source value (merging it is a
  # no-op where they agree)
  defp merge_agg(f, _type, [a | s], [b | t]) when f in [:uniq, :uniq_if] do
    d = max(to_int(a) - to_int(b), 0)
    {[d], d > 0, s, t}
  end

  defp merge_agg(f, _type, [v, k | s], [_tv, tk | t])
       when f in [:arg_max, :arg_min, :arg_max_if, :arg_min_if] do
    {[v, k], key_norm([to_insert(k, @key_type)]) != key_norm([to_insert(tk, @key_type)]), s, t}
  end

  defp merge_agg(f, type, [a | s], [b | t]) when f in [:min, :max, :any],
    do: {[a], key_norm([to_insert(a, type)]) != key_norm([to_insert(b, type)]), s, t}

  defp merge_agg(_sum, _type, [a | s], [b | t]) do
    {x, y} = {num(a), num(b)}
    d = x - y

    if d > 1.0e-9 * max(abs(x), 1),
      do: {[d], true, s, t},
      else: {[if(is_float(d), do: 0.0, else: 0)], false, s, t}
  end

  defp num(nil), do: 0

  defp num(%Decimal{} = d),
    do: if(Decimal.integer?(d), do: Decimal.to_integer(d), else: Decimal.to_float(d))

  defp num(n) when is_number(n), do: n
  defp num(s) when is_binary(s), do: s |> Decimal.new() |> num()

  # one finalized row per logical key: keys, then per aggregate its value (and key for arg_*), uniq counts
  defp finals(s, plan, {pred, params}, tail) do
    keys = Enum.map(plan.keys, &quote_ident(s, &1))
    aggs = Enum.flat_map(plan.spec.aggs, &final_exprs(s, plan, &1))
    where = if pred == "", do: "", else: " WHERE " <> pred

    sql =
      "SELECT #{Enum.join(keys ++ aggs, ", ")} FROM #{quote_ident(s, plan.spec.target)}#{where} " <>
        "GROUP BY #{Enum.join(keys, ", ")} ORDER BY #{Enum.join(keys, ", ")} #{tail}"

    %Result{rows: rows} = query!(s, sql, params)

    Enum.map(rows, fn row ->
      {k, rest} = Enum.split(row, length(plan.keys))
      Enum.zip_with(k, plan.key_types, &to_insert(&1, &2)) ++ rest
    end)
  end

  defp after_keys(s, plan, last) do
    {terms, params} =
      plan.keys
      |> Enum.zip(Enum.zip(plan.key_types, last))
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {{col, {type, v}}, i}, acc ->
        name = "k#{i}"

        {{quote_ident(s, col), "{#{name}:#{param_type(type)}}"},
         Map.put(acc, name, param(v, type))}
      end)

    {lexicographic(terms), params}
  end

  # first <= key <= last: (key > first OR key = first) AND NOT key > last
  defp between_keys(s, plan, first, last) do
    {lo, p1} = after_keys(s, plan, first)
    {hi, p2} = after_keys(s, plan, last)
    hi = Regex.replace(~r/\{k(\d+):/, hi, "{hk\\1:")
    p2 = Map.new(p2, fn {k, v} -> {"h" <> k, v} end)

    eq =
      plan.keys
      |> Enum.with_index()
      |> Enum.map_join(" AND ", fn {c, i} ->
        "#{quote_ident(s, c)} = {k#{i}:#{param_type(Enum.at(plan.key_types, i))}}"
      end)

    {"((#{lo}) OR (#{eq})) AND NOT (#{hi})", Map.merge(p1, p2)}
  end

  # timestamps compare by their milliseconds (backends return different precisions)
  defp key_norm(values),
    do:
      Enum.map(
        values,
        &if(is_struct(&1, DateTime), do: DateTime.to_unix(&1, :millisecond), else: &1)
      )

  # per aggregate: the finalized value (and its key for arg_*); on ClickHouse by the column's state type
  defp final_exprs(%{kind: :clickhouse} = s, plan, {c, agg}),
    do: ch_final(quote_ident(s, to_string(c)), plan.types[to_string(c)], agg, plan, s)

  defp final_exprs(s, _plan, {c, agg}) do
    c = to_string(c)
    q = quote_ident(s, c)
    k = quote_ident(s, c <> "__k")

    case elem(agg, 0) do
      f when f in [:uniq, :uniq_if] ->
        seed = quote_ident(s, c <> "__seed")

        [
          "(count(DISTINCT #{q}) FILTER (WHERE #{q} <> '#{Layout.sentinel()}') + coalesce(sum(#{seed}), 0))"
        ]

      f when f in [:arg_max, :arg_max_if] ->
        ["arg_max(#{q}, #{k})", "max(#{k})"]

      f when f in [:arg_min, :arg_min_if] ->
        ["arg_min(#{q}, #{k})", "min(#{k})"]

      :min ->
        ["min(#{q})"]

      :max ->
        ["max(#{q})"]

      :any ->
        ["any_value(#{q})"]

      _ ->
        ["sum(#{q})"]
    end
  end

  defp ch_final(q, type, agg, plan, s) do
    value =
      case Regex.run(~r/\A(Simple)?AggregateFunction\((\w+)/, type || "") do
        [_, "Simple", f] -> "#{f}(#{q})"
        [_, "", f] -> "#{f}Merge(#{q})"
        nil -> "sum(#{q})"
      end

    f = elem(agg, 0)

    if f in [:arg_max, :arg_min, :arg_max_if, :arg_min_if],
      do: [value, arg_key(f, plan, s)],
      else: [value]
  end

  # ClickHouse keeps no argMax key a reader can get: the row's own last (first) timestamp stands in, 11 §10.4
  defp arg_key(f, plan, s) do
    want = if f in [:arg_max, :arg_max_if], do: :max, else: :min

    case Enum.find(plan.spec.aggs, fn {_, a} -> match?({^want, _}, a) end) do
      {c, _} -> "#{want}(#{quote_ident(s, to_string(c))})"
      nil -> "toDateTime64(0, 3, 'UTC')"
    end
  end

  defp write_seeds(to, plan, rows, token) do
    {cols, types, rows} = seed_rows(plan, rows)

    case DuckDB.insert(plan.spec.target, rows,
           conn: to.conn,
           columns: cols,
           types: types,
           token: token
         ) do
      :ok -> :ok
      {:error, e} when is_exception(e) -> raise e
      {:error, e} -> raise RuntimeError, "reseed of #{plan.spec.target} failed: #{inspect(e)}"
    end
  end

  # DuckDB rollup columns: keys, value (+ `c__k`) per aggregate, a uniq as the sentinel key value + `c__seed`
  defp seed_rows(plan, rows) do
    nk = length(plan.keys)

    layout =
      Enum.flat_map(plan.spec.aggs, fn {c, agg} ->
        c = to_string(c)
        inner = inner_type(plan.types[c])

        case elem(agg, 0) do
          f when f in [:uniq, :uniq_if] ->
            [{:uniq, c}]

          f when f in [:arg_max, :arg_min, :arg_max_if, :arg_min_if] ->
            [{:val, c, inner}, {:key, c}]

          _ ->
            [{:val, c, inner}]
        end
      end)

    cols =
      plan.keys ++
        Enum.flat_map(layout, fn
          {:uniq, c} -> [c, c <> "__seed"]
          {:val, c, _} -> [c]
          {:key, c} -> [c <> "__k"]
        end)

    types =
      plan.key_types ++
        Enum.flat_map(layout, fn
          {:uniq, _} -> ["UUID", "UInt64"]
          {:val, _, t} -> [t]
          {:key, _} -> ["DateTime64(3, 'UTC')"]
        end)

    rows =
      Enum.map(rows, fn row ->
        {keys, vals} = Enum.split(row, nk)

        {seeded, []} =
          Enum.flat_map_reduce(layout, vals, fn
            {:uniq, _}, [n | rest] -> {[Layout.sentinel(), to_int(n)], rest}
            {:val, _, t}, [v | rest] -> {[to_insert(v, t)], rest}
            {:key, _}, [k | rest] -> {[to_insert(k, "DateTime64(3, 'UTC')")], rest}
          end)

        keys ++ seeded
      end)

    {cols, types, rows}
  end

  defp inner_type(t) do
    case Regex.run(~r/\A(Simple)?AggregateFunction\((.*)\)\z/s, t || "") do
      [_, "Simple", args] ->
        args |> Parser.split_top(?,) |> List.last()

      [_, "", args] ->
        case Parser.split_top(args, ?,) do
          [_f, inner | _] -> inner
          [_f] -> "UInt64"
        end

      nil ->
        t
    end
  end

  # ---- verify -----------------------------------------------------------------------------------------------------

  @doc """
  Compares the sides: per base table the counts and a sampled checksum (`checksums: false` skips it), per rollup
  the finalized key counts. Returns `%{tables: [%{table, source, target, checksum: :ok | :mismatch | :skipped,
  ok}], rollups: [%{table, source, target}]}`.
  """
  @spec verify(side, side, keyword) :: map
  def verify(from, to, opts \\ []) do
    progress = Keyword.get(opts, :progress, fn _ -> :ok end)

    tables =
      for t <- base_tables(opts[:tables]) do
        progress.(%{phase: :verify, table: t})
        a = count_or_nil(from, t)
        b = count_or_nil(to, t)

        checksum = table_checksum(from, to, t, {a, b}, Keyword.get(opts, :checksums, true))

        %{
          table: t,
          source: a,
          target: b,
          checksum: checksum,
          ok: a != nil and a == b and checksum != :mismatch
        }
      end

    rollups =
      for t <- rollup_tables(opts[:tables]),
          spec = Enum.find(Rollups.specs(), &(&1.target == t)) do
        {a, b} = {key_count(from, spec), key_count(to, spec)}
        %{table: t, source: a, target: b, ok: a != nil and a == b}
      end

    %{tables: tables, rollups: rollups}
  end

  defp table_checksum(_from, _to, _t, _counts, false), do: :skipped
  defp table_checksum(_from, _to, _t, {a, b}, _) when a == nil or a != b, do: :mismatch
  defp table_checksum(_from, _to, _t, {0, _}, _), do: :ok
  defp table_checksum(from, to, t, {a, _}, _), do: checksum(from, to, t, a)

  # a side that cannot count fails the table instead of raising
  defp count_or_nil(side, t) do
    case count(side, t) do
      {:ok, n} -> n
      _ -> nil
    end
  end

  defp key_count(s, spec) do
    keys = Enum.map_join(spec.group, ", ", fn {k, _} -> quote_ident(s, to_string(k)) end)

    sql =
      "SELECT count(*) FROM (SELECT #{keys} FROM #{quote_ident(s, spec.target)} GROUP BY #{keys}) AS g"

    case query(s, sql, %{}) do
      {:ok, %Result{rows: [[n]]}} -> to_int(n)
      _ -> nil
    end
  end

  defp checksum(from, to, table, total) do
    cols = Schema.columns(table)
    types = Schema.types(table)
    key = key_columns(table)
    plan = %{table: table, cols: cols, types: types, key: key, key_idx: key_idx(cols, key)}
    keys = sample_keys(from, plan, max(div(total, @samples), 1))

    keys
    |> Enum.chunk_every(50)
    |> Enum.all?(fn chunk -> digest(from, plan, chunk) == digest(to, plan, chunk) end)
    |> if(do: :ok, else: :mismatch)
  end

  # every `step`-th key in key order, read in key-only pages
  defp sample_keys(s, plan, step) do
    kplan = %{
      plan
      | cols: plan.key,
        types: key_types(plan),
        key_idx: Enum.to_list(0..(length(plan.key) - 1)//1)
    }

    sample_pages(s, kplan, nil, step, 0, [])
  end

  defp sample_pages(s, kplan, last, step, i, acc) do
    rows = select(s, kplan, after_pred(s, kplan, last), "LIMIT 50000")

    if rows == [] or length(acc) >= @samples do
      acc |> Enum.reverse() |> Enum.uniq() |> Enum.take(@samples)
    else
      {picked, i} = Enum.reduce(rows, {acc, i}, &pick(&1, &2, step))
      sample_pages(s, kplan, List.last(rows), step, i, picked)
    end
  end

  defp pick(row, {acc, j}, step) when rem(j, step) == 0, do: {[row | acc], j + 1}
  defp pick(_row, {acc, j}, _step), do: {acc, j + 1}

  defp digest(s, plan, keys) do
    {preds, params} =
      keys
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {k, i}, acc ->
        {pred, p} = eq_pred(s, plan, k)
        p = Map.new(p, fn {name, v} -> {"s#{i}" <> name, v} end)
        {Regex.replace(~r/\{k(\d+):/, pred, "{s#{i}k\\1:"), Map.merge(acc, p)}
      end)

    pred = Enum.map_join(preds, " OR ", &"(#{&1})")

    s
    |> select(plan, {"(" <> pred <> ")", params}, "")
    |> Enum.map(fn row ->
      check = Enum.zip_with(row, plan.types, &to_check/2)
      :crypto.hash(:sha256, :erlang.term_to_binary(check))
    end)
    |> Enum.sort()
  end

  # ---- values -----------------------------------------------------------------------------------------------------

  @doc false
  # a read value in the form every backend's insert takes (16-byte UUIDs, JSON text, DateTime, IP tuples)
  def to_insert(nil, _type), do: nil
  def to_insert(v, "Nullable(" <> rest), do: to_insert(v, unwrap(rest))
  def to_insert(v, "LowCardinality(" <> rest), do: to_insert(v, unwrap(rest))

  def to_insert(v, "SimpleAggregateFunction(" <> rest),
    do: to_insert(v, rest |> unwrap() |> Parser.split_top(?,) |> List.last())

  def to_insert(<<_::128>> = b, "UUID"), do: b

  def to_insert(<<_::binary-36>> = s, "UUID"),
    do: s |> String.replace("-", "") |> Base.decode16!(case: :mixed)

  def to_insert(v, "JSON" <> _) when is_binary(v), do: v
  def to_insert(v, "JSON" <> _), do: Jason.encode!(v)

  def to_insert(list, "Array(" <> rest) when is_list(list),
    do: Enum.map(list, &to_insert(&1, unwrap(rest)))

  def to_insert(m, "Map(" <> rest) when is_map(m) or is_list(m) do
    [kt, vt] = rest |> unwrap() |> Parser.split_top(?,)
    Map.new(m, fn {k, v} -> {to_insert(k, kt), to_insert(v, vt)} end)
  end

  def to_insert(%NaiveDateTime{} = n, "DateTime" <> _), do: DateTime.from_naive!(n, "Etc/UTC")

  def to_insert(s, "DateTime" <> _) when is_binary(s) do
    {:ok, n} = NaiveDateTime.from_iso8601(s)
    DateTime.from_naive!(n, "Etc/UTC")
  end

  def to_insert(s, t) when t in ["Date", "Date32"] and is_binary(s), do: Date.from_iso8601!(s)
  def to_insert(%DateTime{} = d, t) when t in ["Date", "Date32"], do: DateTime.to_date(d)

  def to_insert(%NaiveDateTime{} = d, t) when t in ["Date", "Date32"],
    do: NaiveDateTime.to_date(d)

  def to_insert(s, ip) when ip in ["IPv6", "IPv4"] and is_binary(s) and byte_size(s) != 16 do
    {:ok, t} = s |> String.to_charlist() |> :inet.parse_address()
    t
  end

  def to_insert(<<_::128>> = b, "IPv6"), do: List.to_tuple(for(<<w::16 <- b>>, do: w))

  def to_insert(s, "FixedString(" <> n) when is_binary(s) do
    size = n |> unwrap() |> String.trim() |> String.to_integer()
    if byte_size(s) == 2 * size, do: Base.decode16!(s, case: :mixed), else: s
  end

  def to_insert(v, "Bool") when v in [0, 1], do: v == 1
  def to_insert(%Decimal{} = d, "Float" <> _), do: Decimal.to_float(d)
  def to_insert(%Decimal{} = d, "UInt" <> _), do: Decimal.to_integer(d)
  def to_insert(%Decimal{} = d, "Int" <> _), do: Decimal.to_integer(d)
  def to_insert(v, _type), do: v

  # a value in a canonical form for the checksum: equal on every backend for equal logical values
  defp to_check(v, type) do
    case base_type(type) do
      "JSON" <> _ when is_binary(v) -> v |> Jason.decode!() |> clean_json()
      "DateTime64" <> _ when is_struct(v, DateTime) -> DateTime.to_unix(v, :millisecond)
      "DateTime" <> _ when is_struct(v, DateTime) -> DateTime.to_unix(v)
      "Map(" <> _ when is_map(v) -> Enum.sort(v)
      _ -> v
    end
  end

  # ClickHouse's JSON type keeps neither nulls nor empty objects
  defp clean_json(m) when is_map(m),
    do: for({k, v} <- m, v = clean_json(v), v not in [nil, %{}], into: %{}, do: {k, v})

  defp clean_json(l) when is_list(l), do: Enum.map(l, &clean_json/1)
  defp clean_json(f) when is_float(f) and f == trunc(f), do: trunc(f)
  defp clean_json(v), do: v

  defp base_type("Nullable(" <> rest), do: base_type(unwrap(rest))
  defp base_type("LowCardinality(" <> rest), do: base_type(unwrap(rest))
  defp base_type(t), do: t

  defp json?(t), do: String.starts_with?(base_type(t), "JSON")

  # the type a value is encoded as: JSON goes as text, a SimpleAggregateFunction as its value type
  defp insert_type(t) do
    cond do
      json?(t) ->
        "String"

      String.starts_with?(t, "SimpleAggregateFunction(") ->
        t |> unwrap_prefix() |> Parser.split_top(?,) |> List.last()

      true ->
        t
    end
  end

  defp unwrap_prefix(t),
    do: t |> String.replace_prefix("SimpleAggregateFunction(", "") |> unwrap()

  defp param_type(t) do
    t = base_type(t)

    cond do
      String.starts_with?(t, "Enum") -> "String"
      String.starts_with?(t, "SimpleAggregateFunction(") -> param_type(insert_type(t))
      true -> t
    end
  end

  # parameters: UUIDs as text (every dialect binds text)
  defp param(<<_::128>> = b, t) do
    if base_type(t) == "UUID",
      do: DuckDB.Values.uuid(b),
      else: b
  end

  defp param(v, _t), do: v

  defp unwrap(rest), do: binary_part(rest, 0, byte_size(rest) - 1)

  defp to_int(n) when is_integer(n), do: n
  defp to_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_int(f) when is_float(f), do: trunc(f)
  defp to_int(s) when is_binary(s), do: String.to_integer(s)
  defp to_int(nil), do: 0

  # a checkpoint key as JSON text, and back
  defp encode_key(values, types) do
    values
    |> Enum.zip(types)
    |> Enum.map(fn {v, t} -> key_json(param(v, t)) end)
    |> Jason.encode!()
  end

  defp key_json(%DateTime{} = d), do: %{"t" => DateTime.to_iso8601(d)}
  defp key_json(%NaiveDateTime{} = d), do: %{"t" => NaiveDateTime.to_iso8601(d) <> "Z"}
  defp key_json(%Date{} = d), do: %{"d" => Date.to_iso8601(d)}
  defp key_json(t) when is_tuple(t), do: t |> :inet.ntoa() |> to_string()
  defp key_json(v), do: v

  defp decode_key(json, types) do
    json
    |> Jason.decode!()
    |> Enum.zip(types)
    |> Enum.map(fn
      {%{"t" => s}, _} ->
        {:ok, d, _} = DateTime.from_iso8601(s)
        d

      {%{"d" => s}, _} ->
        Date.from_iso8601!(s)

      {v, t} ->
        to_insert(v, t)
    end)
  end
end
