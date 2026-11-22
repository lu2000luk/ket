defmodule Ket.Connectors.ClickHouse do
  @moduledoc """
  The `clickhouse` connector (the customer's own ClickHouse, not Ket's; also ClickHouse Cloud; 03 §12.2): a `Ch`
  pool over the HTTP interface.

  Settings: `host`, `port` (8123, or 8443 with TLS), `database` (default `default`), `tls` (`disable` for plain
  HTTP; the default follows `Ket.Connectors.Driver.tls/1`). Credentials: `username` (default `default`),
  `password`.

  `kind_op` `sql.query` (alias `query`), payload `{sql, params}` -> `{columns, rows, rowCount, truncated,
  command}`. Params use ClickHouse placeholders: a list for `{$0:Type}`, `{$1:Type}`, ... or an object for
  `{name:Type}`. Every query carries `max_execution_time` (the statement timeout, whole seconds, at least 1);
  read access adds `readonly=1` (sent last, so the other settings still apply). Every read-access statement and
  SELECT, WITH, SHOW, DESCRIBE, EXPLAIN and EXISTS results are streamed as `JSONCompactEachRowWithNamesAndTypes` and cut at `max_rows` or
  4 MiB, also a single unfinished row (`truncated: true`; the connection is closed to stop the server). Values are ClickHouse's JSON: 64-bit
  integers and decimals as ClickHouse writes them (`output_format_json_quote_64bit_integers` of the server or
  user profile decides whether 64-bit integers are quoted), dates as strings. Other statements
  (INSERT, DDL; write access) report `rowCount` from the written rows.
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Driver
  alias Ket.Error

  @format "JSONCompactEachRowWithNamesAndTypes"
  # TIMEOUT_EXCEEDED, TOO_SLOW
  @timeouts [159, 160]
  # READONLY
  @read_only [164]
  @auth [192, 193, 194, 516]

  @impl true
  def host(settings), do: settings["host"]

  @impl true
  def validate(settings, creds) do
    db = settings["database"]

    checks = [
      {is_nil(db) or (is_binary(db) and db =~ ~r/\A[A-Za-z0-9_\-]{1,128}\z/),
       "settings.database must be a database name"},
      {Enum.all?(["username", "password"], &(is_nil(creds[&1]) or is_binary(creds[&1]))),
       "credentials.username and credentials.password must be strings"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      {_, msg} -> {:error, msg}
      nil -> Driver.validate_target(settings, 8123)
    end
  end

  @impl true
  def start(cfg) do
    cfg
    |> opts()
    |> Keyword.merge(pool_size: cfg.pool_size, backoff_min: 1_000, backoff_max: 30_000)
    |> Ch.start_link()
  end

  @impl true
  def stop(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  # shortcut: Ch connects to (and sends Host:) the pinned IP; SNI and the certificate check use the real host via
  # transport_opts. A proxy that routes on the Host header needs a Ch option for a separate address.
  defp opts(cfg) do
    s = cfg.settings
    tls = Driver.tls(cfg)

    [
      scheme: if(tls, do: "https", else: "http"),
      hostname: cfg.ip |> :inet.ntoa() |> to_string(),
      port: Map.get(s, "port", if(tls, do: 8443, else: 8123)),
      database: s["database"] || "default",
      username: cfg.credentials["username"] || "default",
      password: cfg.credentials["password"] || "",
      transport_opts:
        if(tls, do: tls, else: []) ++ if(tuple_size(cfg.ip) == 8, do: [:inet6], else: []),
      timeout: 15_000,
      show_sensitive_data_on_connection_error: false
    ]
  end

  @impl true
  def ping(cfg, timeout) do
    task = Task.async(fn -> connect_and_ping(Keyword.put(opts(cfg), :timeout, timeout)) end)

    case Task.yield(task, timeout * 2 + 1_000) || Task.shutdown(task) do
      {:ok, result} -> result
      _ -> {:error, "timeout"}
    end
  end

  # shortcut: Ch.Connection is Ch's DBConnection module (its connect runs `select 1, version()`), used for the real
  # connect error; pinned by mix.lock
  defp connect_and_ping(opts) do
    case Ch.Connection.connect(opts) do
      {:ok, conn} ->
        Ch.Connection.disconnect(:ping_done, conn)
        :ok

      {:error, e} ->
        {:error, Driver.reason(e)}
    end
  end

  @impl true
  def query(pool, op, payload, opts) do
    with {:ok, sql, params} <- Driver.sql_input(op, payload, kind: "clickhouse", named: true) do
      settings =
        [max_execution_time: max(div(opts.statement_timeout_ms + 999, 1000), 1)] ++
          if(opts.access == :read, do: [readonly: 1], else: [])

      qopts = [settings: settings, timeout: opts.timeout]

      # readonly=1 already refuses writes, and only the stream caps the bytes read
      if opts.access == :read or
           Driver.read_statement?(sql, ~w(select with show describe desc explain exists)),
         do: stream(pool, sql, params, qopts, opts),
         else: once(pool, sql, params, qopts)
    end
  rescue
    e in Ch.Error -> {:error, error(e)}
    e in DBConnection.ConnectionError -> {:error, {:connect, e.message}}
    e in [Mint.TransportError, Mint.HTTPError] -> {:error, error(e)}
    e in ArgumentError -> {:error, Error.new(:invalid_input, Exception.message(e))}
  end

  defp once(pool, sql, params, qopts) do
    case Ch.query(pool, sql, params, qopts) do
      {:ok, %Ch.Result{} = r} ->
        {:ok,
         %{
           columns: [],
           rows: [],
           rowCount: written(r) || r.num_rows || 0,
           truncated: false,
           command: to_string(r.command || command(sql))
         }}

      {:error, e} ->
        {:error, error(e)}
    end
  end

  defp written(%Ch.Result{headers: headers}) when is_list(headers) do
    with {_, summary} <- List.keyfind(headers, "x-clickhouse-summary", 0),
         {:ok, %{"written_rows" => w}} <- Jason.decode(summary),
         {n, ""} <- Integer.parse(to_string(w)) do
      if n > 0, do: n
    else
      _ -> nil
    end
  end

  defp written(_r), do: nil

  defp stream(pool, sql, params, qopts, opts) do
    qopts = Keyword.put(qopts, :format, @format)
    acc0 = %{buffer: "", header: [], columns: nil, rows: [], n: 0, bytes: 0, truncated: false}

    acc =
      DBConnection.run(
        pool,
        fn conn ->
          conn
          |> Ch.stream(sql, params, qopts)
          |> Enum.reduce_while(acc0, fn %Ch.Result{data: data}, acc ->
            chunk(IO.iodata_to_binary(data || []), opts.max_rows, acc)
          end)
        end,
        timeout: opts.timeout
      )

    case finish(acc, opts.max_rows) do
      {:error, e} ->
        {:error, e}

      acc ->
        {:ok,
         %{
           columns: acc.columns || [],
           rows: Enum.reverse(acc.rows),
           rowCount: acc.n,
           truncated: acc.truncated,
           command: command(sql)
         }}
    end
  end

  # the last line has no newline when the stream ended
  defp finish({:error, _} = e, _max), do: e
  defp finish(%{truncated: true} = acc, _max), do: acc
  defp finish(%{buffer: ""} = acc, _max), do: acc
  defp finish(acc, max), do: line(acc.buffer, max, %{acc | buffer: ""})

  defp chunk(data, max, acc) do
    [last | lines] = (acc.buffer <> data) |> String.split("\n") |> Enum.reverse()

    lines
    |> Enum.reverse()
    |> Enum.reduce_while(%{acc | buffer: last}, fn l, acc ->
      case line(l, max, acc) do
        {:error, _} = e -> {:halt, {:halt, e}}
        %{truncated: true} = acc -> {:halt, {:halt, acc}}
        acc -> {:cont, acc}
      end
    end)
    |> case do
      {:halt, result} ->
        {:halt, result}

      # an unfinished row past the cap would be dropped by the 4 MiB rule anyway
      acc ->
        if byte_size(acc.buffer) > Driver.max_bytes(),
          do: {:halt, %{acc | truncated: true}},
          else: {:cont, acc}
    end
  end

  defp line("", _max, acc), do: acc

  defp line(l, max, acc) do
    case Jason.decode(l) do
      {:ok, values} when is_list(values) and is_nil(acc.columns) and acc.header == [] ->
        %{acc | header: [values]}

      {:ok, _types} when is_nil(acc.columns) ->
        %{acc | columns: hd(acc.header)}

      {:ok, _row} when acc.n >= max ->
        %{acc | truncated: true}

      {:ok, row} when is_list(row) ->
        obj = acc.columns |> Enum.zip(row) |> Map.new()
        bytes = acc.bytes + Driver.size(obj)

        if bytes > Driver.max_bytes(),
          do: %{acc | truncated: true},
          else: %{acc | rows: [obj | acc.rows], n: acc.n + 1, bytes: bytes}

      _ ->
        # an exception after the 200 header arrives as text in the body
        {:error, error(%Ch.Error{code: exception_code(l), message: String.slice(l, 0, 1000)})}
    end
  end

  defp exception_code(l) do
    case Regex.run(~r/Code: (\d+)/, l) do
      [_, code] -> String.to_integer(code)
      _ -> nil
    end
  end

  defp command(sql) do
    sql
    |> String.trim_leading()
    |> String.split(~r/[^A-Za-z]/, parts: 2)
    |> hd()
    |> String.downcase()
  end

  defp error(%Ch.Error{code: code}) when code in @timeouts,
    do: Error.new(:deadline_exceeded, "the query exceeded its time limit")

  defp error(%Ch.Error{code: code, message: m}) when code in @read_only,
    do: Error.new(:forbidden, "read-only access: " <> first_line(m))

  defp error(%Ch.Error{code: code, message: m}) when code in @auth,
    do: Error.new(:forbidden, "clickhouse: " <> first_line(m), %{ch_code: code})

  defp error(%Ch.Error{code: code, message: m}),
    do: Error.new(:connector_error, first_line(m), %{ch_code: code})

  defp error(%DBConnection.ConnectionError{} = e), do: {:connect, e.message}

  defp error(%{__exception__: true, reason: :timeout}),
    do: Error.new(:deadline_exceeded, "clickhouse did not answer in time")

  defp error(e) when is_exception(e), do: {:connect, Exception.message(e)}
  defp error(e), do: Error.new(:connector_error, Driver.reason(e))

  defp first_line(m),
    do: m |> to_string() |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 1000)
end
