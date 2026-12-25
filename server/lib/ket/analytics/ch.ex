defmodule Ket.Analytics.CH do
  @moduledoc """
  The ClickHouse backend (11 §7.1): today's pools (`Ket.CH`), RowBinary writer, migrator
  (`Ket.Analytics.CH.Migrator`), MVs, dictionary, UDF and per-env editor users (`Ket.Analytics.CH.Editor`).
  Behaviour is unchanged from before `Ket.Analytics` (#191); only the call sites moved.

  ClickHouse errors become `%Ket.Analytics.Error{}`; their `kind` comes from the ClickHouse code (`kind/2`).
  """
  @behaviour Ket.Analytics.Backend

  alias Ket.Analytics.{Backend, Capabilities, Error, Result}
  alias Ket.Analytics.CH.{Editor, Migrator, Scope}

  # TIMEOUT_EXCEEDED, TOO_MANY_ROWS, TOO_MANY_BYTES, TOO_MANY_ROWS_OR_BYTES, MEMORY_LIMIT_EXCEEDED, QUERY_WAS_CANCELLED,
  # CANNOT_COMPILE_REGEXP
  @timeout 159
  @row_limits [158, 307, 396]
  @memory 241
  @cancelled 394
  @bad_regex 427
  # codes for data ClickHouse never accepts, whatever the retry (verified against 25.8 errorCodeToName):
  # CANNOT_PARSE_TEXT 6, CANNOT_PARSE_ESCAPE_SEQUENCE 25, CANNOT_PARSE_INPUT_ASSERTION_FAILED 27,
  # ATTEMPT_TO_READ_AFTER_EOF 32, CANNOT_READ_ALL_DATA 33, CANNOT_PARSE_DATE 38, CANNOT_PARSE_DATETIME 41,
  # TYPE_MISMATCH 53, ARGUMENT_OUT_OF_BOUND 69, CANNOT_CONVERT_TYPE 70, CANNOT_PARSE_NUMBER 72, INCORRECT_DATA 117,
  # TOO_LARGE_ARRAY_SIZE 128, TOO_LARGE_STRING_SIZE 131, TOO_DEEP_RECURSION 306, VALUE_IS_OUT_OF_RANGE 321,
  # CANNOT_INSERT_NULL 349, CANNOT_PARSE_UUID 376, DECIMAL_OVERFLOW 407, CANNOT_PARSE_BOOL 467,
  # TOO_MANY_PARTITIONS 565, CANNOT_PARSE_IPV6 676, UNKNOWN_ELEMENT_OF_ENUM 691
  @data_errors [6, 25, 27, 32, 33, 38, 41, 53, 69, 70, 72, 117, 128, 131, 306, 321, 349, 376] ++
                 [407, 467, 565, 676, 691]
  # options `Ket.Analytics` reads; the rest go to `Ch`
  @own [:conn, :columns, :types, :token, :prefix, :sync, :raw, :trusted, :mark, :write]

  @impl true
  def name, do: :clickhouse

  @impl true
  def configured?(boot), do: boot[:ch_url] != nil

  @impl true
  def child_specs(boot) do
    case boot[:ch_url] do
      nil ->
        []

      url ->
        Ket.CH.child_specs(Ket.CH.conn_opts(url),
          max_execution_time: Ket.Config.setting(:query_timeout_s),
          max_memory_usage: Ket.Config.setting(:query_memory_max_bytes)
        )
    end
  end

  @impl true
  def migrate(boot) do
    case boot[:ch_url] do
      nil -> []
      url -> migrate(url, boot[:ch_cluster], canon_fn: boot[:ch_canon_fn])
    end
  end

  @doc """
  Runs the migrations for the database named in `url`. The database may not exist yet, so the
  migrator connects to `default`.
  """
  @spec migrate(String.t(), String.t() | nil, keyword) :: [pos_integer]
  def migrate(url, cluster, extra) do
    opts = Ket.CH.conn_opts(url)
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

  @impl true
  def pending?(boot) do
    case boot[:ch_url] do
      nil -> false
      url -> pending_url?(url)
    end
  end

  # true when the database named in `url` has migrations to apply (or does not exist yet)
  defp pending_url?(url) do
    opts = Ket.CH.conn_opts(url)
    {:ok, conn} = Ch.start_link(Keyword.put(opts, :database, "default"))

    try do
      Migrator.pending(conn, database: opts[:database]) != []
    rescue
      _ -> true
    after
      GenServer.stop(conn)
    end
  end

  @impl true
  def pending_versions(boot) do
    case boot[:ch_url] do
      nil -> {:ok, []}
      url -> with_default_conn(url, &pending_or_all/2)
    end
  end

  # a fresh install lacks every version; anything else is a failure
  defp pending_or_all(conn, opts) do
    Migrator.pending(conn, database: opts[:database])
  rescue
    e in Ch.Error ->
      if missing_schema?(e), do: Migrator.versions(), else: reraise(e, __STACKTRACE__)
  end

  @doc "Whether `e` is UNKNOWN_TABLE (60) or UNKNOWN_DATABASE (81): a fresh install, not a connection failure."
  @spec missing_schema?(term) :: boolean
  def missing_schema?(%Ch.Error{code: code}), do: code in [60, 81]
  def missing_schema?(_), do: false

  @impl true
  def server_info(boot) do
    case boot[:ch_url] do
      nil ->
        {:error, "KET_CH_URL is not set"}

      url ->
        with_default_conn(url, fn conn, _opts ->
          %{rows: [[version, now]]} =
            Ch.query!(conn, "SELECT version(), toUnixTimestamp64Milli(now64(3))", [],
              timeout: 5_000
            )

          %{version: version, now: DateTime.from_unix!(now, :millisecond)}
        end)
    end
  end

  # the database may not exist yet: connect to `default`
  defp with_default_conn(url, fun) do
    opts = Ket.CH.conn_opts(url)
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

  @impl true
  def running?, do: Process.whereis(Ket.CH.Write) != nil

  @impl true
  def ping(conn, timeout) do
    case Ch.query(conn(conn), "SELECT 1", [], timeout: timeout) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e}
    end
  end

  @impl true
  def capabilities,
    do: %Capabilities{
      name: :clickhouse,
      cluster: Application.get_env(:ket, :boot, [])[:ch_cluster] != nil,
      native_ttl: true,
      insert_dedup: :token,
      rollups: :mv,
      uniq_state: :sketch,
      delete_predicate: :any,
      update: :mutation,
      physical_purge: :mask,
      fold: :native,
      canon: :udf,
      editor_isolation: :db_users,
      server_export: [:s3, :azure, :url, :file],
      sample: :sample_clause,
      async_query: true,
      body_input: true
    }

  @impl true
  def dialect, do: Ket.Analytics.Dialect.CH

  @impl true
  def database(boot) do
    case boot[:ch_url] && URI.parse(boot[:ch_url]).path do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end

  @doc "The connection for a pool atom (`:read`, `:write`, `:batch`); anything else is already a connection."
  @spec conn(term) :: term
  def conn(pool) when pool in [:read, :write, :batch], do: Ket.CH.pool(pool)
  def conn(conn), do: conn

  # ---- writes ----

  @impl true
  def encode(rows, types), do: Ch.RowBinary.encode_rows(rows, types)

  # RowBinary writes a UUID as two little-endian halves; every table's first column is env_id
  @impl true
  def row_env(<<hi::64-little, lo::64-little, _::binary>>), do: <<hi::64, lo::64>>

  @impl true
  def insert(table, rows, opts),
    do: insert_encoded(table, encode(rows, Keyword.fetch!(opts, :types)), opts)

  @impl true
  def insert_encoded(table, data, opts) do
    settings =
      case opts[:token] do
        nil -> Keyword.get(opts, :settings, [])
        token -> Keyword.get(opts, :settings, []) ++ [insert_deduplication_token: token]
      end

    table
    |> to_string()
    |> Ket.CH.insert_rowbinary(Keyword.fetch!(opts, :columns), data,
      conn: conn(Keyword.get(opts, :conn, :write)),
      settings: settings
    )
    |> normalize()
  end

  @impl true
  def insert_select(table, {sql, params}, opts) do
    cols = if c = opts[:columns], do: ["(", Enum.join(c, ", "), ") "], else: []

    ok(
      query({["INSERT INTO ", to_string(table), " ", cols, sql], params}, with_conn(opts, :write))
    )
  end

  # lightweight delete, waited for: the rows are invisible when it returns
  @impl true
  def delete(table, {where, params}, opts) do
    opts = with_settings(with_conn(opts, :write), lightweight_deletes_sync: 2)
    ok(query({["DELETE FROM ", to_string(table), " WHERE ", where], params}, opts))
  end

  # a mutation, waited for on every replica
  @impl true
  def update(table, set, {where, params}, opts) do
    opts = with_settings(with_conn(opts, :write), mutations_sync: 2)
    sql = ["ALTER TABLE ", to_string(table), " UPDATE ", set, " WHERE ", where]
    ok(query({sql, params}, opts))
  end

  @impl true
  def purge_physical(table, opts) do
    sql = ["ALTER TABLE ", to_string(table), " APPLY DELETED MASK"]
    ok(query({sql, %{}}, with_settings(with_conn(opts, :write), mutations_sync: 2)))
  end

  # ---- reads ----

  @impl true
  def query({sql, params}, opts) do
    case Ch.query(conn(Keyword.get(opts, :conn, :read)), sql, params, Keyword.drop(opts, @own)) do
      {:ok, r} -> {:ok, result(r)}
      error -> normalize(error)
    end
  end

  @impl true
  def query!({sql, params}, opts) do
    result(
      Ch.query!(conn(Keyword.get(opts, :conn, :read)), sql, params, Keyword.drop(opts, @own))
    )
  rescue
    e in Ch.Error -> reraise error(e), __STACKTRACE__
  end

  # `fun` gets the chunks (`data`: one body part) inside one checked-out connection; it runs to completion first
  @impl true
  def stream({sql, params}, opts, fun) do
    ch_opts = Keyword.drop(opts, @own)

    DBConnection.run(
      conn(Keyword.get(opts, :conn, :read)),
      fn c -> fun.(Ch.stream(c, sql, params, ch_opts)) end,
      timeout: Keyword.get(opts, :timeout, 15_000)
    )
    # a sink that caught the stream's raise (`Ket.Storage.put/2`) returns the driver error: make it neutral
    |> case do
      {:error, %Ch.Error{} = e} -> {:ok, {:error, error(e)}}
      value -> {:ok, value}
    end
  rescue
    e in Ch.Error -> {:error, error(e)}
  end

  @impl true
  def estimate({sql, params}, opts) do
    with {:ok, %Result{columns: cols, rows: rows}} <-
           query({["EXPLAIN ESTIMATE ", sql], params}, opts) do
      {:ok, %{rows: Enum.map(rows, &Map.new(Enum.zip(cols, &1)))}}
    end
  end

  # `prefix: true` kills every statement whose id starts with `id`; `sync: true` waits for it
  @impl true
  def cancel(id, opts) do
    where =
      if opts[:prefix], do: "startsWith(query_id, {p:String})", else: "query_id = {p:String}"

    mode = if opts[:sync], do: "SYNC", else: "ASYNC"
    ch_opts = Keyword.take(opts, [:timeout])

    Ch.query(
      conn(Keyword.get(opts, :conn, :write)),
      "KILL QUERY WHERE #{where} #{mode}",
      %{"p" => id},
      ch_opts
    )

    :ok
  catch
    :exit, _ -> :ok
  end

  @impl true
  def progress(prefix, opts) do
    sql = """
    SELECT sum(read_rows), sum(total_rows_approx), max(elapsed) FROM system.processes
    WHERE startsWith(query_id, {p:String})
    """

    case Ch.query(conn(Keyword.get(opts, :conn, :read)), sql, %{"p" => prefix}) do
      {:ok, %{rows: [[read, total, elapsed]]}} ->
        %{
          read_rows: read,
          total_rows_approx: total,
          fraction: if(total > 0, do: Float.round(min(read / total, 1.0), 4)),
          ch_elapsed_s: elapsed
        }

      _ ->
        %{}
    end
  catch
    :exit, _ -> %{}
  end

  # ClickHouse writes exports to the destination itself (`Ket.Pipelines.Export`), never to a local file
  @impl true
  def export(_stmt, _path, _format, _opts), do: {:error, :unsupported}

  # `properties` is described as `JSON(...)` but sent as `String`
  @impl true
  def verify_columns(table, columns, types, opts),
    do: Backend.verify_described(describe(table, opts), columns, types)

  @impl true
  def describe(table, opts) do
    with {:ok, %Result{rows: rows}} <- query({"DESCRIBE TABLE #{table}", %{}}, opts),
         do: {:ok, for([name, type | _] <- rows, do: [name, type])}
  end

  # ClickHouse is backed up by its own BACKUP (the ch_maint routine of 01 §10.3), not by Ket
  @impl true
  def backup(_opts), do: {:ok, :none}

  @system_metrics %{
    "Query" => {"ket.analytics.queries.running", %{}},
    "Merge" => {"ket.analytics.merges.running", %{}},
    "MemoryTracking" => {"ket.analytics.memory", %{}},
    "TCPConnection" => {"ket.analytics.connections", %{"protocol" => "tcp"}},
    "HTTPConnection" => {"ket.analytics.connections", %{"protocol" => "http"}}
  }
  @async_metrics %{
    "Uptime" => "ket.analytics.uptime",
    "MaxPartCountForPartition" => "ket.analytics.parts.max_per_partition",
    "ReplicasMaxQueueSize" => "ket.analytics.replication_queue.max"
  }

  @impl true
  def health(opts) do
    db = opts[:database] || database(Application.get_env(:ket, :boot, []))
    opts = [conn: Keyword.get(opts, :conn, :read)]
    names = @system_metrics |> Map.keys() |> Enum.map_join(", ", &"'#{&1}'")
    async = @async_metrics |> Map.keys() |> Enum.map_join(", ", &"'#{&1}'")

    system =
      for [m, v] <-
            health_rows(
              "SELECT metric, value FROM system.metrics WHERE metric IN (#{names})",
              %{},
              opts
            ),
          {name, labels} = @system_metrics[m],
          do: {name, labels, v}

    async =
      for [m, v] <-
            health_rows(
              "SELECT metric, value FROM system.asynchronous_metrics WHERE metric IN (#{async})",
              %{},
              opts
            ),
          do: {@async_metrics[m], %{}, v}

    parts =
      for [table, n] <-
            health_rows(
              "SELECT table, count() AS n FROM system.parts WHERE active AND database = {db:String} " <>
                "GROUP BY table ORDER BY n DESC, table LIMIT 20",
              %{"db" => db},
              opts
            ),
          do: {"ket.analytics.parts", %{"table" => table}, n}

    queue =
      for [n] <-
            health_rows(
              "SELECT count() FROM system.replication_queue WHERE database = {db:String}",
              %{"db" => db},
              opts
            ),
          do: {"ket.analytics.replication_queue", %{}, n}

    system ++ async ++ parts ++ queue
  end

  defp health_rows(sql, params, opts) do
    case query({sql, params}, opts) do
      {:ok, %Result{rows: rows}} when is_list(rows) -> rows
      _ -> []
    end
  end

  # ---- SQL editor ----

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

  # isolation is the env's ClickHouse user and row policies, not the statement text
  @impl true
  def editor_check(_sql, _env_id), do: :ok

  # ---- errors ----

  @doc "The neutral error of a ClickHouse error."
  @spec error(Exception.t()) :: Error.t()
  def error(%Ch.Error{code: code, message: m}),
    do: %Error{kind: kind(code, m), code: code, message: m}

  @doc false
  def kind(@timeout, _), do: :timeout
  def kind(code, _) when code in @row_limits, do: :row_limit
  def kind(@memory, _), do: :memory
  def kind(@cancelled, _), do: :cancelled
  def kind(@bad_regex, _), do: :bad_regex
  def kind(252, m) when is_binary(m), do: if(m =~ "partitions", do: :rejected, else: :failed)
  def kind(code, _) when code in @data_errors, do: :rejected
  def kind(_, _), do: :failed

  defp normalize({:error, %Ch.Error{} = e}), do: {:error, error(e)}
  defp normalize(other), do: other

  defp ok({:ok, _}), do: :ok
  defp ok(error), do: error

  defp with_conn(opts, default), do: Keyword.put_new(opts, :conn, default)

  defp with_settings(opts, extra),
    do: Keyword.update(opts, :settings, extra, &Keyword.merge(extra, &1))

  defp result(r) do
    %Result{columns: r.columns, rows: r.rows, num_rows: r.num_rows, meta: summary(r.headers)}
  end

  defp summary(headers) do
    with {_, json} <- List.keyfind(headers || [], "x-clickhouse-summary", 0),
         {:ok, %{} = m} <- Jason.decode(json) do
      %{rows_read: to_int(m["read_rows"]), bytes_read: to_int(m["read_bytes"])}
      |> then(
        &if(m["result_rows"], do: Map.put(&1, :result_rows, to_int(m["result_rows"])), else: &1)
      )
    else
      _ -> %{}
    end
  end

  defp to_int(v) when is_binary(v), do: String.to_integer(v)
  defp to_int(v) when is_integer(v), do: v
  defp to_int(_), do: nil
end
