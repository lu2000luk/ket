defmodule Ket.Analytics.DuckDB do
  @moduledoc """
  The embedded DuckDB backend (11 §7.2, `KET_ANALYTICS_DB=duckdb`): one database file (`KET_DUCKDB_PATH`) owned by
  one node (`Ket.Analytics.DuckDB.Owner`), Ket's tables in schema `ket`, migrated from `priv/duckdb/migrations`.

    * Writes go through the owner's single writer connection (`Ket.Analytics.DuckDB.Writer`): each batch is one
      transaction with its insert token (exact replay dedup) and the rollups of its table.
    * Reads open a connection on the shared handle per statement and run under a timeout (`:timeout`, default
      30 s on `:read`, 10 min on `:batch`); duckdbex 0.7.1 has no interrupt, so a timed-out statement finishes in
      the background (the caller gets `:timeout` on time, not when it ends) and `cancel/2` is a no-op
      (`async_query: false`).
    * Deletes run in slices of `:chunk` rows (default 100k), one writer call each, so a large TTL delete
      interleaves with ingest instead of holding the writer.
    * TTLs are `Ket.Analytics.Janitor` deletes; backups are file copies (`Ket.Analytics.DuckDB.Backup`).
    * A DELETE marks its table in `ket_purge_pending`; `purge_physical/2` of such a table rewrites it
      (`Ket.Analytics.DuckDB.Compact`, #195), so erased rows leave the file.
    * Exports are `COPY (select) TO <file>` (`export/4`, `Ket.Analytics.DuckDB.Export`); the caller uploads the
      file (no `httpfs`: a query never downloads an extension).

  `conn:` takes the pool atoms (the node's owner) or an owner's name or pid (tests start their own).
  """
  @behaviour Ket.Analytics.Backend

  alias Ket.Analytics.{Capabilities, Error, Result, Schema}
  alias Ket.Analytics.Dialect.DuckDB, as: Dialect

  alias Ket.Analytics.DuckDB.{
    Backup,
    Compact,
    Conn,
    Export,
    Layout,
    Migrator,
    Owner,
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

  # through the running owner, else a handle of its own (boot migrates before the owner starts)
  defp with_conn(boot, fun) do
    if Owner.running?(Owner) do
      case Owner.write(Owner, fun, :infinity) do
        {:error, %{__exception__: true} = e} -> raise e
        other -> other
      end
    else
      {:ok, {_db, conn} = h} = Owner.open(owner_opts(boot))

      try do
        fun.(conn)
      after
        Owner.close(h)
      end
    end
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
    stmt = Dialect.render(sql, params)
    write(opts, &Writer.insert_select(&1, Writer.bare(table), columns, stmt, opts[:token]))
  end

  @impl true
  def delete(table, {where, params}, opts) do
    name = Writer.bare(table)
    t = Writer.q(name)
    limit = Integer.to_string(Keyword.get(opts, :chunk, 100_000))
    sub = ["SELECT rowid FROM ", t, " WHERE ", where, " LIMIT ", limit]
    {sql, params} = Dialect.render(["DELETE FROM ", t, " WHERE rowid IN (", sub, ")"], params)
    delete_chunks(name, sql, params, opts)
  end

  # until a slice deletes nothing; DuckDB's DELETE returns the count. A slice that removed rows marks the table
  # for the physical purge's rewrite in the same writer call.
  defp delete_chunks(name, sql, params, opts) do
    fun = fn conn ->
      with {:ok, %Result{rows: [[n]]}} = ok when is_integer(n) and n > 0 <-
             Conn.query(conn, sql, params, :write),
           :ok <- mark_pending(conn, name),
           do: ok
    end

    case write(opts, fun) do
      {:ok, %Result{rows: [[n]]}} when is_integer(n) and n > 0 ->
        delete_chunks(name, sql, params, opts)

      {:ok, _} ->
        :ok

      error ->
        error
    end
  end

  @pending "ket_purge_pending"

  defp mark_pending(_conn, @pending), do: :ok
  defp mark_pending(_conn, "ket_insert_tokens"), do: :ok

  defp mark_pending(conn, name) do
    sql =
      "INSERT INTO #{@pending} VALUES ($1, CAST(now() AS TIMESTAMP)) ON CONFLICT (table_name) DO NOTHING"

    case Conn.query(conn, sql, [name], :write) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @impl true
  def update(table, set, {where, params}, opts) do
    from = if opts[:from], do: [" FROM ", opts[:from]], else: []
    sql = ["UPDATE ", Writer.q(Writer.bare(table)), " SET ", set, from, " WHERE ", where]
    {sql, params} = Dialect.render(sql, params)
    write(opts, &ok(Conn.query(&1, sql, params, :write)))
  end

  # `:all` (the Janitor, hourly): a CHECKPOINT, which drops row groups whose rows are all deleted. A table (the
  # weekly physical purge, 06 §5.6.3): rewritten when a DELETE marked it (`Compact`), so the erased rows leave the
  # file's blocks. An open read transaction refuses a CHECKPOINT: the rows are already invisible and DuckDB
  # reclaims them at its next one.
  @impl true
  def purge_physical(:all, opts), do: checkpoint(opts)

  def purge_physical(table, opts) do
    with {:ok, _} <- write(opts, &Compact.run(&1, Writer.bare(table))), do: checkpoint(opts)
  end

  defp checkpoint(opts) do
    case write(opts, &Conn.query(&1, "CHECKPOINT", [], :write)) do
      {:ok, _} -> :ok
      {:error, %Error{message: m} = e} -> if m =~ "other transactions", do: :ok, else: {:error, e}
      error -> error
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

  # `inline: true`: parameters as literals, for statements DuckDB cannot prepare (`DESCRIBE`)
  @impl true
  def query({sql, params}, opts) do
    {sql, params} =
      if opts[:inline], do: {Dialect.inline(sql, params), %{}}, else: Dialect.render(sql, params)

    run(opts, &Conn.query(&1, sql, params, :read))
  end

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

    if pool in [:write, :batch] and not Keyword.get(opts, :read_only, false) do
      write(opts, fun)
    else
      timeout = Keyword.get(opts, :timeout, if(pool == :batch, do: 600_000, else: 30_000))
      read(owner(pool), fun, timeout)
    end
  end

  # not a Task: shutting one down waits for its exit, and a process inside a dirty NIF exits only when the
  # statement returns; here the caller stops waiting at the timeout and the reader dies whenever it can
  defp read(owner, fun, timeout) do
    parent = self()
    ref = make_ref()

    {pid, mon} =
      spawn_monitor(fn ->
        result =
          try do
            Owner.read(owner, fun)
          rescue
            e -> {:error, %Error{kind: :failed, message: Exception.message(e)}}
          end

        send(parent, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, _, _, reason} ->
        {:error, {:exit, reason}}
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(mon, [:flush])
        receive do: ({^ref, _} -> :ok), after: (0 -> :ok)
        {:error, %Error{kind: :timeout, message: "DuckDB statement ran past #{timeout} ms"}}
    end
  end

  # `fun` gets the result chunks (`%{data: rows, columns: names}`) on one read connection
  @impl true
  def stream({sql, params}, opts, fun) do
    {sql, params} = Dialect.render(sql, params)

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
      text = rows |> List.flatten() |> Enum.filter(&is_binary/1) |> Enum.join("\n")

      rows =
        Regex.scan(~r/~([\d,]+) [Rr]ows?/, text, capture: :all_but_first)
        |> Enum.map(fn [n] -> n |> String.replace(",", "") |> String.to_integer() end)

      {:ok, %{rows: [%{"rows" => Enum.max(rows, fn -> 0 end)}], estimated_by: :duckdb}}
    end
  end

  @impl true
  def cancel(_id, _opts), do: :ok

  @impl true
  def progress(_prefix, _opts), do: %{}

  # the ingest boot check (`Ket.Ingest.Rows.verify/2`): `describe/2` against the writer's columns and types;
  # `properties` is described as `JSON` but sent as text
  @impl true
  def verify_columns(table, columns, types, opts) do
    rows =
      case describe(table, opts) do
        {:ok, rows} -> rows
        {:error, %{__exception__: true} = e} -> raise e
        {:error, e} -> raise RuntimeError, "analytics describe failed: #{inspect(e)}"
      end

    actual =
      for [name, type | _] <- rows,
          do: {name, if(String.starts_with?(type, "JSON"), do: "String", else: type)}

    expected = Enum.zip(columns, types)
    if actual == expected, do: :ok, else: {:error, {expected, actual}}
  end

  # names from the database, types the logical ones of the schema spec (`verify_columns/4`, DSR exports)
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

  # ---- SQL editor (parse-tree isolation, #194) ----

  @impl true
  def editor_ensure(_env, _opts), do: {:error, editor_missing()}

  @impl true
  def editor_drop(_env, _opts), do: :ok

  @impl true
  def editor_forget(_env, _opts), do: :ok

  @impl true
  def editor_check(_sql, _env_id), do: {:error, editor_missing()}

  defp editor_missing,
    do:
      Ket.Error.new(
        :unsupported_feature,
        "the SQL editor on DuckDB arrives with its parse-tree isolation (#194)"
      )
end
