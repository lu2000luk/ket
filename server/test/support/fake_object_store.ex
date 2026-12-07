defmodule Ket.Test.FakeObjectStore do
  @moduledoc """
  A read-only object store for the ad spend object-store sources (22 §9.6, §28; #542), Bandit on port 0, one
  protocol per server:

    * `:s3`: path-style `ListObjectsV2` (`IsTruncated` and `NextContinuationToken` paging) and `GetObject`, the
      SigV4 `Authorization` recomputed here from the request (canonical request, scope, signing key) with the
      server's secret: a wrong signature answers 403 `SignatureDoesNotMatch`. S3, R2 and GCS HMAC use this one.
    * `:azure`: `List Blobs` (`restype=container&comp=list`, `NextMarker` paging) and `Get Blob`, the Shared Key
      signature recomputed here (the 12 standard headers, the `x-ms-*` headers, the canonicalized resource with
      its query lines): a wrong one answers 403 `AuthenticationFailed`.

  Both written independently of `Ket.Pipelines.Sign` from the vendors' documented algorithms, so a signing bug
  fails here. `put/4` stores a file with its ETag (the MD5) and a last-modified time (`at`, default a counter
  that grows with each put). `page_size` (default 1000) makes listings page. `log/1` lists `{op, key_or_prefix}`.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @doc "Starts a fake. Opts: `key` and `secret` (S3) or `account` and `key` (Azure, base64), `page_size`."
  def start(mode, opts \\ []) when mode in [:s3, :azure] do
    {:ok, agent} =
      Agent.start(fn ->
        %{
          mode: mode,
          key: opts[:key] || "AKFAKE",
          secret: opts[:secret] || "fake-secret",
          account: opts[:account] || "fakeacct",
          page_size: opts[:page_size] || 1000,
          objects: %{},
          tick: 0,
          log: []
        }
      end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, port: port, endpoint: "http://127.0.0.1:#{port}"}
  end

  @doc "Stops a fake."
  def stop(%{agent: agent, bandit: bandit}) do
    if Process.alive?(bandit), do: Supervisor.stop(bandit)
    if Process.alive?(agent), do: Agent.stop(agent)
    :ok
  end

  @doc "Stores `data` at `bucket/key`. Opts: `at` (a `DateTime`; default 2026-12-01 plus one minute per put)."
  def put(%{agent: a}, bucket, key, data, opts \\ []) do
    Agent.update(a, fn st ->
      at = opts[:at] || DateTime.add(~U[2026-12-01 00:00:00Z], st.tick * 60, :second)
      etag = :crypto.hash(:md5, data) |> Base.encode16(case: :lower)

      %{
        st
        | objects: Map.put(st.objects, "#{bucket}/#{key}", {data, etag, at}),
          tick: st.tick + 1
      }
    end)
  end

  @doc "The requests seen, oldest first: `{:list | :get, prefix_or_key}`."
  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))

  # --- plug ---------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(conn, agent) do
    conn = fetch_query_params(conn)
    st = Agent.get(agent, & &1)
    [bucket | rest] = conn.path_info ++ [""]
    key = rest |> Enum.reject(&(&1 == "")) |> Enum.join("/")

    cond do
      conn.method != "GET" -> send_resp(conn, 405, "")
      not authorized?(st.mode, conn, st) -> forbidden(conn, st.mode)
      key == "" -> list(conn, agent, st, bucket)
      true -> get(conn, agent, st, bucket, key)
    end
  end

  defp forbidden(conn, :s3),
    do: xml(conn, 403, "<Error><Code>SignatureDoesNotMatch</Code></Error>")

  defp forbidden(conn, :azure),
    do: xml(conn, 403, "<Error><Code>AuthenticationFailed</Code></Error>")

  defp xml(conn, status, body),
    do: conn |> put_resp_content_type("application/xml") |> send_resp(status, body)

  defp log(agent, entry), do: Agent.update(agent, &%{&1 | log: [entry | &1.log]})

  defp objects(st, bucket, prefix) do
    for {k, {data, etag, at}} <- st.objects,
        String.starts_with?(k, bucket <> "/"),
        name = String.replace_prefix(k, bucket <> "/", ""),
        String.starts_with?(name, prefix) do
      {name, byte_size(data), etag, at}
    end
    |> Enum.sort()
  end

  defp page(all, marker, size) do
    rest =
      if marker in [nil, ""],
        do: all,
        else: Enum.drop_while(all, fn {n, _, _, _} -> n <= marker end)

    {items, more} = Enum.split(rest, size)
    next = if more == [], do: nil, else: items |> List.last() |> elem(0)
    {items, next}
  end

  defp list(conn, agent, %{mode: :s3} = st, bucket) do
    prefix = conn.query_params["prefix"] || ""
    log(agent, {:list, prefix})

    {items, next} =
      page(objects(st, bucket, prefix), conn.query_params["continuation-token"], st.page_size)

    body =
      "<ListBucketResult><IsTruncated>#{next != nil}</IsTruncated>" <>
        if(next, do: "<NextContinuationToken>#{next}</NextContinuationToken>", else: "") <>
        Enum.map_join(items, "", fn {k, size, etag, at} ->
          "<Contents><Key>#{k}</Key><Size>#{size}</Size><ETag>&quot;#{etag}&quot;</ETag>" <>
            "<LastModified>#{DateTime.to_iso8601(at)}</LastModified></Contents>"
        end) <> "</ListBucketResult>"

    xml(conn, 200, body)
  end

  defp list(conn, agent, %{mode: :azure} = st, container) do
    q = conn.query_params

    if q["restype"] != "container" or q["comp"] != "list" do
      xml(conn, 400, "<Error><Code>InvalidQueryParameterValue</Code></Error>")
    else
      prefix = q["prefix"] || ""
      log(agent, {:list, prefix})
      {items, next} = page(objects(st, container, prefix), q["marker"], st.page_size)

      body =
        "<EnumerationResults><Blobs>" <>
          Enum.map_join(items, "", fn {k, size, etag, at} ->
            "<Blob><Name>#{k}</Name><Properties><Last-Modified>#{rfc1123(at)}</Last-Modified>" <>
              "<Etag>0x#{String.upcase(etag)}</Etag><Content-Length>#{size}</Content-Length></Properties></Blob>"
          end) <> "</Blobs><NextMarker>#{next}</NextMarker></EnumerationResults>"

      xml(conn, 200, body)
    end
  end

  defp get(conn, agent, st, bucket, key) do
    log(agent, {:get, key})

    case st.objects["#{bucket}/#{URI.decode(key)}"] do
      {data, _, _} -> send_resp(conn, 200, data)
      nil when st.mode == :s3 -> xml(conn, 404, "<Error><Code>NoSuchKey</Code></Error>")
      nil -> xml(conn, 404, "<Error><Code>BlobNotFound</Code></Error>")
    end
  end

  defp rfc1123(at), do: Calendar.strftime(at, "%a, %d %b %Y %H:%M:%S GMT")

  # --- SigV4 (AWS docs: "Create a signed AWS API request") ----------------------------------------------------------

  defp authorized?(:s3, conn, st) do
    with [auth] <- get_req_header(conn, "authorization"),
         [_, key, date, region, signed, sig] <-
           Regex.run(
             ~r"\AAWS4-HMAC-SHA256 Credential=([^/]+)/(\d{8})/([^/]+)/s3/aws4_request, SignedHeaders=([^,]+), Signature=([0-9a-f]{64})\z",
             auth
           ),
         true <- key == st.key,
         [amz_date] <- get_req_header(conn, "x-amz-date") do
      names = String.split(signed, ";")

      headers =
        Enum.map_join(names, "", fn
          "host" -> "host:#{host(conn)}\n"
          n -> "#{n}:#{conn |> get_req_header(n) |> Enum.join(",") |> String.trim()}\n"
        end)

      canonical =
        Enum.join(
          [
            conn.method,
            conn.request_path,
            s3_query(conn.query_string),
            headers,
            signed,
            conn |> get_req_header("x-amz-content-sha256") |> List.first()
          ],
          "\n"
        )

      scope = "#{date}/#{region}/s3/aws4_request"
      to_sign = Enum.join(["AWS4-HMAC-SHA256", amz_date, scope, hex(sha256(canonical))], "\n")

      signing =
        Enum.reduce([date, region, "s3", "aws4_request"], "AWS4" <> st.secret, &hmac(&2, &1))

      Plug.Crypto.secure_compare(hex(hmac(signing, to_sign)), sig)
    else
      _ -> false
    end
  end

  # --- Azure Shared Key (Azure docs: "Authorize with Shared Key", version 2015-02-21 and later) -------------------

  defp authorized?(:azure, conn, st) do
    with [auth] <- get_req_header(conn, "authorization"),
         ["SharedKey " <> rest] <- [auth],
         [account, sig] <- String.split(rest, ":", parts: 2),
         true <- account == st.account,
         {:ok, key} <- Base.decode64(st.key) do
      h = fn n -> conn |> get_req_header(n) |> Enum.join(",") end
      length = if h.("content-length") in ["", "0"], do: "", else: h.("content-length")

      std =
        [
          h.("content-encoding"),
          h.("content-language"),
          length,
          h.("content-md5"),
          h.("content-type"),
          h.("date"),
          h.("if-modified-since"),
          h.("if-match"),
          h.("if-none-match"),
          h.("if-unmodified-since"),
          h.("range")
        ]

      ms =
        conn.req_headers
        |> Enum.filter(fn {k, _} -> String.starts_with?(k, "x-ms-") end)
        |> Enum.sort()
        |> Enum.map_join("", fn {k, v} -> "#{k}:#{String.trim(v)}\n" end)

      resource =
        "/#{account}#{conn.request_path}" <>
          (conn.query_string
           |> URI.query_decoder()
           |> Enum.group_by(fn {k, _} -> String.downcase(k) end, &elem(&1, 1))
           |> Enum.sort()
           |> Enum.map_join(fn {k, vs} -> "\n#{k}:#{vs |> Enum.sort() |> Enum.join(",")}" end))

      to_sign = Enum.join([conn.method | std], "\n") <> "\n" <> ms <> resource
      Plug.Crypto.secure_compare(Base.encode64(hmac(key, to_sign)), sig)
    else
      _ -> false
    end
  end

  defp host(conn) do
    case get_req_header(conn, "host") do
      [h | _] -> h
      [] -> "#{conn.host}:#{conn.port}"
    end
  end

  defp s3_query(""), do: ""

  defp s3_query(qs) do
    qs
    |> URI.query_decoder()
    |> Enum.sort()
    |> Enum.map_join("&", fn {k, v} -> aws_enc(k) <> "=" <> aws_enc(v) end)
  end

  defp aws_enc(s), do: URI.encode(s, &URI.char_unreserved?/1)
  defp sha256(d), do: :crypto.hash(:sha256, d)
  defp hmac(k, d), do: :crypto.mac(:hmac, :sha256, k, d)
  defp hex(b), do: Base.encode16(b, case: :lower)
end
