defmodule Ket.Test.FakeS3 do
  @moduledoc """
  An in-memory S3 for tests (13 §6, roadmap #252), Bandit on port 0, path-style only. Modes:

    * `:plain`: PutObject, multipart (parts ≥ `min_part` but the last), GetObject with `Range`, HeadObject,
      ListObjectsV2 (delimiter `/`), DeleteObject, AbortMultipartUpload;
    * `:r2`: also refuses a completion whose parts (but the last) differ in size, as R2 does;
    * `:hf`: the Hugging Face gateway quirks: refuses `aws-chunked` bodies and trailing checksums, answers a
      GetObject with 302 to a "CDN" on another host (`127.0.0.1` when the client used `localhost`) that refuses
      any `Authorization` header.

  `start/1` returns `%{server, port, endpoint, cdn}`; the store is an Agent. `fail/4` makes the next `n` calls of
  an operation answer `status` (with `Retry-After: 0` for 429/503). `log/1` lists `{op, details}` in order.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @doc """
  Starts a fake. Opts: `mode`, `buckets` (default `[\"ket\"]`), `min_part` (default 5 MiB), `key`; to serve other containers
  (scripts/backup-drill) `ip`, `port` and `cdn_host`, the other name this server is reachable by.
  """
  def start(opts \\ []) do
    {:ok, agent} =
      Agent.start(fn ->
        %{
          mode: opts[:mode] || :plain,
          buckets: MapSet.new(opts[:buckets] || ["ket"]),
          min_part: opts[:min_part] || 5 * 1_048_576,
          key: opts[:key] || "AKTEST",
          cdn_host: opts[:cdn_host],
          objects: %{},
          uploads: %{},
          fails: %{},
          log: []
        }
      end)

    {:ok, bandit} =
      Bandit.start_link(
        plug: {__MODULE__, agent},
        port: opts[:port] || 0,
        ip: opts[:ip] || :loopback,
        startup_log: false
      )

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    %{
      server: %{agent: agent, bandit: bandit},
      agent: agent,
      port: port,
      endpoint: "http://localhost:#{port}",
      cdn: "http://127.0.0.1:#{port}"
    }
  end

  @doc "Stops a fake."
  def stop(%{agent: agent, server: %{bandit: bandit}}) do
    if Process.alive?(bandit), do: Supervisor.stop(bandit)
    if Process.alive?(agent), do: Agent.stop(agent)
    :ok
  end

  @doc "The next `n` calls of `op` (`:put_object`, `:upload_part`, `:complete`, `:get_object`, …) answer `status`."
  def fail(%{agent: a}, op, n, status), do: Agent.update(a, &put_in(&1.fails[op], {n, status}))

  @doc "From now on GetObject ignores `Range` and answers 200 with the whole object."
  def ignore_range(%{agent: a}), do: Agent.update(a, &Map.put(&1, :ignore_range, true))

  @doc "The requests seen, oldest first: `{op, map}`."
  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))

  @doc "The stored objects: key (with bucket) → binary."
  def objects(%{agent: a}), do: Agent.get(a, & &1.objects)

  @doc "Open multipart uploads."
  def uploads(%{agent: a}), do: Agent.get(a, & &1.uploads)

  @doc "Puts an object directly."
  def put(%{agent: a}, bucket, key, data),
    do: Agent.update(a, &put_in(&1.objects["#{bucket}/#{key}"], data))

  # --- plug -------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(conn, agent) do
    conn = fetch_query_params(conn)
    {:ok, body, conn} = read_all(conn, [])
    conn = assign(conn, :body, body)
    st = Agent.get(agent, & &1)

    case conn.path_info do
      ["_cdn", bucket | key] -> cdn(conn, agent, bucket, Enum.join(key, "/"))
      [bucket | key] -> s3(conn, agent, st, bucket, Enum.join(key, "/"))
      [] -> error(conn, 400, "InvalidRequest")
    end
  end

  defp read_all(conn, acc) do
    case read_body(conn, length: 8_000_000) do
      {:ok, d, conn} -> {:ok, IO.iodata_to_binary([acc, d]), conn}
      {:more, d, conn} -> read_all(conn, [acc, d])
    end
  end

  defp s3(conn, agent, st, bucket, key) do
    op = op(conn, key)

    log(agent, op, %{
      host: conn.host,
      headers: Map.new(conn.req_headers),
      query: conn.query_params
    })

    injected = take_failure(agent, op)

    cond do
      not authorized?(conn, st) -> error(conn, 403, "SignatureDoesNotMatch")
      st.mode == :hf and chunked?(conn) -> error(conn, 400, "NotImplemented")
      injected != nil -> injected(conn, injected)
      not MapSet.member?(st.buckets, bucket) -> error(conn, 404, "NoSuchBucket")
      true -> handle(op, conn, agent, st, bucket, key)
    end
  end

  defp op(%{method: "GET"}, ""), do: :list
  defp op(%{method: "GET"}, _), do: :get_object
  defp op(%{method: "HEAD"}, _), do: :head
  defp op(%{method: "POST", query_params: %{"uploads" => _}}, _), do: :create
  defp op(%{method: "POST", query_params: %{"uploadId" => _}}, _), do: :complete
  defp op(%{method: "PUT", query_params: %{"uploadId" => _}}, _), do: :upload_part
  defp op(%{method: "PUT"}, _), do: :put_object
  defp op(%{method: "DELETE", query_params: %{"uploadId" => _}}, _), do: :abort
  defp op(%{method: "DELETE"}, _), do: :delete
  defp op(_, _), do: :unknown

  defp authorized?(conn, st) do
    case get_req_header(conn, "authorization") do
      ["AWS4-HMAC-SHA256 Credential=" <> rest] -> String.starts_with?(rest, st.key <> "/")
      _ -> false
    end
  end

  # aws-chunked framing or a trailing checksum: the HF gateway does not parse them
  defp chunked?(conn) do
    sha = conn |> get_req_header("x-amz-content-sha256") |> List.first() |> to_string()

    String.starts_with?(sha, "STREAMING-") or get_req_header(conn, "x-amz-trailer") != [] or
      Enum.any?(get_req_header(conn, "content-encoding"), &String.contains?(&1, "aws-chunked"))
  end

  defp take_failure(agent, op) do
    Agent.get_and_update(agent, fn st ->
      case st.fails[op] do
        {n, status} when n > 0 -> {status, put_in(st.fails[op], {n - 1, status})}
        _ -> {nil, st}
      end
    end)
  end

  defp injected(conn, status) do
    conn
    |> then(&if status in [429, 503], do: put_resp_header(&1, "retry-after", "0"), else: &1)
    |> error(status, "InjectedFailure")
  end

  defp handle(:list, conn, _agent, st, bucket, _key) do
    prefix = conn.query_params["prefix"] || ""
    delim = conn.query_params["delimiter"]

    keys =
      for {k, v} <- st.objects,
          String.starts_with?(k, bucket <> "/"),
          name = String.replace_prefix(k, bucket <> "/", ""),
          String.starts_with?(name, prefix),
          delim == nil or not String.contains?(String.replace_prefix(name, prefix, ""), "/"),
          do: {name, byte_size(v)}

    xml =
      "<ListBucketResult><IsTruncated>false</IsTruncated>" <>
        Enum.map_join(Enum.sort(keys), "", fn {k, size} ->
          "<Contents><Key>#{k}</Key><Size>#{size}</Size>" <>
            "<LastModified>2026-12-01T00:00:00.000Z</LastModified></Contents>"
        end) <> "</ListBucketResult>"

    send_resp(conn, 200, xml)
  end

  defp handle(:get_object, conn, _agent, %{mode: :hf} = st, bucket, key) do
    if get_req_header(conn, "authorization") == [] do
      error(conn, 400, "MissingAuth")
    else
      # the CDN is another host: 127.0.0.1 when the client came in through localhost
      host = st[:cdn_host] || if conn.host == "localhost", do: "127.0.0.1", else: "localhost"
      loc = "http://#{host}:#{conn.port}/_cdn/#{bucket}/#{key}?X-Cdn-Signature=abc"
      conn |> put_resp_header("location", loc) |> send_resp(302, "")
    end
  end

  defp handle(:get_object, conn, _agent, st, bucket, key) do
    conn =
      if st[:ignore_range], do: delete_req_header(conn, "range"), else: conn

    serve(conn, st.objects["#{bucket}/#{key}"])
  end

  defp handle(:head, conn, _agent, st, bucket, key) do
    case st.objects["#{bucket}/#{key}"] do
      nil ->
        send_resp(conn, 404, "")

      data ->
        conn
        |> put_resp_header("content-length", to_string(byte_size(data)))
        |> put_resp_header("etag", etag(data))
        |> send_resp(200, "")
    end
  end

  defp handle(:put_object, conn, agent, _st, bucket, key) do
    data = conn.assigns.body
    Agent.update(agent, &put_in(&1.objects["#{bucket}/#{key}"], data))
    conn |> put_resp_header("etag", etag(data)) |> send_resp(200, "")
  end

  defp handle(:create, conn, agent, _st, bucket, key) do
    id = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Agent.update(agent, &put_in(&1.uploads[id], %{key: "#{bucket}/#{key}", parts: %{}}))

    send_resp(
      conn,
      200,
      "<InitiateMultipartUploadResult><UploadId>#{id}</UploadId></InitiateMultipartUploadResult>"
    )
  end

  defp handle(:upload_part, conn, agent, st, _bucket, _key) do
    id = conn.query_params["uploadId"]
    n = String.to_integer(conn.query_params["partNumber"])
    data = conn.assigns.body

    if Map.has_key?(st.uploads, id) do
      Agent.update(agent, &put_in(&1.uploads[id].parts[n], data))
      conn |> put_resp_header("etag", etag(data)) |> send_resp(200, "")
    else
      error(conn, 404, "NoSuchUpload")
    end
  end

  defp handle(:complete, conn, agent, st, _bucket, _key) do
    id = conn.query_params["uploadId"]

    with %{} = up <- st.uploads[id],
         numbers =
           Regex.scan(~r{<PartNumber>(\d+)</PartNumber>}, conn.assigns.body)
           |> Enum.map(&String.to_integer(Enum.at(&1, 1))),
         parts = Enum.map(numbers, &up.parts[&1]),
         :ok <- complete_ok(st, parts) do
      Agent.update(agent, fn s ->
        %{
          s
          | objects: Map.put(s.objects, up.key, IO.iodata_to_binary(parts)),
            uploads: Map.delete(s.uploads, id)
        }
      end)

      send_resp(
        conn,
        200,
        "<CompleteMultipartUploadResult><ETag>\"x\"</ETag></CompleteMultipartUploadResult>"
      )
    else
      nil -> error(conn, 404, "NoSuchUpload")
      {:error, code} -> error(conn, 400, code)
    end
  end

  defp handle(:abort, conn, agent, _st, _bucket, _key) do
    Agent.update(agent, &%{&1 | uploads: Map.delete(&1.uploads, conn.query_params["uploadId"])})
    send_resp(conn, 204, "")
  end

  defp handle(:delete, conn, agent, _st, bucket, key) do
    Agent.update(agent, &%{&1 | objects: Map.delete(&1.objects, "#{bucket}/#{key}")})
    send_resp(conn, 204, "")
  end

  defp handle(_op, conn, _agent, _st, _bucket, _key), do: error(conn, 400, "InvalidRequest")

  defp complete_ok(st, parts) do
    sizes = Enum.map(parts, &(&1 && byte_size(&1)))

    cond do
      nil in sizes -> {:error, "InvalidPart"}
      Enum.any?(Enum.drop(sizes, -1), &(&1 < st.min_part)) -> {:error, "EntityTooSmall"}
      st.mode == :r2 and length(Enum.uniq(Enum.drop(sizes, -1))) > 1 -> {:error, "InvalidPart"}
      st.mode == :r2 and List.last(sizes) > hd(sizes) -> {:error, "InvalidPart"}
      true -> :ok
    end
  end

  # the CDN: a plain GET with its own signature in the URL; an Authorization header is refused
  defp cdn(conn, agent, bucket, key) do
    log(agent, :cdn_get, %{host: conn.host, headers: Map.new(conn.req_headers)})

    if get_req_header(conn, "authorization") != [] or conn.query_params["X-Cdn-Signature"] == nil,
      do: error(conn, 400, "AuthorizationNotAllowed"),
      else: serve(conn, Agent.get(agent, & &1.objects["#{bucket}/#{key}"]))
  end

  defp serve(conn, nil), do: error(conn, 404, "NoSuchKey")

  defp serve(conn, data) do
    size = byte_size(data)

    case get_req_header(conn, "range") do
      ["bytes=" <> spec] ->
        {first, last} =
          case String.split(spec, "-") do
            [f, ""] -> {String.to_integer(f), size - 1}
            [f, l] -> {String.to_integer(f), min(String.to_integer(l), size - 1)}
          end

        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> send_resp(206, binary_part(data, first, last - first + 1))

      _ ->
        send_resp(conn, 200, data)
    end
  end

  defp error(conn, status, code),
    do: send_resp(conn, status, "<Error><Code>#{code}</Code><Message>#{code}</Message></Error>")

  defp etag(data), do: ~s("#{Base.encode16(:crypto.hash(:md5, data), case: :lower)}")

  defp log(agent, op, details), do: Agent.update(agent, &%{&1 | log: [{op, details} | &1.log]})
end
