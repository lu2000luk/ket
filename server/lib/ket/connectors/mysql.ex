defmodule Ket.Connectors.MySQL do
  @moduledoc """
  The `mysql` connector (MySQL, MariaDB, PlanetScale, TiDB, Aurora MySQL; 03 §12.2): a MyXQL pool with unnamed
  prepared statements.

  Settings: `host`, `port` (3306), optional `database`, `tls` (`Ket.Connectors.Driver.tls/1`) and `flavor`
  (`mysql`, default, or `mariadb`: picks the statement-timeout variable). Credentials: `username`, `password`.

  `kind_op` `sql.query` (alias `query`), payload `{sql, params}` (`?` placeholders) -> `{columns, rows, rowCount,
  truncated, command, lastInsertId}` (`rows` are objects keyed by column name). Each call sets the session
  statement timeout (`max_execution_time` in ms on MySQL, `max_statement_time` in s on MariaDB; min of the
  connector's setting and the caller's remaining time) and runs in its own transaction: read access uses `START
  TRANSACTION READ ONLY` and always rolls back; a `read_only` connector also starts every session with `SET
  SESSION TRANSACTION READ ONLY`. SELECT / WITH results are read through a server-side cursor and cut at
  `max_rows` or 4 MiB (`truncated: true`). READ ONLY does not stop `SET GLOBAL`, `KILL`, `INTO OUTFILE`, `USE` or
  session `SET`s (which stay on the pooled connection): give `read_only` and model-query connectors a read-only
  database user.

  Params are JSON values (objects and arrays are sent as JSON text, `{"$base64": ...}` as bytes). Results:
  DECIMAL as a string, dates and times ISO 8601, JSON columns decoded, non-UTF-8 bytes as `{"$base64": ...}`.
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Driver
  alias Ket.Error

  @chunk 500
  # MySQL ER_QUERY_TIMEOUT, MariaDB ER_STATEMENT_TIMEOUT
  @timeouts [3024, 1969]
  # ER_CANT_EXECUTE_IN_READ_ONLY_TRANSACTION, ER_OPTION_PREVENTS_STATEMENT (--read-only server)
  @read_only [1792, 1290]

  @impl true
  def host(settings), do: settings["host"]

  @impl true
  def validate(settings, creds) do
    checks = [
      {is_nil(settings["database"]) or
         (is_binary(settings["database"]) and byte_size(settings["database"]) in 1..64),
       "settings.database must be a name of at most 64 bytes"},
      {settings["flavor"] in [nil, "mysql", "mariadb"],
       "settings.flavor must be mysql or mariadb"},
      {is_binary(creds["username"]) and creds["username"] != "",
       "credentials.username is required"},
      {is_nil(creds["password"]) or is_binary(creds["password"]),
       "credentials.password must be a string"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      {_, msg} -> {:error, msg}
      nil -> Driver.validate_target(settings, 3306)
    end
  end

  @impl true
  def start(cfg) do
    read_only =
      if cfg.mode == :read_only,
        do: [
          after_connect:
            {MyXQL, :query!, ["SET SESSION TRANSACTION READ ONLY", [], [query_type: :text]]}
        ],
        else: []

    opts =
      cfg
      |> opts()
      |> Keyword.merge(
        [pool_size: cfg.pool_size, backoff_min: 1_000, backoff_max: 30_000, idle_interval: 5_000] ++
          read_only
      )

    with {:ok, pid} <- MyXQL.start_link(opts),
         do: {:ok, %{pool: pid, flavor: Map.get(cfg.settings, "flavor", "mysql")}}
  end

  @impl true
  def stop(%{pool: pid}) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  defp opts(cfg) do
    s = cfg.settings
    tls = Driver.tls(cfg)

    [
      hostname: cfg.ip |> :inet.ntoa() |> to_string(),
      port: Map.get(s, "port", 3306),
      database: s["database"],
      username: cfg.credentials["username"],
      # "" rather than nil: a missing :password makes MyXQL read MYSQL_PWD from Ket's environment
      password: cfg.credentials["password"] || "",
      ssl: tls,
      socket_options: if(tuple_size(cfg.ip) == 8, do: [:inet6], else: []),
      prepare: :unnamed,
      connect_timeout: 5_000,
      handshake_timeout: 5_000,
      show_sensitive_data_on_connection_error: false
    ]
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
  end

  @impl true
  def ping(cfg, timeout) do
    opts =
      cfg
      |> opts()
      |> Keyword.merge(
        connect_timeout: timeout,
        handshake_timeout: timeout,
        disconnect_on_error_codes: []
      )

    # shortcut: MyXQL.Connection is internal API, used for the real connect error (a pool only reports "not
    # available"); pinned by mix.lock, replace if MyXQL grows a public one-shot connect
    task = Task.async(fn -> connect_and_ping(opts) end)

    case Task.yield(task, timeout * 2 + 1_000) || Task.shutdown(task) do
      {:ok, result} -> result
      _ -> {:error, "timeout"}
    end
  end

  defp connect_and_ping(opts) do
    case MyXQL.Connection.connect(opts) do
      {:ok, state} ->
        {result, state} =
          case MyXQL.Connection.ping(state) do
            {:ok, state} -> {:ok, state}
            {:disconnect, e, state} -> {{:error, Driver.reason(e)}, state}
          end

        MyXQL.Connection.disconnect(:ping_done, state)
        result

      {:error, e} ->
        {:error, Driver.reason(e)}
    end
  end

  @impl true
  def query(%{pool: pool, flavor: flavor}, op, payload, opts) do
    with {:ok, sql, params} <- Driver.sql_input(op, payload, kind: "mysql") do
      opts = Map.put(opts, :flavor, flavor)
      params = Enum.map(params, &param/1)
      DBConnection.run(pool, &session(&1, sql, params, opts), timeout: opts.timeout)
    end
  rescue
    e in DBConnection.ConnectionError -> {:error, {:connect, e.message}}
    e in ArgumentError -> {:error, Error.new(:invalid_input, Exception.message(e))}
  end

  defp param(%{"$base64" => b}) when is_binary(b) do
    case Base.decode64(b) do
      {:ok, bin} -> bin
      :error -> raise ArgumentError, "params: invalid $base64"
    end
  end

  defp param(v), do: v

  # one checked-out connection: timeout, transaction, statement, then rollback (read) or commit
  defp session(conn, sql, params, opts) do
    read? = opts.access == :read

    result =
      with :ok <- exec(conn, timeout_sql(opts)),
           :ok <-
             exec(conn, if(read?, do: "START TRANSACTION READ ONLY", else: "START TRANSACTION")) do
        statement(conn, sql, params, opts)
      end

    finish(conn, result, read?)
  end

  defp finish(conn, {:ok, _} = ok, false) do
    case exec(conn, "COMMIT") do
      :ok -> ok
      e -> e
    end
  end

  defp finish(conn, result, _read?) do
    _ = exec(conn, "ROLLBACK")
    result
  end

  defp timeout_sql(%{statement_timeout_ms: ms, flavor: "mariadb"}),
    do: "SET SESSION max_statement_time = #{Float.round(ms / 1000, 3)}"

  defp timeout_sql(%{statement_timeout_ms: ms}), do: "SET SESSION max_execution_time = #{ms}"

  defp exec(conn, sql) do
    case MyXQL.query(conn, sql, [], query_type: :text) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, error(e)}
    end
  end

  defp statement(conn, sql, params, opts) do
    if Driver.read_statement?(sql, ~w(select with)),
      do: stream(conn, sql, params, opts.max_rows),
      else: once(conn, sql, params, opts.max_rows)
  rescue
    e in MyXQL.Error -> {:error, error(e)}
  end

  defp once(conn, sql, params, max_rows) do
    case MyXQL.query(conn, sql, params, query_type: :binary_then_text) do
      {:ok, %MyXQL.Result{} = r} ->
        columns = r.columns || []
        {rows, truncated} = Driver.take_rows(r.rows || [], columns, max_rows)

        {:ok,
         reply(columns, rows, if(r.columns, do: length(rows), else: r.num_rows), truncated, sql)
         |> Map.put(:lastInsertId, if(r.last_insert_id not in [nil, 0], do: r.last_insert_id))}

      {:error, e} ->
        {:error, error(e)}
    end
  end

  defp stream(conn, sql, params, max_rows) do
    acc =
      conn
      |> MyXQL.stream(sql, params, max_rows: min(max_rows + 1, @chunk))
      |> Enum.reduce_while(%{columns: [], rows: [], n: 0, bytes: 0, truncated: false}, fn r,
                                                                                          acc ->
        acc = %{acc | columns: r.columns || acc.columns}
        take(r.rows || [], max_rows, acc)
      end)

    {:ok,
     reply(acc.columns, Enum.reverse(acc.rows), acc.n, acc.truncated, sql)
     |> Map.put(:lastInsertId, nil)}
  end

  defp take([], _max, acc), do: {:cont, acc}
  defp take(_rows, max, %{n: n} = acc) when n >= max, do: {:halt, %{acc | truncated: true}}

  defp take([row | rest], max, acc) do
    obj = acc.columns |> Enum.zip(Enum.map(row, &Driver.json/1)) |> Map.new()
    bytes = acc.bytes + Driver.size(obj)

    if bytes > Driver.max_bytes(),
      do: {:halt, %{acc | truncated: true}},
      else: take(rest, max, %{acc | rows: [obj | acc.rows], n: acc.n + 1, bytes: bytes})
  end

  defp reply(columns, rows, count, truncated, sql) do
    %{
      columns: columns,
      rows: rows,
      rowCount: count || 0,
      truncated: truncated,
      command: command(sql)
    }
  end

  defp command(sql) do
    sql
    |> String.trim_leading()
    |> String.split(~r/[^A-Za-z]/, parts: 2)
    |> hd()
    |> String.downcase()
  end

  defp error(%MyXQL.Error{mysql: %{code: code}}) when code in @timeouts,
    do: Error.new(:deadline_exceeded, "the statement timed out")

  defp error(%MyXQL.Error{mysql: %{code: code}, message: m}) when code in @read_only,
    do: Error.new(:forbidden, "read-only access: " <> m)

  defp error(%MyXQL.Error{mysql: %{code: code, name: name}, message: m}),
    do: Error.new(:connector_error, m, %{mysql_code: code, mysql_name: to_string(name)})

  defp error(%DBConnection.ConnectionError{} = e), do: {:connect, e.message}
  defp error(e) when is_exception(e), do: Error.new(:connector_error, Exception.message(e))
  defp error(e), do: Error.new(:connector_error, Driver.reason(e))
end
