defmodule Ket.Analytics.Doris do
  @moduledoc """
  The Apache Doris backend (11 §7.4, R-25): MyXQL pools against the FE for queries and DDL, HTTP Stream Load for
  ingest, the migrator `Ket.Analytics.Doris.Migrator`, the materialized views as writer statements
  (`Ket.Analytics.Doris.Rollups`).

  Pools (`KET_DORIS_URL`, reads on `KET_DORIS_READ_URL` when set): `Write` 4, `Read` 16, `Batch` 4, each session
  initialized with `time_zone = '+00:00'` (the dialect and DDL assume UTC, like CH's `DateTime64(3, 'UTC')`) and its
  pool's limits (`query_timeout`, `exec_mem_limit`); a Finch pool for Stream Load
  (`KET_DORIS_HTTP_URL`, default the FE host on 8030). `KET_DORIS_USER` / `KET_DORIS_PASSWORD` replace the URL's
  userinfo.

  A connection (`conn:`) is a pool atom or `%{sql: <MyXQL conn>, http: <Stream Load target>}` (tests; an optional
  `mysql:` keyword of MyXQL options is where an editor user's own connection goes).

  Writes (11 §7.4): a table without rollups is one Stream Load with `label` = the batch token (a replay is the
  reused label of a finished load: success). A rollup source (`events`, `ai_requests`, `release_sessions`,
  `user_id_overrides`) is loaded into `stage_<table>` with a `_batch` column, then one labeled explicit transaction
  (`BEGIN WITH LABEL`) copies the batch into the table and every rollup (11 §7.5: the transaction path; the
  async-MV fallback is not built). The staging load must be visible before the transaction reads it back (a
  `Publish Timeout` is retried). A replayed batch finds both labels used and returns `:ok` once
  `SHOW TRANSACTION` reports the used label `VISIBLE` / `COMMITTED`; a label still in `PREPARE` (an attempt that
  crashed before COMMIT, aborted later by Doris) is a retryable error. Unlabeled writes
  (`insert/3` without `:token`) get a random token on staged tables and `group_commit` on the others.

  Queries: Ket's statements are turned into Doris SQL by `Ket.Analytics.Doris.Compat.rewrite/1` (`raw: true`, a
  `doris`-dialect editor query, runs as written) and refused with `capability_missing` when a ClickHouse function
  without a Doris equivalent is left; parameters are inlined by `Ket.Analytics.Dialect.Doris.render/2`;
  `:settings` `max_execution_time` / `max_memory_usage` become a `SET_VAR` hint; a `:query_id` is the session's
  `trace_id`, so `cancel/2` is `KILL QUERY '<id>'` (a prefix cancels every running id this node registered with
  it). `format: "JSONCompact"` returns the ClickHouse-shaped body (`meta`, `data`, `rows`) the SQL editor reads.
  With `:username` / `:password` / `:database` (the editor's env user, `Ket.Analytics.Doris.Editor`) the statement
  runs on a connection of its own as that user.
  """
  @behaviour Ket.Analytics.Backend

  alias Ket.Analytics.{Capabilities, Error, Result, Schema}
  alias Ket.Analytics.Dialect.Doris, as: Dialect

  alias Ket.Analytics.Doris.{
    Compat,
    Delete,
    Editor,
    Encoder,
    Export,
    Migrator,
    Rollups,
    Scope,
    StreamLoad
  }

  @pools [
    {Ket.Analytics.Doris.Write, :write, 4,
     "SET time_zone = '+00:00', query_timeout = 600, insert_timeout = 600"},
    {Ket.Analytics.Doris.Read, :read, 16, "SET time_zone = '+00:00'"},
    {Ket.Analytics.Doris.Batch, :batch, 4,
     "SET time_zone = '+00:00', query_timeout = 600, exec_mem_limit = 4000000000"}
  ]
  @queries Ket.Analytics.Doris.Queries
  @finch Ket.Analytics.Doris.Finch
  @trace_id ~r/\A[A-Za-z0-9_:.\-]{1,128}\z/
  @already ~r/already (been )?used|already exists|label.*exist/i
  @committed ~w(VISIBLE COMMITTED)
  @timeout 15_000

  @impl true
  def name, do: :doris

  @impl true
  def configured?(boot), do: boot[:doris_url] != nil

  @impl true
  def child_specs(boot) do
    case boot[:doris_url] do
      nil ->
        []

      url ->
        write = conn_opts(boot, url)
        read = conn_opts(boot, boot[:doris_read_url] || url)

        Enum.map(@pools, &pool_spec(&1, if(elem(&1, 1) == :read, do: read, else: write))) ++
          [
            {Registry, keys: :unique, name: @queries},
            {Finch, name: @finch, pools: %{default: [size: 16, count: 1]}}
          ]
    end
  end

  defp pool_spec({name, kind, size, session}, opts) do
    session = if kind == :read, do: session <> read_limits(), else: session

    [name: name, pool_size: size, after_connect: {__MODULE__, :session, [session]}]
    |> Kernel.++(opts)
    |> MyXQL.child_spec()
    |> Supervisor.child_spec(id: name)
  end

  @doc false
  def session(conn, sql), do: MyXQL.query!(conn, sql, [], query_type: :text)

  @impl true
  def migrate(boot) do
    case boot[:doris_url] do
      nil -> []
      url -> with_admin(boot, url, &Migrator.run(&1, migrate_opts(boot)))
    end
  end

  @impl true
  def pending?(boot) do
    case boot[:doris_url] do
      nil ->
        false

      url ->
        with_admin(boot, url, &(Migrator.pending(&1, database: database(boot)) != []))
    end
  rescue
    _ -> true
  end

  # a connection without a database selected: the migrator creates it
  defp with_admin(boot, url, fun) do
    opts = boot |> conn_opts(url) |> Keyword.delete(:database)
    {:ok, conn} = MyXQL.start_link([pool_size: 1] ++ opts)

    try do
      fun.(conn)
    after
      GenServer.stop(conn)
    end
  end

  @doc "Migrator options from the boot config (database, replication, the bundled `ket_funnel` jar)."
  @spec migrate_opts(keyword) :: keyword
  def migrate_opts(boot) do
    [
      database: database(boot),
      replication: boot[:doris_replication] || 1,
      udf_url: udf_url(boot),
      udf_md5: udf_md5()
    ]
  end

  defp udf_url(boot) do
    boot[:doris_udf_url] ||
      (boot[:public_url] &&
         String.trim_trailing(boot[:public_url], "/") <> "/_ket/doris/ket-udf.jar")
  end

  # the jar #197 builds into priv/doris/udf (absent in dev builds without a JDK); md5 is the checksum Doris's
  # CREATE FUNCTION property takes, not a security boundary
  # sobelow_skip ["Traversal.FileModule", "Crypto.WeakHash"]
  defp udf_md5 do
    case File.read(Application.app_dir(:ket, "priv/doris/udf/ket-udf.jar")) do
      {:ok, jar} -> :crypto.hash(:md5, jar) |> Base.encode16(case: :lower)
      _ -> nil
    end
  end

  @impl true
  def pending_versions(boot) do
    case boot[:doris_url] do
      nil -> {:ok, []}
      url -> admin_call(boot, url, &pending_or_all(&1, boot))
    end
  end

  # a fresh install (no database, no bookkeeping table) lacks every version
  defp pending_or_all(conn, boot) do
    Migrator.pending(conn, database: database(boot))
  rescue
    _ in MyXQL.Error ->
      for {v, _, _} <- Migrator.migrations(Application.app_dir(:ket, "priv/doris/migrations")),
          do: v
  end

  @impl true
  def server_info(boot) do
    case boot[:doris_url] do
      nil ->
        {:error, "KET_DORIS_URL is not set"}

      url ->
        admin_call(boot, url, fn conn ->
          %{rows: [[version, now]]} =
            MyXQL.query!(conn, "SELECT version(), unix_timestamp(now(3)) * 1000", [],
              query_type: :text,
              timeout: 5_000
            )

          %{version: version, now: DateTime.from_unix!(trunc(to_num(now)), :millisecond)}
        end)
    end
  end

  defp to_num(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_num(n) when is_number(n), do: n
  defp to_num(s) when is_binary(s), do: s |> Float.parse() |> elem(0)

  defp admin_call(boot, url, fun) do
    {:ok, with_admin(boot, url, fun)}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @impl true
  def running?, do: Process.whereis(Ket.Analytics.Doris.Write) != nil

  @impl true
  def ping(conn, timeout) do
    case MyXQL.query(conn(conn).sql, "SELECT 1", [], query_type: :text, timeout: timeout) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @impl true
  def capabilities,
    do: %Capabilities{
      name: :doris,
      cluster: true,
      native_ttl: :partial,
      insert_dedup: :label,
      rollups: :writer,
      uniq_state: :hll,
      delete_predicate: :key_only,
      update: :sync,
      physical_purge: :compaction,
      fold: :udaf,
      canon: :join,
      editor_isolation: :db_users,
      server_export: [:s3],
      sample: :hash_predicate,
      async_query: true
    }

  @impl true
  def dialect, do: Dialect

  @impl true
  def database(boot) do
    case boot[:doris_url] && URI.parse(boot[:doris_url]).path do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end

  @doc "MyXQL options from a `mysql://user:pass@host:9030/db` URL (`KET_DORIS_USER` / `_PASSWORD` win)."
  @spec conn_opts(keyword, String.t()) :: keyword
  def conn_opts(boot, url) do
    uri = URI.parse(url)
    [user, pass] = Enum.take(String.split(uri.userinfo || "", ":", parts: 2) ++ ["", ""], 2)

    [
      hostname: uri.host,
      port: uri.port || 9030,
      username: boot[:doris_user] || URI.decode(user),
      password: boot[:doris_password] || URI.decode(pass),
      database: database(boot)
    ]
  end

  @doc "The Stream Load target of the boot config."
  @spec http(keyword) :: StreamLoad.http()
  def http(boot) do
    opts = conn_opts(boot, boot[:doris_url] || "mysql://localhost")

    %{
      url: boot[:doris_http_url] || "http://#{opts[:hostname]}:8030",
      user: opts[:username],
      password: opts[:password],
      database: opts[:database],
      finch: @finch
    }
  end

  @doc "A connection map for a pool atom; a map is already one."
  @spec conn(term) :: %{sql: term, http: StreamLoad.http()}
  def conn(pool) when pool in [:read, :write, :batch] do
    {name, _, _, _} = Enum.find(@pools, &(elem(&1, 1) == pool))
    %{sql: name, http: http(Application.get_env(:ket, :boot, []))}
  end

  def conn(%{sql: _, http: _} = c), do: c

  # ---- writes ----

  @impl true
  def encode(rows, types), do: Encoder.encode(rows, types)

  @impl true
  def row_env(row), do: Encoder.row_env(row)

  @impl true
  def insert(table, rows, opts),
    do: insert_encoded(table, encode(rows, Keyword.fetch!(opts, :types)), opts)

  @impl true
  def insert_encoded(table, data, opts) do
    table = to_string(table)
    c = conn(Keyword.get(opts, :conn, :write))
    columns = Keyword.fetch!(opts, :columns)

    if table in Rollups.sources() do
      label = label(opts[:token] || random_token())

      with :ok <-
             StreamLoad.load(c.http, "stage_" <> table, columns, data,
               label: "ket_s_" <> label,
               constants: [{"_batch", label}],
               visible: true
             ) do
        transaction(
          c.sql,
          "ket_r_" <> label,
          Rollups.statements(c.http.database, table, columns, label)
        )
      end
    else
      StreamLoad.load(c.http, table, columns, data,
        label: opts[:token] && "ket_" <> label(opts[:token])
      )
    end
  end

  @doc "The Doris label of a batch token: Ket tokens hold `@` and `.`, labels take `[A-Za-z0-9_]` up to 128."
  @spec label(String.t()) :: String.t()
  def label(token),
    do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower) |> binary_part(0, 40)

  defp random_token, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  # 11 §7.4: one labeled explicit transaction; a used label means this batch already committed
  defp transaction(sql_conn, label, stmts) do
    DBConnection.run(sql_conn, &begin_and_run(&1, label, stmts), timeout: 600_000)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp begin_and_run(c, label, stmts) do
    case text(c, "BEGIN WITH LABEL #{label}", 600_000) do
      {:ok, _} -> run_all(c, label, stmts)
      error -> replayed(c, label, error)
    end
  end

  # a used label at BEGIN or COMMIT: a batch that already committed, unless its transaction is still open
  defp replayed(c, label, {:error, %MyXQL.Error{message: m}} = e) do
    if m =~ @already, do: label_status(c, label), else: normalize(e)
  end

  defp replayed(_c, _label, error), do: normalize(error)

  defp label_status(c, label) do
    case text(c, "SHOW TRANSACTION WHERE LABEL = '#{label}'", 60_000) do
      {:ok, %MyXQL.Result{columns: cols, rows: [row | _]}} ->
        status = cols |> Enum.zip(row) |> Map.new() |> Map.get("TransactionStatus")
        if status in @committed, do: :ok, else: {:error, open_label(label, status)}

      {:ok, _} ->
        {:error, open_label(label, "unknown")}

      error ->
        normalize(error)
    end
  end

  defp open_label(label, status),
    do: %Error{kind: :failed, message: "doris transaction #{label} is #{status}, not committed"}

  defp run_all(c, label, stmts) do
    failed =
      Enum.reduce_while(stmts, nil, fn sql, nil ->
        case text(c, sql, 600_000) do
          {:ok, _} -> {:cont, nil}
          error -> {:halt, error}
        end
      end)

    if failed do
      text(c, "ROLLBACK", 60_000)
      normalize(failed)
    else
      commit(c, label)
    end
  end

  defp commit(c, label) do
    case text(c, "COMMIT", 600_000) do
      {:ok, _} -> :ok
      error -> replayed(c, label, error)
    end
  end

  # `columns:` names the select's columns (default: all, in order)
  @impl true
  def insert_select(table, {sql, params}, opts) do
    cols =
      case opts[:columns] do
        nil -> ""
        cs -> " (" <> Enum.map_join(cs, ", ", &Dialect.quote_ident/1) <> ")"
      end

    with :ok <- exec(["INSERT INTO ", to_string(table), cols, " ", sql], params, opts),
         do: sync_map(table, :upsert, opts)
  end

  # by table model (`Ket.Analytics.Doris.Delete`): one DELETE on Unique tables and plain predicates, key pages
  # otherwise; `ttl: true` skips tables whose TTL is a dynamic partition
  @impl true
  def delete(table, {where, params}, opts) do
    {pred, _} = Dialect.render(where, params)
    c = Keyword.put_new(opts, :conn, :write)

    with :ok <- Delete.run(to_string(table), pred, opts, &query({&1, %{}}, c)),
         do: sync_map(table, :delete, opts)
  end

  # Unique (merge-on-write) tables only, as 11 §4.4 lays out the pseudonymized and squashed tables; `from:` a
  # FROM clause (`UPDATE t SET … FROM (…) AS o WHERE …`)
  @impl true
  def update(table, set, {where, params}, opts) do
    from = if opts[:from], do: [" FROM ", opts[:from]], else: []

    with :ok <-
           exec(["UPDATE ", to_string(table), " SET ", set, from, " WHERE ", where], params, opts),
         do: sync_map(table, :upsert, opts)
  end

  # `user_overrides_map` (the dictionary stand-in, 11 §4.1) follows `user_id_overrides`: batches write it in their
  # transaction (`Rollups`); a write outside a batch (unmerge's tombstone, the squash's mark, DSR) re-derives the
  # rows whose version moved, and a delete drops the map rows whose override is gone
  defp sync_map(table, kind, opts) do
    case String.split(to_string(table), ".") do
      [db, "user_id_overrides"] -> sync_map_sql(db <> ".", kind, opts)
      ["user_id_overrides"] -> sync_map_sql("", kind, opts)
      _ -> :ok
    end
  end

  defp sync_map_sql(p, :upsert, opts) do
    exec(
      """
      INSERT INTO #{p}user_overrides_map (`env_id`, `from_user_id`, `to_user_id`, `version`)
      SELECT o.env_id, o.from_user_id, if(o.is_deleted = 1, o.from_user_id, o.to_user_id), o.version
      FROM #{p}user_id_overrides AS o LEFT JOIN #{p}user_overrides_map AS m
        ON m.env_id = o.env_id AND m.from_user_id = o.from_user_id
      WHERE m.from_user_id IS NULL OR m.version < o.version
      """,
      %{},
      opts
    )
  end

  defp sync_map_sql(p, :delete, opts) do
    exec(
      """
      DELETE FROM #{p}user_overrides_map WHERE NOT EXISTS (SELECT 1 FROM #{p}user_id_overrides AS o
        WHERE o.env_id = user_overrides_map.env_id AND o.from_user_id = user_overrides_map.from_user_id)
      """,
      %{},
      opts
    )
  end

  # Doris drops deleted rows in compaction by itself (merge-on-write delete bitmaps, delete predicates at base
  # compaction); 11 §4.4 [verify]: a full-compaction trigger on the pinned release would force it
  @impl true
  def purge_physical(_table, _opts), do: :ok

  defp exec(sql, params, opts) do
    case query({sql, params}, Keyword.put_new(opts, :conn, :write)) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  # ---- reads ----

  @impl true
  def query({sql, params}, opts) do
    with {:ok, sql} <- to_doris(sql, opts[:raw]),
         [] <- if(opts[:raw], do: [], else: Compat.unsupported(sql) ++ udaf_missing(sql)) do
      run_query(sql, params, opts)
    else
      {:error, _} = error -> error
      names -> {:error, missing(names)}
    end
  end

  # the rewrite parses brackets and clauses: text it cannot read is the caller's error, not a crash
  defp to_doris(sql, raw) do
    {:ok, if(raw, do: Compat.top_aliases(sql), else: Compat.rewrite(sql))}
  rescue
    _ in [ArgumentError, MatchError] ->
      {:error,
       %Error{kind: :failed, code: "invalid_input", message: "the statement could not be parsed"}}
  end

  # a build without the jar registers no `ket_funnel` (`migrate_opts/1`): its funnels are refused like any function
  # Doris lacks, not sent to fail with Doris's unknown-function error
  defp udaf_missing(sql) do
    if String.contains?(sql, "ket_funnel(") and not jar?(), do: ["ket_funnel"], else: []
  end

  defp jar? do
    case :persistent_term.get({__MODULE__, :jar?}, nil) do
      nil -> tap(udf_md5() != nil, &:persistent_term.put({__MODULE__, :jar?}, &1))
      jar? -> jar?
    end
  end

  defp missing(names),
    do: %Error{
      kind: :failed,
      code: "capability_missing",
      message: "no Doris equivalent for #{Enum.join(names, ", ")}"
    }

  defp run_query(sql, params, opts) do
    {sql, _} = Dialect.render(sql, params)
    sql = hint(sql, opts[:settings] || [])
    c = conn(Keyword.get(opts, :conn, :read))
    timeout = Keyword.get(opts, :timeout, @timeout)

    case on_conn(c, opts, &run(&1, sql, opts[:query_id], timeout)) do
      {:ok, r} -> {:ok, result(r, opts[:format])}
      error -> normalize(error)
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp result(r, "JSONCompact") do
    rows = Enum.map(r.rows || [], fn row -> Enum.map(row, &plain/1) end)

    body = %{
      "meta" => Enum.map(r.columns || [], &%{"name" => &1, "type" => ""}),
      "data" => rows,
      "rows" => length(rows)
    }

    %Result{columns: r.columns, rows: Jason.encode_to_iodata!(body), num_rows: length(rows)}
  end

  defp result(r, _format),
    do: %Result{columns: r.columns, rows: r.rows || [], num_rows: r.num_rows}

  defp plain(%NaiveDateTime{} = t), do: NaiveDateTime.to_string(t)
  defp plain(%Date{} = d), do: Date.to_iso8601(d)
  defp plain(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp plain(nil), do: nil
  defp plain(v), do: v

  defp read_limits,
    do:
      ", query_timeout = #{Ket.Config.setting(:query_timeout_s)}, " <>
        "exec_mem_limit = #{Ket.Config.setting(:query_memory_max_bytes)}"

  # the SQL editor's env user: a connection of its own for the statement (the pools log in as Ket)
  defp on_conn(c, opts, fun) do
    if opts[:username] do
      user_opts =
        Keyword.merge(mysql_opts(c),
          username: opts[:username],
          password: opts[:password],
          database: opts[:database],
          pool_size: 1,
          after_connect: {__MODULE__, :session, ["SET time_zone = '+00:00'"]}
        )

      {:ok, pid} = MyXQL.start_link(user_opts)

      try do
        fun.(pid)
      after
        GenServer.stop(pid)
      end
    else
      fun.(c.sql)
    end
  end

  defp mysql_opts(%{mysql: opts}), do: opts

  defp mysql_opts(_c) do
    boot = Application.get_env(:ket, :boot, [])
    conn_opts(boot, boot[:doris_read_url] || boot[:doris_url] || "mysql://localhost")
  end

  defp run(conn, sql, id, timeout) when is_binary(id) do
    if Regex.match?(@trace_id, id) do
      DBConnection.run(conn, &traced(&1, sql, id, timeout), timeout: timeout + 5_000)
    else
      text(conn, sql, timeout)
    end
  end

  defp run(conn, sql, _id, timeout), do: text(conn, sql, timeout)

  defp traced(c, sql, id, timeout) do
    registered = register(id)

    try do
      with {:ok, _} <- text(c, "SET session_context = 'trace_id:#{id}'", timeout),
           do: text(c, sql, timeout)
    after
      # a stale trace id on the pooled session would let a later cancel(id) KILL an unrelated statement
      text(c, "SET session_context = ''", 5_000)
      if registered, do: Registry.unregister(@queries, id)
    end
  end

  defp register(id) do
    match?({:ok, _}, Registry.register(@queries, id, nil))
  rescue
    ArgumentError -> false
  end

  defp text(conn, sql, timeout),
    do: MyXQL.query(conn, sql, [], query_type: :text, timeout: timeout)

  # ClickHouse pool settings that have a Doris session variable, as a per-statement hint
  defp hint(sql, settings) do
    vars =
      for {k, v} <- settings, var = hint_var(k), is_integer(v), do: "#{var} = #{v}"

    if vars == [],
      do: sql,
      else:
        Regex.replace(
          ~r/\A(\s*)SELECT\b/i,
          sql,
          "\\1SELECT /*+ SET_VAR(#{Enum.join(vars, ", ")}) */",
          global: false
        )
  end

  defp hint_var(:max_execution_time), do: "query_timeout"
  defp hint_var(:max_memory_usage), do: "exec_mem_limit"
  defp hint_var(_), do: nil

  @impl true
  def query!(stmt, opts) do
    case query(stmt, opts) do
      {:ok, r} -> r
      {:error, e} when is_exception(e) -> raise e
      {:error, e} -> raise RuntimeError, "analytics query failed: #{inspect(e)}"
    end
  end

  # shortcut: the whole result is read, then chunked; exports page through `export/4` instead
  @impl true
  def stream(stmt, opts, fun) do
    format = Keyword.get(opts, :format, "JSONEachRow")

    with {:ok, %Result{columns: cols, rows: rows}} <- query(stmt, opts),
         {:ok, chunks} <- chunks(format, cols, rows) do
      {:ok, fun.(Stream.map(chunks, &%{data: &1, headers: []}))}
    end
  end

  defp chunks("JSONEachRow", cols, rows),
    do: {:ok, rows |> Stream.map(&Export.line(:jsonl, cols, &1)) |> Stream.chunk_every(1000)}

  defp chunks(csv, cols, rows) when csv in ["CSV", "CSVWithNames"] do
    head = if csv == "CSVWithNames", do: [Export.line(:csv, cols, cols)], else: []
    lines = Stream.map(rows, &Export.line(:csv, cols, &1))
    {:ok, Stream.chunk_every(Stream.concat(head, lines), 1000)}
  end

  defp chunks(format, _cols, _rows),
    do: {:error, %Error{kind: :failed, message: "format #{format} is not supported on doris"}}

  @impl true
  def estimate(stmt, opts) do
    {sql, params} = stmt
    sql = if opts[:raw], do: sql, else: Compat.rewrite(sql)

    with {:ok, %Result{rows: rows}} <-
           query({["EXPLAIN ", sql], params}, Keyword.put(opts, :raw, true)) do
      {:ok, %{rows: Enum.map(rows, fn [line | _] -> %{"plan" => line} end)}}
    end
  end

  # `prefix: true`: every running id this node registered that starts with `id`
  @impl true
  def cancel(id, opts) do
    ids =
      if opts[:prefix] do
        for {k, _pid} <- registered(), String.starts_with?(k, id), do: k
      else
        [id]
      end

    # the read pool: the write pool's 4 sessions hold 600 s transactions and would queue the KILL
    c = conn(Keyword.get(opts, :conn, :read))
    for k <- ids, Regex.match?(@trace_id, k), do: text(c.sql, "KILL QUERY '#{k}'", 5_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp registered do
    Registry.select(@queries, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
  rescue
    ArgumentError -> []
  end

  # Doris reports no scan progress over the MySQL protocol; the count of this node's running statements is known
  @impl true
  def progress(prefix, _opts) do
    case for({k, _} <- registered(), String.starts_with?(k, prefix), do: k) do
      [] -> %{}
      ids -> %{running: length(ids)}
    end
  end

  # ---- SQL editor (#197: per-env users, views and row policies) ----

  @impl true
  def editor_ensure(env, opts), do: Editor.ensure(env, opts)

  @impl true
  def editor_drop(env, opts), do: Editor.drop(env, opts)

  @impl true
  def editor_forget(env, opts), do: Editor.forget(env, opts)

  @impl true
  def scope_ensure(scope, opts), do: Scope.ensure(scope, opts)

  @impl true
  def scope_forget(scope, opts), do: Scope.forget(scope, opts)

  @impl true
  def scope_sweep(keep, opts), do: Scope.sweep(keep, opts)

  @impl true
  def scope_version, do: Scope.version()

  # isolation is the env's Doris user, its view database and the row policies, not the statement text
  @impl true
  def editor_check(_sql, _env_id), do: :ok

  @impl true
  def verify_columns(table, columns, _types, opts) do
    c = conn(Keyword.get(opts, :conn, :read))

    case text(c.sql, "DESCRIBE `#{table}`", @timeout) do
      {:ok, r} ->
        actual = for [name | _] <- r.rows, do: name

        # Stream Load and INSERT name their columns: the set matters, not the order (Doris keys come first)
        if Enum.sort(actual) == Enum.sort(columns), do: :ok, else: {:error, {columns, actual}}

      {:error, e} ->
        raise error(e)
    end
  end

  # names from `DESCRIBE`, types the logical (ClickHouse) ones of the schema spec, so DSR exports leave aggregate
  # states out on every backend
  @impl true
  def describe(table, opts) do
    types =
      case Schema.table(table |> to_string() |> String.split(".") |> List.last()) do
        nil -> %{}
        spec -> Map.new(spec.columns, &{&1.name, &1.type})
      end

    with {:ok, %Result{rows: rows}} <- query({"DESCRIBE #{table}", %{}}, opts),
         do: {:ok, for([name, type | _] <- rows, do: [name, Map.get(types, name, type)])}
  end

  # Doris backs up through its own BACKUP SNAPSHOT to a repository (11 §4.1), not through Ket
  @impl true
  def backup(_opts), do: {:ok, :none}

  # 26 §10.3: frontends and backends alive with their versions, tablets and disk use per backend
  # [verify] compaction score and load errors need the BE HTTP metrics and SHOW LOAD per database (not read yet)
  @impl true
  def health(opts) do
    opts = [conn: Keyword.get(opts, :conn, :read), raw: true]

    show = fn sql ->
      case query({sql, %{}}, opts) do
        {:ok, %Result{} = r} -> r
        _ -> %Result{}
      end
    end

    health_rows(show.("SHOW FRONTENDS"), show.("SHOW BACKENDS"))
  end

  @doc false
  # the metrics of `SHOW FRONTENDS` and `SHOW BACKENDS` results (pure: the goldens feed recorded rows)
  def health_rows(%Result{} = fe, %Result{} = be) do
    nodes = fn %Result{columns: cols, rows: rows}, role ->
      for row <- rows || [], is_list(row) do
        r = Map.new(Enum.zip(cols || [], row))

        {Map.get(r, "Host", ""),
         %{
           "role" => role,
           "host" => to_string(Map.get(r, "Host", "")),
           "version" => to_string(Map.get(r, "Version", ""))
         }, r}
      end
    end

    alive = &if(to_string(&1["Alive"]) == "true", do: 1, else: 0)

    fes =
      for {_h, labels, r} <- nodes.(fe, "frontend"),
          do: {"ket.analytics.node.alive", labels, alive.(r)}

    bes =
      for {host, labels, r} <- nodes.(be, "backend"),
          {name, value} <- [
            {"ket.analytics.node.alive", alive.(r)},
            {"ket.analytics.tablets", number(r["TabletNum"])},
            {"ket.analytics.disk.used_ratio", pct(r["MaxDiskUsedPct"] || r["UsedPct"])}
          ],
          value != nil do
        {name,
         if(name == "ket.analytics.node.alive", do: labels, else: %{"host" => to_string(host)}),
         value}
      end

    fes ++ bes
  end

  defp number(n) when is_number(n), do: n

  defp number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp number(_), do: nil

  defp pct(s) when is_binary(s),
    do: s |> String.trim_trailing("%") |> String.trim() |> number() |> ratio()

  defp pct(n), do: n |> number() |> ratio()

  defp ratio(nil), do: nil
  defp ratio(n), do: n / 100

  # Exports (`Ket.Pipelines.Export.Local`): `{:object, dest, path}` is written by Doris itself for a Parquet export
  # to S3/GCS (`INTO OUTFILE`, `{:ok, %{files: names}}`), else `{:error, :unsupported}` (Ket pages and uploads); a
  # local `path` gets the rows paged through Ket (`Ket.Analytics.Doris.Export.file/5`, ordered by `:order`)
  @impl true
  def export(
        {sql, params},
        {:object, %{kind: kind, format: :parquet} = dest, path},
        _format,
        opts
      )
      when kind in [:s3, :gcs] do
    url = String.trim_trailing(dest.url, "/") <> "/" <> Path.rootname(path)
    creds = %{key: dest.access_key_id, secret: dest.secret_access_key, region: dest.region}
    {rendered, _} = Dialect.render(sql, params)

    # rewritten before the OUTFILE clause is added: the rewrite drops a trailing `FORMAT …` (ClickHouse's)
    sql = Export.outfile_sql(Compat.rewrite(rendered), url, creds, dest.compression)
    opts = opts |> Keyword.put_new(:conn, :batch) |> Keyword.put(:raw, true)

    with {:ok, r} <- query({sql, %{}}, opts),
         do: {:ok, %{files: Export.files(r)}}
  end

  def export(_stmt, {:object, _dest, _path}, _format, _opts), do: {:error, :unsupported}

  def export(stmt, path, format, opts) do
    q = &query(&1, Keyword.put_new(opts, :conn, :batch))
    Export.file(q, stmt, path, format, Keyword.get(opts, :order, []))
  end

  # ---- errors ----

  @doc "The neutral error of a Doris (MySQL protocol) error."
  @spec error(term) :: Error.t() | term
  def error(%MyXQL.Error{mysql: mysql, message: m}),
    do: %Error{kind: kind(m), code: mysql && mysql.code, message: m}

  def error(other), do: other

  @doc false
  def kind(m) when is_binary(m) do
    cond do
      m =~ ~r/timeout|time limit|exceeded the query time/i -> :timeout
      m =~ ~r/MEM_LIMIT_EXCEEDED|memory limit|exceed memory/i -> :memory
      m =~ ~r/cancel(l)?ed|killed/i -> :cancelled
      m =~ ~r/invalid regex|regular expression|re2/i -> :bad_regex
      m =~ ~r/too many filtered rows|DATA_QUALITY_ERROR|Insert has filtered data/i -> :rejected
      true -> :failed
    end
  end

  def kind(_), do: :failed

  defp normalize({:error, %MyXQL.Error{} = e}), do: {:error, error(e)}
  defp normalize({:error, _} = e), do: e
end
