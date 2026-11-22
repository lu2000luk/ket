defmodule Ket.Connectors.SQLite do
  @moduledoc """
  The `sqlite` connector (03 §12.2): a Turso / libSQL / sqld database over HTTP (`POST <url>/v2/pipeline`, the
  Hrana protocol, through `Ket.Egress`), or a local SQLite file.

  Settings: `url` (`https://<db>.turso.io`; `http://` for a sqld on the private network) or `path` (an absolute
  file path, only with `KET_CONNECTORS_ALLOW_LOCAL_FILES=true`: in Docker the path rarely exists, and a typo could
  open Ket's own files); `tls` (`ca_pem` for a private CA). Credentials: `auth_token` (Turso database token; use a
  read-only token for `read_only` connectors).

  `kind_op` `sql.query` (alias `query`), payload `{sql, params}` (`?` placeholders; params a list, or an object
  for `:name` placeholders over HTTP) -> `{columns, rows, rowCount, truncated, command, lastInsertId}`.

  Read-only enforcement: a local file runs every read with `PRAGMA query_only = ON` (the session refuses writes);
  over HTTP, reads must start with SELECT, WITH, EXPLAIN, VALUES or TABLE, hold one statement and (a WITH) no
  INSERT, REPLACE, UPDATE or DELETE after the CTE list (best effort: use a read-only token). Timeouts: the HTTP
  request (remote); a local query has no time limit (SQLite has no statement timeout and the call timeout cannot
  stop the running NIF), so a local SELECT / WITH / VALUES read is wrapped in `LIMIT max_rows + 1` to bound its
  rows. Values: integers as numbers, blobs as `{"$base64": ...}`; params `{"$base64": ...}` are blobs.
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Driver
  alias Ket.Error

  # the Hrana JSON reply of one statement; rows past max_rows / 4 MiB are cut after decoding
  @max_reply 32 * 1024 * 1024

  @impl true
  def host(settings) do
    case settings["url"] do
      url when is_binary(url) -> URI.parse(url).host
      _ -> nil
    end
  end

  @impl true
  def validate(settings, creds) do
    cond do
      not (is_nil(creds["auth_token"]) or is_binary(creds["auth_token"])) ->
        {:error, "credentials.auth_token must be a string"}

      is_binary(settings["url"]) and is_binary(settings["path"]) ->
        {:error, "settings take url or path, not both"}

      is_binary(settings["url"]) ->
        validate_url(settings)

      is_binary(settings["path"]) ->
        validate_path(settings["path"])

      true ->
        {:error,
         "settings.url (Turso / libSQL over HTTP) or settings.path (a local file) is required"}
    end
  end

  defp validate_url(settings) do
    case Ket.Egress.parse(settings["url"]) do
      {:ok, %URI{query: nil, fragment: nil, userinfo: nil}} ->
        Driver.validate_tls(settings["tls"])

      _ ->
        {:error, "settings.url must be an http(s) URL without query or credentials"}
    end
  end

  defp validate_path(path) do
    cond do
      not Ket.Connectors.allow_local_files?() ->
        {:error, "local SQLite files need KET_CONNECTORS_ALLOW_LOCAL_FILES=true"}

      Path.type(path) != :absolute or String.contains?(path, ["\0", "?"]) ->
        {:error, "settings.path must be an absolute file path"}

      true ->
        :ok
    end
  end

  @impl true
  def start(%{settings: %{"path" => path}} = cfg) when is_binary(path) do
    cond do
      not Ket.Connectors.allow_local_files?() ->
        {:error, "local SQLite files need KET_CONNECTORS_ALLOW_LOCAL_FILES=true"}

      # SQLite would create a missing file: a typo must not become a new empty database
      not File.regular?(path) ->
        {:error, "no such file: #{path}"}

      true ->
        with {:ok, pid} <-
               DBConnection.start_link(EctoLibSql,
                 database: path,
                 pool_size: cfg.pool_size,
                 backoff_min: 1_000,
                 backoff_max: 30_000
               ),
             do: {:ok, {:local, pid}}
    end
  end

  def start(cfg), do: {:ok, {:remote, cfg}}

  @impl true
  def stop({:local, pid}) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  def stop({:remote, _cfg}), do: :ok

  @impl true
  def ping(%{settings: %{"path" => _}} = cfg, timeout) do
    case start(%{cfg | pool_size: 1}) do
      {:ok, handle} ->
        opts = %{access: :read, timeout: timeout, max_rows: 1}
        result = query(handle, "sql.query", %{"sql" => "SELECT 1"}, opts)
        stop(handle)
        ping_result(result)

      {:error, msg} ->
        {:error, Driver.reason(msg)}
    end
  end

  def ping(cfg, timeout) do
    opts = %{access: :read, timeout: timeout, max_rows: 1}
    ping_result(query({:remote, cfg}, "sql.query", %{"sql" => "SELECT 1"}, opts))
  end

  defp ping_result({:ok, _}), do: :ok
  defp ping_result({:error, {:connect, m}}), do: {:error, m}
  defp ping_result({:error, %Error{message: m}}), do: {:error, m}

  @impl true
  def query(handle, op, payload, opts) do
    with {:ok, sql, params} <-
           Driver.sql_input(op, payload, kind: "sqlite", named: match?({:remote, _}, handle)) do
      run(handle, sql, params, opts)
    end
  end

  # --- local file -------------------------------------------------------------------------------------------------

  defp run({:local, pool}, sql, params, opts) do
    params = Enum.map(params, &local_param/1)

    DBConnection.run(pool, &local(&1, sql, params, opts), timeout: opts.timeout)
  rescue
    e in DBConnection.ConnectionError -> {:error, {:connect, e.message}}
  end

  defp run({:remote, cfg}, sql, params, opts) do
    if opts.access == :read and
         not Driver.read_statement?(sql, ~w(select with explain values table)),
       do:
         {:error,
          Error.new(
            :forbidden,
            "read access on sqlite over HTTP runs one SELECT, WITH, EXPLAIN, VALUES or TABLE statement"
          )},
       else: remote(cfg, sql, params, opts)
  end

  defp local(conn, sql, params, opts) do
    with :ok <- pragma(conn, if(opts.access == :read, do: 1, else: 0)) do
      case DBConnection.execute(
             conn,
             %EctoLibSql.Query{statement: limited(sql, opts.max_rows)},
             params
           ) do
        {:ok, _q, r} -> {:ok, local_reply(r, sql, opts.max_rows)}
        {:error, e} -> {:error, local_error(e)}
      end
    end
  end

  # the NIF collects every row before take_rows cuts: let SQLite stop at max_rows + 1 (also ends a recursive CTE)
  defp limited(sql, max_rows) do
    if Driver.read_statement?(sql, ~w(select with values)) do
      body = sql |> String.trim_trailing() |> String.trim_trailing(";")
      "SELECT * FROM (\n#{body}\n) LIMIT #{max_rows + 1}"
    else
      sql
    end
  end

  defp pragma(conn, on) do
    case DBConnection.execute(conn, %EctoLibSql.Query{statement: "PRAGMA query_only = #{on}"}, []) do
      {:ok, _q, _r} -> :ok
      {:error, e} -> {:error, local_error(e)}
    end
  end

  # shortcut: the libSQL NIF binds a binary as BLOB only when it is not valid UTF-8 (its {:blob, data} form needs
  # a list); bind through a cast if UTF-8 blobs matter
  defp local_param(%{"$base64" => b}) when is_binary(b) do
    case Base.decode64(b) do
      {:ok, bin} -> bin
      :error -> b
    end
  end

  defp local_param(v) when is_map(v) or is_list(v), do: Jason.encode!(v)
  defp local_param(v), do: v

  defp local_reply(r, sql, max_rows) do
    columns = r.columns || []
    {rows, truncated} = Driver.take_rows(r.rows || [], columns, max_rows)

    %{
      columns: columns,
      rows: rows,
      rowCount: if(columns == [], do: r.num_rows || 0, else: length(rows)),
      truncated: truncated,
      command: command(sql),
      lastInsertId: nil
    }
  end

  defp local_error(e) do
    m = Exception.message(e)

    if m =~ ~r/readonly|query_only|read-only/i,
      do: Error.new(:forbidden, "read-only access: " <> m),
      else: Error.new(:connector_error, m)
  end

  # --- Turso / libSQL over HTTP (Hrana v2 pipeline) -----------------------------------------------------------------

  defp remote(cfg, sql, params, opts) do
    stmt = %{sql: sql, want_rows: true}

    stmt =
      case params do
        l when is_list(l) -> Map.put(stmt, :args, Enum.map(l, &hrana/1))
        m -> Map.put(stmt, :named_args, Enum.map(m, fn {k, v} -> %{name: k, value: hrana(v)} end))
      end

    body = Jason.encode!(%{requests: [%{type: "execute", stmt: stmt}, %{type: "close"}]})

    headers =
      [{"content-type", "application/json"}] ++
        if(cfg.credentials["auth_token"],
          do: [{"authorization", "Bearer " <> cfg.credentials["auth_token"]}],
          else: []
        )

    url = String.trim_trailing(cfg.settings["url"], "/") <> "/v2/pipeline"

    egress = Driver.egress_opts(cfg, url, opts.timeout, @max_reply)

    case Ket.Egress.request("POST", url, headers, body, egress) do
      {:ok, %{status: 200, body: b}} when byte_size(b) >= @max_reply ->
        {:error, Error.new(:connector_error, "the reply is larger than 32 MiB; add a LIMIT")}

      {:ok, %{status: 200, body: b}} ->
        hrana_reply(b, sql, opts.max_rows)

      {:ok, %{status: status, body: b}} ->
        {:error,
         Error.new(:connector_error, "sqlite HTTP #{status}: #{String.slice(b, 0, 200)}", %{
           status: status
         })}

      {:error, reason} ->
        {:error, Driver.egress_error(reason)}
    end
  end

  defp hrana(nil), do: %{type: "null"}
  defp hrana(true), do: %{type: "integer", value: "1"}
  defp hrana(false), do: %{type: "integer", value: "0"}
  defp hrana(n) when is_integer(n), do: %{type: "integer", value: Integer.to_string(n)}
  defp hrana(f) when is_float(f), do: %{type: "float", value: f}
  defp hrana(s) when is_binary(s), do: %{type: "text", value: s}

  defp hrana(%{"$base64" => b}) when is_binary(b),
    do: %{type: "blob", base64: String.trim_trailing(b, "=")}

  defp hrana(v) when is_map(v) or is_list(v), do: %{type: "text", value: Jason.encode!(v)}

  defp hrana_reply(body, sql, max_rows) do
    case Jason.decode(body) do
      {:ok, %{"results" => [%{"type" => "ok", "response" => %{"result" => r}} | _]}} ->
        columns = Enum.map(r["cols"] || [], & &1["name"])
        {rows, truncated} = Driver.take_rows(r["rows"] || [], columns, max_rows, &value/1)

        {:ok,
         %{
           columns: columns,
           rows: rows,
           rowCount: if(columns == [], do: r["affected_row_count"] || 0, else: length(rows)),
           truncated: truncated,
           command: command(sql),
           lastInsertId: last_id(r["last_insert_rowid"])
         }}

      {:ok, %{"results" => [%{"type" => "error", "error" => e} | _]}} ->
        {:error, hrana_error(e)}

      _ ->
        {:error, Error.new(:connector_error, "not a Hrana pipeline reply")}
    end
  end

  defp hrana_error(%{"message" => m} = e) do
    if m =~ ~r/readonly|read-only|read only|query_only/i,
      do: Error.new(:forbidden, "read-only access: " <> m),
      else: Error.new(:connector_error, m, %{sqlite_code: e["code"]})
  end

  defp hrana_error(_e), do: Error.new(:connector_error, "sqlite error")

  defp value(%{"type" => "null"}), do: nil
  defp value(%{"type" => "integer", "value" => v}), do: String.to_integer(v)
  defp value(%{"type" => "float", "value" => v}), do: v
  defp value(%{"type" => "text", "value" => v}), do: v

  defp value(%{"type" => "blob", "base64" => b}),
    do: %{"$base64" => b |> Base.decode64!(padding: false) |> Base.encode64()}

  defp value(other), do: Driver.json(other)

  defp last_id(nil), do: nil
  defp last_id(s) when is_binary(s), do: String.to_integer(s)
  defp last_id(n), do: n

  defp command(sql) do
    sql
    |> String.trim_leading()
    |> String.split(~r/[^A-Za-z]/, parts: 2)
    |> hd()
    |> String.downcase()
  end
end
