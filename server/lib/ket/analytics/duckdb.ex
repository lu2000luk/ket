defmodule Ket.Analytics.DuckDB do
  @moduledoc """
  The embedded DuckDB backend (11 §7.2, `KET_ANALYTICS_DB=duckdb`): one database file (`KET_DUCKDB_PATH`) owned by
  one node (`Ket.Analytics.DuckDB.Owner`), Ket's tables in schema `ket`, migrated from `priv/duckdb/migrations`.

    * Writes go through the owner's single writer connection (`Ket.Analytics.DuckDB.Writer`): each batch is one
      transaction with its insert token (exact replay dedup) and the rollups of its table.
    * Reads open a connection on the shared handle per statement and run under a timeout (`:timeout`, default
      30 s on `:read`, 10 min on `:batch`), at most 4 at once per owner (`Ket.Analytics.DuckDB.Gate`; more wait
      for a slot within their timeout); duckdbex 0.7.1 has no interrupt, so a timed-out statement finishes in the
      background holding its slot (the caller gets `:timeout` on time, not when it ends) and `cancel/2` is a
      no-op (`async_query: false`).
    * Deletes run in slices of `:chunk` rows (default 100k), one writer call each, so a large TTL delete
      interleaves with ingest instead of holding the writer.
    * TTLs are `Ket.Analytics.Janitor` deletes; backups are file copies (`Ket.Analytics.DuckDB.Backup`).
    * A DSR delete or update (`mark: true`) marks its table in `ket_purge_pending`; `purge_physical/2` of a table
      then rebuilds the database into a fresh file (`Ket.Analytics.DuckDB.Compact`, #195), so erased rows leave it.
    * Exports are `COPY (select) TO <file>` (`export/4`, `Ket.Analytics.DuckDB.Export`); the caller uploads the
      file (no `httpfs`: a query never downloads an extension).

  `conn:` takes the pool atoms (the node's owner) or an owner's name or pid (tests start their own).
  """
  @behaviour Ket.Analytics.Backend

  alias Ket.Analytics.{Backend, Capabilities, Error, Result, Schema}
  alias Ket.Analytics.Dialect.DuckDB, as: Dialect

  alias Ket.Analytics.DuckDB.{
    Backup,
    Compact,
    Compat,
    Conn,
    Editor,
    Export,
    Layout,
    Migrator,
    Owner,
    Scope,
    Values,
    Writer
  }

  @schema "ket"
  @pools [:read, :write, :batch]

  @impl true
  def name, do: :duckdb

  @impl true
  def configured?(_boot), do: true

  @impl true
  def child_specs(boot), do: [{Owner, owner_opts(boot)}]

  @doc "The owner options of a boot config."
  @spec owner_opts(keyword) :: keyword
  def owner_opts(boot),
    do: [
      path: boot[:duckdb_path] || "/var/lib/ket/analytics.duckdb",
      database: @schema,
      memory_limit: boot[:duckdb_memory_limit],
      threads: boot[:duckdb_threads]
    ]

  @impl true
  def migrate(boot), do: with_conn(boot, &Migrator.run(&1, database: @schema))

  @impl true
  def pending?(boot) do
    path = owner_opts(boot)[:path]
    not File.exists?(path) or with_conn(boot, &Migrator.pending(&1, database: @schema)) != []
  rescue
    _ -> true
  end

  @doc """
  The binaries' smoke test (11 §11): opens a scratch database in `dir` (default the system temp dir), applies every
  migration, writes and reads one row, and removes the files. Returns `:ok` or raises; `bin eval` prints nothing.
  """
  @spec selftest(String.t()) :: :ok
  # dir is the operator's temp dir; the scratch name is random
  # sobelow_skip ["Traversal.FileModule"]
  def selftest(dir \\ System.tmp_dir!()) do
    scratch =
      Path.join(dir, "ket-selftest-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower))

    {:ok, {_db, conn} = h} = Owner.open(path: Path.join(scratch, "selftest.duckdb"))

    try do
      Migrator.run(conn, database: @schema)
      Conn.exec!(conn, "CREATE TEMP TABLE selftest (n BIGINT)")
      Conn.exec!(conn, "INSERT INTO selftest VALUES (41), (1)")
      %{rows: [[42]]} = Conn.exec!(conn, "SELECT sum(n)::BIGINT FROM selftest")
      [] = Migrator.pending(conn, database: @schema)
      :ok
    after
      Owner.close(h)
      File.rm_rf!(scratch)
    end
  end

  # through the running owner, else a handle of its own (boot migrates before the owner starts); `read_only`
  # for the checks (`ket doctor`, `ket schema status`), which must neither create nor write the file
  defp with_conn(boot, fun, extra \\ []) do
    if Owner.running?(Owner) do
      case Owner.write(Owner, fun, :infinity) do
        {:error, %{__exception__: true} = e} -> raise e
        other -> other
      end
    else
      h =
        case Owner.open(owner_opts(boot) ++ extra) do
          {:ok, h} -> h
          # another process (a running Ket) holds the file's lock
          {:error, reason} -> raise "cannot open #{owner_opts(boot)[:path]}: #{inspect(reason)}"
        end

      {_db, conn} = h

      try do
        fun.(conn)
      after
        Owner.close(h)
      end
    end
  end

  @impl true
  def pending_versions(boot) do
    if File.exists?(owner_opts(boot)[:path]),
      do: {:ok, with_conn(boot, &Migrator.pending(&1, database: @schema), read_only: true)},
      else: {:ok, for({v, _, _} <- Migrator.migrations(migrations_path()), do: v)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp migrations_path, do: Application.app_dir(:ket, "priv/duckdb/migrations")

  @impl true
  # sobelow_skip ["Traversal.FileModule"]
  def server_info(boot) do
    if File.exists?(owner_opts(boot)[:path]) or Owner.running?(Owner) do
      {:ok, %Result{rows: [[version]]}} =
        with_conn(boot, &Conn.query(&1, "SELECT version()", [], :read), read_only: true)

      {:ok, %{version: version, now: DateTime.utc_now()}}
    else
      {:ok, %{version: "new file", now: DateTime.utc_now()}}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @impl true
  def running?, do: Owner.running?(Owner)

  @impl true
  def ping(conn, timeout) do
    case query({"SELECT 1", %{}}, conn: conn, timeout: timeout) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e}
    end
  end

  @impl true
  def capabilities,
    do: %Capabilities{
      name: :duckdb,
      cluster: false,
      native_ttl: false,
      insert_dedup: :token_table,
      rollups: :writer,
      uniq_state: :exploded,
      delete_predicate: :any,
      update: :sync,
      physical_purge: :rewrite,
      fold: :native,
      canon: :macro,
      editor_isolation: :parse_tree,
      server_export: [:file],
      sample: :hash_predicate,
      async_query: false
    }

  @impl true
  def dialect, do: Dialect

  @impl true
  def database(_boot), do: @schema

  defp owner(pool) when pool in @pools, do: Owner
  defp owner(owner), do: owner

  # ---- writes ----

  # one row: its staged text values, framed (`<<size::32, term>>`) so a concatenation splits back into rows
  @impl true
  def encode(rows, types) do
    for row <- Values.rows(rows, types) do
      t = :erlang.term_to_binary(row)
      <<byte_size(t)::32, t::binary>>
    end
  end

  # frames come from encode/2 on this node (WAL batches, writer buffers), never from a client
  # sobelow_skip ["Misc.BinToTerm"]
  @impl true
  def row_env(<<n::32, t::binary-size(n), _::binary>>) do
    [env | _] = :erlang.binary_to_term(t, [:safe])
    Values.uuid_bin(env)
  end

  defp unframe(<<>>), do: []

  # sobelow_skip ["Misc.BinToTerm"]
  defp unframe(<<n::32, t::binary-size(n), rest::binary>>),
    do: [:erlang.binary_to_term(t, [:safe]) | unframe(rest)]

  @impl true
  def insert(table, rows, opts) do
    columns = opts[:columns] || Schema.columns(Writer.bare(table))
    types = opts[:types] || types(table, columns)
    write_rows(table, columns, Values.rows(rows, types), opts)
  end

  @impl true
  def insert_encoded(table, data, opts) do
    columns = opts[:columns] || Schema.columns(Writer.bare(table))
    write_rows(table, columns, data |> IO.iodata_to_binary() |> unframe(), opts)
  end

  defp write_rows(table, columns, rows, opts) do
    fun = &Writer.insert(&1, Writer.bare(table), columns, rows, opts[:token])
    write(opts, fun)
  end

  defp types(table, columns) do
    by_name = Map.new(Schema.table(Writer.bare(table)).columns, &{&1.name, &1.type})
    Enum.map(columns, &Map.fetch!(by_name, &1))
  end

  @impl true
  def insert_select(table, {sql, params}, opts) do
    columns = opts[:columns] || Schema.columns(Writer.bare(table))
    {sql, params} = Dialect.render(sql, params)
    sql = Compat.rewrite(sql)

    write(opts, fn conn ->
      try do
        with :ok <- put_tz(conn, params),
             {:ok, sql} <- inline_scalars(conn, sql, params, nil) do
          Writer.insert_select(
            conn,
            Writer.bare(table),
            columns,
            {inline(sql, params), %{}},
            opts[:token]
          )
        end
      after
        Duckdbex.query(conn, "RESET VARIABLE ket_tz")
      end
    end)
  end

  # the query's zone, for the shim's calendar arithmetic (`_ket_tz()` in `priv/duckdb/compat.sql`)
  defp put_tz(conn, %{"tz" => tz}) when is_binary(tz),
    do: ok(Conn.query(conn, "SET VARIABLE ket_tz = " <> Dialect.lit(tz), [], :read))

  defp put_tz(_conn, _params), do: :ok

  @impl true
  def delete(table, {where, params}, opts) do
    name = Writer.bare(table)
    t = Writer.q(name)
    limit = Integer.to_string(Keyword.get(opts, :chunk, 100_000))
    sub = ["SELECT rowid FROM ", t, " WHERE ", where, " LIMIT ", limit]
    {sql, params} = Dialect.render(["DELETE FROM ", t, " WHERE rowid IN (", sub, ")"], params)
    with :ok <- mark(name, opts), do: delete_chunks(sql, params, opts)
  end

  # until a slice deletes nothing; DuckDB's DELETE returns the count
  defp delete_chunks(sql, params, opts) do
    case write(opts, &Conn.query(&1, sql, params, :write)) do
      {:ok, %Result{rows: [[n]]}} when is_integer(n) and n > 0 -> delete_chunks(sql, params, opts)
      {:ok, _} -> :ok
      error -> error
    end
  end

  # `mark: true` (DSR deletes and pseudonymizations): the table goes into `ket_purge_pending` BEFORE the write, so
  # a write that commits is always followed by the physical purge's rebuild (`Compact`); idempotent
  defp mark(name, opts) do
    if opts[:mark] do
      sql =
        "INSERT INTO ket_purge_pending VALUES ($1, CAST(now() AS TIMESTAMP)) ON CONFLICT (table_name) DO NOTHING"

      write(opts, &ok(Conn.query(&1, sql, [name], :write)))
    else
      :ok
    end
  end

  @impl true
  def update(table, set, {where, params}, opts) do
    name = Writer.bare(table)
    from = if opts[:from], do: [" FROM ", opts[:from]], else: []

    {sql, params} =
      Dialect.render(["UPDATE ", Writer.q(name), " SET ", set, from, " WHERE ", where], params)

    with :ok <- mark(name, opts), do: write(opts, &ok(Conn.query(&1, sql, params, :write)))
  end

  # `:all` (the Janitor, hourly): a CHECKPOINT, which drops row groups whose rows are all deleted; an open read
  # transaction refuses it and DuckDB reclaims them at its next one. A table (the weekly physical purge,
  # 06 §5.6.3): the database is rebuilt into a fresh file while a DSR write left a mark (`Compact`), so the erased
  # values leave the file; the first table's call clears every mark, the others find none.
  @impl true
  def purge_physical(:all, opts) do
    case write(opts, &Conn.query(&1, "CHECKPOINT", [], :write)) do
      {:ok, _} -> :ok
      {:error, %Error{message: m} = e} -> if m =~ "other transactions", do: :ok, else: {:error, e}
      error -> error
    end
  end

  def purge_physical(_table, opts) do
    case Compact.run(owner(Keyword.get(opts, :conn, :write))) do
      {:ok, _} ->
        :ok

      {:error, %Error{}} = e ->
        e

      {:error, %{__exception__: true} = e} ->
        {:error, %Error{kind: :failed, message: Exception.message(e)}}

      error ->
        error
    end
  end

  defp write(opts, fun) do
    case Owner.write(
           owner(Keyword.get(opts, :conn, :write)),
           fun,
           Keyword.get(opts, :timeout, 600_000)
         ) do
      {:error, %Error{}} = e ->
        e

      {:error, %{__exception__: true} = e} ->
        {:error, %Error{kind: :failed, message: Exception.message(e)}}

      other ->
        other
    end
  end

  defp ok({:ok, _}), do: :ok
  defp ok(error), do: error

  # ---- reads ----

  # Ket's statements pass the ClickHouse shim (`Compat`): syntax rewrites, then scalar `WITH`s evaluated first and
  # inlined as literals; UUID columns come back as 16 bytes like ClickHouse's. `raw: true` (a `duckdb` editor
  # query) runs the text as written. `database: "ket_sql_<hex>"` is the SQL editor (`Editor`): the search path is
  # the env schema and every statement passes the parse-tree check first (`trusted: true` skips it for Ket's own
  # editor statements); `format: "JSONCompact"` returns the body ClickHouse would; `EXPLAIN ESTIMATE` is
  # `estimate/2`'s row count.
  @impl true
  def query({sql, params}, opts) do
    {sql, params} = Dialect.render(sql, params)
    raw? = Keyword.get(opts, :raw, false)
    {estimate?, sql} = estimate_prefix(sql)
    sql = if raw?, do: sql, else: Compat.rewrite(sql)
    settings = Keyword.get(opts, :settings, [])
    path = if Editor.schema?(opts[:database]), do: opts[:database]

    mode = %{
      raw: raw?,
      editor: if(path && not Keyword.get(opts, :trusted, false), do: path),
      format: opts[:format],
      estimate: estimate?
    }

    # reads are SELECT-only; `write: true` writes through a named owner (`ket migrate`'s target)
    read? =
      Keyword.get(opts, :conn, :read) not in [:write, :batch] and
        not Keyword.get(opts, :write, false)

    run(time_limit(opts, settings), fn c ->
      with :ok <- search_path(c, path),
           :ok <- read_only(c, sql, read?),
           {:ok, r} <- statement(c, sql, params, mode) do
        row_limit(r, settings)
      end
    end)
  end

  defp estimate_prefix(sql) do
    case Regex.run(~r/\A\s*EXPLAIN ESTIMATE\s+(.*)\z/s, sql) do
      [_, rest] -> {true, rest}
      nil -> {false, sql}
    end
  end

  # the env schema first (its views), then the Ket schema (the function shim); Editor.schema?/1 checked the name
  defp search_path(_c, nil), do: :ok

  defp search_path(c, schema),
    do: ok(Conn.query(c, "SET search_path = '#{schema},#{@schema}'", [], :read))

  # ClickHouse's `max_execution_time` (seconds) is the Ket-side timeout here
  defp time_limit(opts, settings) do
    case settings[:max_execution_time] do
      s when is_integer(s) and s > 0 -> Keyword.put(opts, :timeout, s * 1000)
      _ -> opts
    end
  end

  # a read connection runs SELECTs only (ClickHouse: the read pool's `readonly = 2`); DuckDB's parser says which
  # statements a text holds. EXPLAIN / DESCRIBE of a SELECT are reads too.
  defp read_only(_c, _sql, false), do: :ok

  defp read_only(c, sql, true) do
    case Regex.run(~r/\A\s*(?:EXPLAIN|DESCRIBE|SUMMARIZE)\s+(.*)\z/is, sql) do
      [_, rest] -> read_only(c, rest, true)
      nil -> select_only(c, sql)
    end
  end

  defp select_only(c, sql) do
    case Conn.query(c, "SELECT CAST(json_serialize_sql($1) AS VARCHAR)", [sql], :read) do
      {:ok, %Result{rows: [[json]]}} when is_binary(json) ->
        if json =~ "Only SELECT statements",
          do:
            {:error,
             %Error{kind: :failed, message: "a read connection runs SELECT statements only"}},
          else: :ok

      _ ->
        :ok
    end
  end

  # `max_result_rows` with ClickHouse's default overflow mode (`throw`)
  defp row_limit(%Result{num_rows: n} = r, settings) do
    max = settings[:max_result_rows]

    if is_integer(max) and n > max and settings[:result_overflow_mode] in [nil, "throw", :throw],
      do: {:error, %Error{kind: :row_limit, message: "result has more than #{max} rows"}},
      else: {:ok, r}
  end

  defp statement(conn, sql, params, %{raw: true} = m) do
    with :ok <- editor_check(conn, sql, m.editor), do: finish(conn, inline(sql, params), %{}, m)
  end

  defp statement(conn, sql, params, m) do
    with :ok <- put_tz(conn, params),
         {:ok, sql} <- inline_scalars(conn, sql, params, m.editor),
         :ok <- editor_check(conn, sql, m.editor) do
      finish(conn, inline(sql, params), %{}, m)
    end
  end

  defp editor_check(_conn, _sql, nil), do: :ok
  defp editor_check(conn, sql, schema), do: Editor.check(conn, sql, schema)

  # the estimate of a checked statement: DuckDB's cardinality estimate, in ClickHouse's EXPLAIN ESTIMATE columns
  defp finish(conn, sql, params, %{estimate: true}) do
    with {:ok, %Result{rows: rows}} <- Conn.query(conn, "EXPLAIN " <> sql, params, :read) do
      cols = ["rows", "marks", "parts"]
      {:ok, %Result{columns: cols, rows: [[explained_rows(rows), 0, 0]], num_rows: 1, meta: %{}}}
    end
  end

  defp finish(conn, sql, params, m) do
    with {:ok, r} <- Conn.query(conn, sql, params, :read) do
      case m do
        %{format: "JSONCompact"} -> {:ok, json_compact(conn, sql, params, r)}
        %{raw: true} -> {:ok, r}
        _ -> {:ok, typed(conn, sql, params, r)}
      end
    end
  end

  defp explained_rows(rows) do
    text = rows |> List.flatten() |> Enum.filter(&is_binary/1) |> Enum.join("\n")

    ~r/~([\d,]+) [Rr]ows?/
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(fn [n] -> n |> String.replace(",", "") |> String.to_integer() end)
    |> Enum.max(fn -> 0 end)
  end

  # ClickHouse's JSONCompact body (`{meta: [{name, type}], data, rows}`) the SQL editor reads; types are DuckDB's
  defp json_compact(conn, sql, params, %Result{columns: cols, rows: rows} = r) do
    types =
      case Conn.query(conn, "DESCRIBE " <> sql, params, :read) do
        {:ok, %Result{rows: described}} -> Enum.map(described, fn [_name, type | _] -> type end)
        _ -> Enum.map(cols, fn _ -> nil end)
      end

    body =
      Jason.encode!(%{
        "meta" => Enum.zip_with(cols, types, &%{"name" => &1, "type" => &2}),
        "data" => Enum.map(rows, fn row -> Enum.map(row, &json_value/1) end),
        "rows" => length(rows)
      })

    %{r | rows: [body]}
  end

  defp json_value(%DateTime{} = d), do: d |> DateTime.to_naive() |> NaiveDateTime.to_string()
  defp json_value(%Date{} = d), do: Date.to_iso8601(d)
  defp json_value(%_{} = s), do: to_string(s)
  defp json_value(l) when is_list(l), do: Enum.map(l, &json_value/1)
  defp json_value(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.map(&json_value/1)

  defp json_value(m) when is_map(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), json_value(v)} end)

  defp json_value(b) when is_binary(b),
    do: if(String.valid?(b), do: b, else: Base.encode16(b, case: :lower))

  defp json_value(v), do: v

  defp inline_scalars(conn, sql, params, editor) do
    case Compat.split_scalars(sql) do
      :none ->
        {:ok, sql}

      {:ok, select, names, template} ->
        with :ok <- editor_check(conn, select, editor),
             {:ok, %Result{rows: [row]}} <- Conn.query(conn, inline(select, params), [], :read) do
          values = names |> Enum.zip(Enum.map(row, &Compat.literal/1)) |> Map.new()
          {:ok, template.(values)}
        end
    end
  end

  # the parameters as literals, right before a statement runs: DuckDB does not bind a parameter inside some lambdas
  # (`list_reduce`, which the funnel fold is), and duckdbex refuses a value the statement does not name. The values
  # are what `Dialect.render/2` made of Ket.Query.Params (text, numbers, booleans, nil, lists of them), each inside
  # the CAST the placeholder already is; `Compat.literal/1` doubles quotes, the only escape a DuckDB string has.
  @param_or_literal ~r/'(?:[^']|'')*'|"(?:[^"]|"")*"|--[^\n]*|\$(\w+)\b/

  defp inline(sql, params) when params == %{}, do: sql

  defp inline(sql, params) do
    Regex.replace(@param_or_literal, sql, fn
      whole, "" ->
        whole

      whole, name ->
        case Map.fetch(params, name) do
          {:ok, v} -> Compat.literal(v)
          :error -> whole
        end
    end)
  end

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  # duckdbex returns UUIDs as text: when a row holds one, the column types (DESCRIBE) say which columns to decode
  defp typed(conn, sql, params, %Result{rows: rows} = r) do
    with true <- Enum.any?(rows, &uuid_row?/1),
         {:ok, %Result{rows: cols}} <- Conn.query(conn, "DESCRIBE " <> sql, params, :read) do
      kinds = Enum.map(cols, fn [_name, type | _] -> type end)
      %{r | rows: Enum.map(rows, &uuid_row(&1, kinds))}
    else
      _ -> r
    end
  end

  defp uuid_row?(row), do: Enum.any?(row, &uuidish?/1)

  defp uuidish?(v) when is_binary(v) and byte_size(v) == 36, do: Regex.match?(@uuid, v)
  defp uuidish?([v | _]), do: uuidish?(v)
  defp uuidish?(_), do: false

  defp uuid_row(row, kinds), do: Enum.zip_with(row, kinds, &uuid_value/2)

  defp uuid_value(v, "UUID") when is_binary(v), do: Values.uuid_bin(v)
  defp uuid_value(l, "UUID[]") when is_list(l), do: Enum.map(l, &uuid_value(&1, "UUID"))
  defp uuid_value(v, _), do: v

  @impl true
  def query!(stmt, opts) do
    case query(stmt, opts) do
      {:ok, r} -> r
      {:error, %Error{} = e} -> raise e
      {:error, e} -> raise RuntimeError, "analytics query failed: #{inspect(e)}"
    end
  end

  # a write pool runs on the writer (DDL, DML from `query/2`); a read on its own connection, under a timeout
  defp run(opts, fun) do
    pool = Keyword.get(opts, :conn, :read)

    if (pool in [:write, :batch] or Keyword.get(opts, :write, false)) and
         not Keyword.get(opts, :read_only, false) do
      write(opts, fun)
    else
      timeout =
        Keyword.get(
          opts,
          :timeout,
          if(pool == :batch, do: 600_000, else: Ket.Config.setting(:query_timeout_s) * 1000)
        )

      read(owner(pool), fun, timeout)
    end
  end

  # not a Task: shutting one down waits for its exit, and a process inside a dirty NIF exits only when the
  # statement returns. The reader is never killed: it keeps its gate slot until the statement ends (a timed-out
  # read still occupies a dirty scheduler); a reader still waiting for a slot is cancelled. Its late reply goes to
  # an alias the caller dropped, so it never lands in the caller's mailbox.
  defp read(owner, fun, timeout) do
    reply_to = Process.alias()

    {pid, mon} =
      spawn_monitor(fn ->
        result =
          try do
            Owner.read(owner, fun)
          rescue
            e -> {:error, %Error{kind: :failed, message: Exception.message(e)}}
          end

        send(reply_to, {reply_to, result})
      end)

    receive do
      {^reply_to, result} ->
        Process.unalias(reply_to)
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, _, _, reason} ->
        Process.unalias(reply_to)
        {:error, {:exit, reason}}
    after
      timeout ->
        Process.unalias(reply_to)
        Process.demonitor(mon, [:flush])
        Owner.cancel(owner, pid)
        receive do: ({^reply_to, _} -> :ok), after: (0 -> :ok)
        {:error, %Error{kind: :timeout, message: "DuckDB statement ran past #{timeout} ms"}}
    end
  end

  # `fun` gets the result chunks (`%{data: rows, columns: names}`) on one read connection
  @impl true
  def stream({sql, params}, opts, fun) do
    {sql, params} = Dialect.render(sql, params)
    sql = if Keyword.get(opts, :raw, false), do: sql, else: Compat.rewrite(sql)

    run(Keyword.put(opts, :read_only, true), fn c ->
      res = if params == %{}, do: Duckdbex.query(c, sql), else: Duckdbex.query(c, sql, params)

      case res do
        {:ok, ref} -> {:ok, fun.(chunks(ref))}
        {:error, msg} -> {:error, Conn.error(msg, :read)}
      end
    end)
  end

  defp chunks(ref) do
    cols = Duckdbex.columns(ref)

    Stream.repeatedly(fn -> Duckdbex.fetch_chunk(ref) end)
    |> Stream.take_while(&(&1 != []))
    |> Stream.map(&%{data: Values.decode(&1), columns: cols})
  end

  @impl true
  def estimate({sql, params}, opts) do
    with {:ok, %Result{rows: rows}} <- query({["EXPLAIN ", sql], params}, opts) do
      {:ok, %{rows: [%{"rows" => explained_rows(rows)}], estimated_by: :duckdb}}
    end
  end

  @impl true
  def cancel(_id, _opts), do: :ok

  @impl true
  def progress(_prefix, _opts), do: %{}

  # names from the database, types the logical ones of the schema spec (`verify_columns/4`, DSR exports)
  @impl true
  def verify_columns(table, columns, types, opts),
    do: Backend.verify_described(describe(table, opts), columns, types)

  @impl true
  def describe(table, opts) do
    name = Writer.bare(table)
    types = Map.new(Schema.table(name).columns, &{&1.name, canonical(&1.type)})

    sql =
      "SELECT column_name FROM duckdb_columns() WHERE schema_name = {s:String} AND table_name = {t:String} ORDER BY column_index"

    with {:ok, %Result{rows: rows}} <- query({sql, %{"s" => @schema, "t" => name}}, opts) do
      {:ok, for([c] <- rows, Map.has_key?(types, c), do: [c, types[c]])}
    end
  end

  # ClickHouse spells an enum `Enum8('a' = 1, 'b' = 2)` in DESCRIBE, whatever the DDL's spacing
  defp canonical("Enum" <> _ = t) do
    [_, bits, args] = Regex.run(~r/\AEnum(8|16)\((.*)\)\z/s, t)

    pairs =
      args
      |> Layout.enum_map()
      |> Enum.sort()
      |> Enum.map_join(", ", fn {v, n} -> "'#{n}' = #{v}" end)

    "Enum#{bits}(#{pairs})"
  end

  defp canonical(t), do: t

  # `COPY (select) TO <file>` on a read connection (11 §4.4, `Ket.Analytics.DuckDB.Export`); DuckDB writes no
  # object store itself (no `httpfs`), so Ket uploads the file
  @impl true
  def export(_stmt, {:object, _dest, _path}, _format, _opts), do: {:error, :unsupported}

  def export(stmt, path, format, opts),
    do: run(Keyword.put(opts, :read_only, true), &Export.copy(&1, stmt, path, format))

  # a backup copy of the database file (`Ket.Analytics.DuckDB.Backup`)
  @impl true
  def backup(opts), do: Backup.run(owner(Keyword.get(opts, :conn, :write)), opts)

  # 26 §10.3: file and WAL size, memory in use against memory_limit, the owner's mailbox (its write queue)
  # the path is the configured database file (KET_DUCKDB_PATH) or a test's
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def health(opts) do
    conn = Keyword.get(opts, :conn, :read)
    path = opts[:path] || owner_opts(Application.get_env(:ket, :boot, []))[:path]

    files =
      for {name, file} <- [
            {"ket.analytics.file.size", path},
            {"ket.analytics.wal.size", path <> ".wal"}
          ],
          {:ok, %{size: n}} <- [File.stat(file)],
          do: {name, %{}, n}

    memory =
      case query({"SELECT CAST(sum(memory_usage_bytes) AS DOUBLE) FROM duckdb_memory()", %{}},
             conn: conn,
             raw: true
           ) do
        {:ok, %Result{rows: [[n]]}} when is_number(n) -> [{"ket.analytics.memory", %{}, n}]
        _ -> []
      end

    limit =
      with {:ok, %Result{rows: [[s]]}} <-
             query({"SELECT current_setting('memory_limit')", %{}}, conn: conn, raw: true),
           n when is_number(n) <- size_bytes(s) do
        [{"ket.analytics.memory.limit", %{}, n}]
      else
        _ -> []
      end

    queue =
      case Process.whereis(opts[:owner] || owner(conn)) do
        nil -> []
        pid -> [{"ket.analytics.queue", %{}, elem(Process.info(pid, :message_queue_len), 1)}]
      end

    files ++ memory ++ limit ++ queue
  end

  @units %{
    "b" => 1,
    "byte" => 1,
    "bytes" => 1,
    "kb" => 1000,
    "mb" => 1_000_000,
    "gb" => 1_000_000_000,
    "tb" => 1_000_000_000_000,
    "kib" => 1024,
    "mib" => 1_048_576,
    "gib" => 1_073_741_824,
    "tib" => 1_099_511_627_776
  }

  @doc false
  # DuckDB prints sizes as "3.7 GiB" or "512.0 MiB"
  def size_bytes(s) when is_binary(s) do
    case Regex.run(~r/^\s*([0-9.]+)\s*([A-Za-z]*)\s*$/, s) do
      [_, n, unit] ->
        unit = if unit == "", do: "b", else: String.downcase(unit)

        with {f, ""} <- Float.parse(n),
             mult when is_integer(mult) <- @units[unit],
             do: round(f * mult)

      _ ->
        nil
    end
  end

  def size_bytes(_), do: nil

  # ---- SQL editor (parse-tree isolation, `Editor`) ----

  # the env's schema of views, created once per owner and template version; no user or password to hand out
  @impl true
  def editor_ensure(env, opts) do
    with {:ok, env} <- editor_env(env) do
      owner = owner(Keyword.get(opts, :conn, :write))
      key = {Editor, owner, env}

      if :persistent_term.get(key, nil) == Editor.version(),
        do: {:ok, [database: Editor.schema(env)]},
        else:
          create_views(owner, key, Editor.version(), Editor.ddl(env, @schema),
            database: Editor.schema(env)
          )
    end
  end

  defp create_views(owner, key, version, ddl, creds) do
    res =
      Owner.write(owner, fn c ->
        Conn.exec!(c, "BEGIN TRANSACTION")
        Enum.each(ddl, &Conn.exec!(c, &1))
        Conn.exec!(c, "COMMIT")
        :ok
      end)

    case res do
      :ok ->
        :persistent_term.put(key, version)
        {:ok, creds}

      {:error, %Error{} = e} ->
        {:error, e}

      {:error, e} ->
        {:error, Ket.Error.ch_unavailable(__MODULE__, e)}
    end
  end

  defp editor_env(env) do
    case Ecto.UUID.cast(env) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, Ket.Error.new(:invalid_input, "invalid environment id")}
    end
  end

  @impl true
  def editor_drop(env, opts) do
    with {:ok, env} <- editor_env(env) do
      owner = owner(Keyword.get(opts, :conn, :write))
      :persistent_term.erase({Editor, owner, env})
      drop = "DROP SCHEMA IF EXISTS #{Editor.schema(env)} CASCADE"
      ok(write([conn: owner], &Conn.query(&1, drop, [], :write)))
    end
  end

  @impl true
  def editor_forget(env, opts) do
    with {:ok, env} <- editor_env(env),
         do: :persistent_term.erase({Editor, owner(Keyword.get(opts, :conn, :write)), env})

    :ok
  end

  @impl true
  def scope_ensure(scope, opts) do
    owner = owner(Keyword.get(opts, :conn, :write))
    {hex, creds} = Scope.creds(scope)
    key = {Scope, owner, hex}

    if :persistent_term.get(key, nil),
      do: {:ok, creds},
      else: create_views(owner, key, Scope.version(), Scope.ddl(scope, @schema), creds)
  end

  @impl true
  def scope_forget(scope, opts) do
    {hex, _} = Scope.creds(scope)
    :persistent_term.erase({Scope, owner(Keyword.get(opts, :conn, :write)), hex})
    :ok
  end

  @impl true
  def scope_sweep(keep, opts) do
    owner = owner(Keyword.get(opts, :conn, :write))

    Owner.write(owner, fn c ->
      {:ok, %{rows: rows}} =
        Conn.query(c, "SELECT DISTINCT schema_name FROM duckdb_schemas()", [], :write)

      gone =
        for([name] <- rows, hex = Ket.Analytics.Scope.parse(name), do: hex) |> Enum.uniq()

      gone = gone -- keep

      for hex <- gone do
        :persistent_term.erase({Scope, owner, hex})
        Enum.each(Scope.drop_sql(hex), &Conn.exec!(c, &1))
      end

      {:ok, length(gone)}
    end)
  end

  @impl true
  def scope_version, do: Scope.version()

  @impl true
  def editor_check(sql, env_id),
    do: Owner.read(Owner, &Editor.check(&1, sql, Editor.schema(env_id)))
end
