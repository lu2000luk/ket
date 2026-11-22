defmodule Ket.Connectors.Postgres do
  @moduledoc """
  The `postgres` connector (03 §12.2; also AlloyDB, Supabase, Neon, CockroachDB through PgBouncer): a Postgrex pool
  with unnamed prepared statements (PgBouncer transaction pooling).

  Settings: `host`, `port` (5432), `database`, `tls` (`Ket.Connectors.Driver.tls/1`), optional `search_path` and
  `application_name` (default `ket`). Credentials: `username`, `password`.

  `kind_op` `sql.query` (alias `query`), payload `{sql, params}` -> `{columns, rows, rowCount, truncated, command}`
  (`rows` are objects keyed by column name). Each query runs in its own transaction with `SET LOCAL
  statement_timeout` (min of the connector's setting and the caller's remaining time). Read access adds `SET
  TRANSACTION READ ONLY` and always rolls back, so nothing a read query does persists (even session `SET`s); a
  `read_only` connector also starts every session with `default_transaction_read_only = on`. Rows are streamed and
  cut at `max_rows` or 4 MiB (`truncated: true`).

  Params are JSON values cast by the type Postgres infers for each placeholder: uuid, timestamp(tz), date, time and
  numeric from strings, floats from integers, bytea from `{"$base64": ...}`. Results: uuid as text, numeric as a
  string, times ISO 8601, bytea and other non-UTF-8 binaries as `{"$base64": ...}`.
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Driver
  alias Ket.Error

  @impl true
  def host(settings), do: settings["host"]

  @uuid 2950
  @uuid_array 2951
  @chunk 500
  @max_sql 1_048_576
  @max_params 1000

  @impl true
  def validate(settings, creds) do
    checks = [
      {database?(settings["database"]), "settings.database is required (at most 63 bytes)"},
      {is_binary(creds["username"]) and creds["username"] != "",
       "credentials.username is required"},
      {is_nil(creds["password"]) or is_binary(creds["password"]),
       "credentials.password must be a string"},
      {search_path?(settings["search_path"]),
       "settings.search_path must be schema names separated by commas"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      {_, msg} -> {:error, msg}
      nil -> Driver.validate_target(settings, 5432)
    end
  end

  defp database?(db), do: is_binary(db) and byte_size(db) in 1..63
  defp search_path?(nil), do: true
  defp search_path?(p), do: is_binary(p) and p =~ ~r/\A[A-Za-z0-9_$", ]{1,256}\z/

  @impl true
  def start(cfg) do
    cfg
    |> opts()
    |> Keyword.merge(
      pool_size: cfg.pool_size,
      backoff_min: 1_000,
      backoff_max: 30_000,
      idle_interval: 5_000
    )
    |> Postgrex.start_link()
  end

  @impl true
  def stop(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  defp opts(cfg) do
    s = cfg.settings
    ip = cfg.ip

    read_only = if cfg.mode == :read_only, do: [default_transaction_read_only: "on"], else: []
    search = if s["search_path"], do: [search_path: s["search_path"]], else: []

    [
      hostname: ip |> :inet.ntoa() |> to_string(),
      port: Map.get(s, "port", 5432),
      database: s["database"],
      username: cfg.credentials["username"],
      password: cfg.credentials["password"] || "",
      ssl: Driver.tls(cfg),
      socket_options: if(tuple_size(ip) == 8, do: [:inet6], else: []),
      prepare: :unnamed,
      parameters:
        [application_name: Map.get(s, "application_name", "ket")] ++ read_only ++ search,
      connect_timeout: 5_000,
      handshake_timeout: 5_000,
      show_sensitive_data_on_connection_error: false,
      types: Postgrex.DefaultTypes
    ]
  end

  @impl true
  def ping(cfg, timeout) do
    opts =
      cfg
      |> opts()
      |> Keyword.merge(connect_timeout: timeout, handshake_timeout: timeout, timeout: timeout)

    # shortcut: Postgrex.Protocol is internal API, used for the real connect error (a pool only reports "not
    # available"); pinned by mix.lock, replace if Postgrex grows a public one-shot connect
    case Postgrex.Protocol.connect(Postgrex.Utils.default_opts(opts)) do
      {:ok, state} ->
        Postgrex.Protocol.disconnect(DBConnection.ConnectionError.exception("ping done"), state)
        :ok

      {:error, e} ->
        {:error, Driver.reason(e)}
    end
  end

  @impl true
  def query(conn, op, payload, opts) when op in ["sql.query", "query"] do
    with {:ok, sql, params} <- input(payload) do
      run(conn, sql, params, opts)
    end
  end

  def query(_conn, op, _payload, _opts),
    do: {:error, Error.new(:invalid_input, "postgres connectors run sql.query, not #{op}")}

  defp input(%{"sql" => sql} = p) when is_binary(sql) and byte_size(sql) <= @max_sql do
    case Map.get(p, "params") || [] do
      params when is_list(params) and length(params) <= @max_params -> {:ok, sql, params}
      _ -> {:error, Error.new(:invalid_input, "params must be a list of at most #{@max_params}")}
    end
  end

  defp input(_),
    do: {:error, Error.new(:invalid_input, "sql.query needs sql (a string of at most 1 MiB)")}

  defp run(conn, sql, params, opts) do
    t0 = System.monotonic_time(:millisecond)

    case transact(conn, sql, params, opts) do
      {:error, %DBConnection.ConnectionError{} = e} ->
        {:error, connection_error(e, System.monotonic_time(:millisecond) - t0, opts.timeout)}

      other ->
        other
    end
  end

  # a queue drop or our own client timeout is load, not a lost connection: `{:busy, error}` lets the caller tell
  # (a dead database also only shows as queue drops, so `Ket.Connectors` decides by the pool's last success)
  defp connection_error(%{reason: :queue_timeout}, _elapsed, _timeout),
    do:
      {:busy,
       Error.new(:rate_limited, "connector busy: no pooled connection was free in time", %{
         reason: "connector_busy"
       })}

  defp connection_error(_e, elapsed, timeout) when elapsed >= timeout,
    do: {:busy, Error.new(:deadline_exceeded, "the query did not finish in time")}

  defp connection_error(e, _elapsed, _timeout), do: {:connect, e.message}

  defp transact(conn, sql, params, opts) do
    fun = &statement(&1, sql, params, opts)

    case Postgrex.transaction(conn, fun, timeout: opts.timeout) do
      {:ok, result} -> {:ok, result}
      {:error, {:done, result}} -> {:ok, result}
      {:error, {:failed, e}} -> {:error, error(e)}
      {:error, e} -> {:error, error(e)}
    end
  rescue
    e in DBConnection.ConnectionError ->
      {:error, e}

    e in DBConnection.EncodeError ->
      {:error, Error.new(:invalid_input, "params: " <> e.message)}

    e in [ArgumentError, Postgrex.QueryError] ->
      {:error, Error.new(:invalid_input, Exception.message(e))}
  end

  # inside the transaction: read access rolls back even on success, so nothing it did persists
  defp statement(c, sql, params, opts) do
    read? = opts.access == :read

    with :ok <- exec(c, if(read?, do: "SET TRANSACTION READ ONLY")),
         :ok <- exec(c, "SET LOCAL statement_timeout = #{opts.statement_timeout_ms}"),
         {:ok, q} <- Postgrex.prepare(c, "", sql),
         {:ok, params} <- coerce(q.param_oids || [], params),
         {:ok, result} <- safe_collect(c, q, params, opts.max_rows) do
      if read?, do: Postgrex.rollback(c, {:done, result}), else: result
    else
      {:error, e} -> Postgrex.rollback(c, {:failed, e})
    end
  end

  defp exec(_c, nil), do: :ok

  defp exec(c, sql) do
    case Postgrex.query(c, sql, []) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e}
    end
  end

  defp error(%Postgrex.Error{postgres: %{code: :query_canceled}}),
    do: Error.new(:deadline_exceeded, "the statement timed out")

  defp error(%Postgrex.Error{postgres: %{code: :read_only_sql_transaction, message: m}}),
    do: Error.new(:forbidden, "read-only access: " <> m)

  defp error(%Postgrex.Error{postgres: %{code: code, message: m}}),
    do: Error.new(:connector_error, m, %{pg_code: to_string(code)})

  defp error(%Error{} = e), do: e
  defp error(%DBConnection.ConnectionError{} = e), do: e
  defp error(e) when is_exception(e), do: Error.new(:connector_error, Exception.message(e))
  defp error(e), do: Error.new(:connector_error, Driver.reason(e))

  # --- params and results ----------------------------------------------------------------------------------------

  defp coerce(oids, params) when length(oids) != length(params),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "the statement takes #{length(oids)} params, got #{length(params)}"
       )}

  defp coerce(oids, params) do
    oids
    |> Enum.zip(params)
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {{oid, v}, i}, {:ok, acc} ->
      case cast(oid, v) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        :error -> {:halt, {:error, Error.new(:invalid_input, "param $#{i} has the wrong type")}}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end)
  end

  defp cast(_oid, nil), do: {:ok, nil}
  defp cast(@uuid, v) when is_binary(v), do: Ecto.UUID.dump(v)
  defp cast(@uuid_array, l) when is_list(l), do: cast_all(l, &cast(@uuid, &1))
  defp cast(1184, v) when is_binary(v), do: ok(DateTime.from_iso8601(v))
  defp cast(1114, v) when is_binary(v), do: ok(NaiveDateTime.from_iso8601(v))
  defp cast(1082, v) when is_binary(v), do: ok(Date.from_iso8601(v))
  defp cast(1083, v) when is_binary(v), do: ok(Time.from_iso8601(v))
  defp cast(1700, v) when is_integer(v), do: {:ok, Decimal.new(v)}
  defp cast(1700, v) when is_float(v), do: {:ok, Decimal.from_float(v)}

  defp cast(1700, v) when is_binary(v) do
    case Decimal.parse(v) do
      {d, ""} -> {:ok, d}
      _ -> :error
    end
  end

  defp cast(oid, v) when oid in [700, 701] and is_integer(v), do: {:ok, v / 1}
  defp cast(17, %{"$base64" => b}) when is_binary(b), do: Base.decode64(b)
  defp cast(_oid, v), do: {:ok, v}

  defp cast_all(l, fun) do
    Enum.reduce_while(l, {:ok, []}, fn v, {:ok, acc} ->
      case fun.(v) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end)
  end

  defp ok({:ok, v}), do: {:ok, v}
  defp ok({:ok, v, _offset}), do: {:ok, v}
  defp ok(_), do: :error

  # a statement error surfaces while the stream is read, as a raise
  defp safe_collect(c, q, params, max_rows) do
    collect(c, q, params, max_rows)
  rescue
    e in Postgrex.Error -> {:error, e}
  end

  defp collect(c, q, params, max_rows) do
    columns = q.columns || []
    decoders = Enum.map(q.result_oids || [], &decoder/1)
    acc = %{rows: [], n: 0, bytes: 0, truncated: false, command: nil, num_rows: 0}

    acc =
      c
      |> Postgrex.stream(q, params, max_rows: min(max_rows + 1, @chunk))
      |> Enum.reduce_while(acc, fn %Postgrex.Result{} = r, acc ->
        acc = %{acc | command: r.command, num_rows: acc.num_rows + (r.num_rows || 0)}
        take(r.rows || [], columns, decoders, max_rows, acc)
      end)

    {:ok,
     %{
       columns: columns,
       rows: Enum.reverse(acc.rows),
       rowCount: if(q.columns, do: acc.n, else: acc.num_rows),
       truncated: acc.truncated,
       command: if(acc.command in [nil, :stream], do: "select", else: to_string(acc.command))
     }}
  end

  defp take([], _columns, _decoders, _max, acc), do: {:cont, acc}

  defp take(_rows, _columns, _decoders, max, %{n: n} = acc) when n >= max,
    do: {:halt, %{acc | truncated: true}}

  defp take([row | rest], columns, decoders, max, acc) do
    obj =
      columns
      |> Enum.zip(Enum.zip_with(decoders, row, fn d, v -> d.(v) end))
      |> Map.new()

    bytes = acc.bytes + Driver.size(obj)

    if bytes > Driver.max_bytes(),
      do: {:halt, %{acc | truncated: true}},
      else:
        take(rest, columns, decoders, max, %{
          acc
          | rows: [obj | acc.rows],
            n: acc.n + 1,
            bytes: bytes
        })
  end

  defp decoder(@uuid), do: &uuid/1
  defp decoder(@uuid_array), do: &uuids/1
  defp decoder(_), do: &Driver.json/1

  defp uuid(nil), do: nil
  defp uuid(<<_::128>> = b), do: Ecto.UUID.load!(b)
  defp uuid(other), do: Driver.json(other)

  defp uuids(l) when is_list(l), do: Enum.map(l, &uuids/1)
  defp uuids(v), do: uuid(v)
end
