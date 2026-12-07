defmodule Ket.Pipelines.Sign do
  @moduledoc """
  Request signing for the object-store calls Ket makes itself (the probe delete of `export_destinations.test`;
  the uploads of a backend whose exports are local files, `Ket.Pipelines.Export.Local`): AWS Signature Version 4 for S3-compatible stores (AWS, R2, GCS HMAC interop,
  MinIO) and Azure Blob Shared Key.
  """

  @empty_sha256 "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

  @doc """
  SigV4 headers for `method` on `url` (an S3 object URL, path style or virtual-hosted). Opts: `body` (the payload
  signed, default empty), `unsigned: true` (`UNSIGNED-PAYLOAD`: streamed bodies over TLS, 13 §6.2; never
  `aws-chunked`), `headers` (extra headers to sign, lowercase names), `now` (a `DateTime`, tests).
  """
  @spec sigv4(String.t(), String.t(), map(), keyword()) :: [{String.t(), String.t()}]
  def sigv4(method, url, creds, opts \\ []) do
    uri = URI.parse(url)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    amz_date = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    date = Calendar.strftime(now, "%Y%m%d")
    region = creds[:region] || region(uri.host)
    scope = "#{date}/#{region}/s3/aws4_request"
    host = if uri.port in [nil, 80, 443], do: uri.host, else: "#{uri.host}:#{uri.port}"

    payload =
      cond do
        opts[:unsigned] -> "UNSIGNED-PAYLOAD"
        body = opts[:body] -> hex(sha256(body))
        true -> @empty_sha256
      end

    headers =
      Enum.sort([
        {"host", host},
        {"x-amz-content-sha256", payload},
        {"x-amz-date", amz_date} | Keyword.get(opts, :headers, [])
      ])

    canonical =
      Enum.join(
        [
          method,
          uri_path(uri.path),
          canonical_query(uri.query),
          Enum.map_join(headers, "", fn {k, v} -> "#{k}:#{String.trim(v)}\n" end),
          Enum.map_join(headers, ";", &elem(&1, 0)),
          payload
        ],
        "\n"
      )

    to_sign = Enum.join(["AWS4-HMAC-SHA256", amz_date, scope, hex(sha256(canonical))], "\n")

    key =
      ["AWS4" <> creds.secret, date, region, "s3", "aws4_request"]
      |> Enum.reduce(fn data, k -> hmac(k, data) end)

    signature = hex(hmac(key, to_sign))
    signed = Enum.map_join(headers, ";", &elem(&1, 0))

    auth =
      "AWS4-HMAC-SHA256 Credential=#{creds.key}/#{scope}, SignedHeaders=#{signed}, Signature=#{signature}"

    [{"authorization", auth} | Enum.reject(headers, &(elem(&1, 0) == "host"))]
  end

  @doc """
  A SigV4 presigned URL (query signing, `UNSIGNED-PAYLOAD`) for `method` on `url`, valid `ttl_s` seconds (at most
  7 days, the SigV4 limit). `creds` as `sigv4/4`; opts: `now`.
  """
  @spec presign(String.t(), String.t(), map(), pos_integer(), keyword()) :: String.t()
  def presign(method, url, creds, ttl_s, opts \\ []) do
    uri = URI.parse(url)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    amz_date = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    date = Calendar.strftime(now, "%Y%m%d")
    region = creds[:region] || region(uri.host)
    scope = "#{date}/#{region}/s3/aws4_request"
    host = if uri.port in [nil, 80, 443], do: uri.host, else: "#{uri.host}:#{uri.port}"

    query =
      URI.decode_query(uri.query || "")
      |> Map.merge(%{
        "X-Amz-Algorithm" => "AWS4-HMAC-SHA256",
        "X-Amz-Credential" => "#{creds.key}/#{scope}",
        "X-Amz-Date" => amz_date,
        "X-Amz-Expires" => Integer.to_string(min(ttl_s, 604_800)),
        "X-Amz-SignedHeaders" => "host"
      })
      |> Enum.sort()
      |> Enum.map_join("&", fn {k, v} -> enc(k) <> "=" <> enc(v) end)

    canonical =
      Enum.join(
        [method, uri_path(uri.path), query, "host:#{host}\n", "host", "UNSIGNED-PAYLOAD"],
        "\n"
      )

    to_sign = Enum.join(["AWS4-HMAC-SHA256", amz_date, scope, hex(sha256(canonical))], "\n")

    key =
      ["AWS4" <> creds.secret, date, region, "s3", "aws4_request"]
      |> Enum.reduce(fn data, k -> hmac(k, data) end)

    URI.to_string(%{uri | query: query <> "&X-Amz-Signature=" <> hex(hmac(key, to_sign))})
  end

  @doc "The SigV4 region of an endpoint host: `s3.<region>.amazonaws.com` names it; R2 and GCS take `auto`."
  @spec region(String.t() | nil) :: String.t()
  def region(host) when is_binary(host) do
    cond do
      r = Regex.run(~r/(?:^|\.)s3[.-]([a-z0-9-]+)\.amazonaws\.com$/, host) ->
        Enum.at(r, 1)

      String.ends_with?(host, ".r2.cloudflarestorage.com") or host == "storage.googleapis.com" ->
        "auto"

      true ->
        "us-east-1"
    end
  end

  def region(_), do: "us-east-1"

  # URI-encode each path segment once (S3 does not double-encode)
  defp uri_path(nil), do: "/"
  defp uri_path(""), do: "/"

  defp uri_path(path),
    do:
      path
      |> String.split("/")
      |> Enum.map_join(
        "/",
        &(&1 |> URI.decode() |> URI.encode(fn c -> URI.char_unreserved?(c) end))
      )

  defp canonical_query(nil), do: ""

  defp canonical_query(q) do
    q
    |> URI.query_decoder()
    |> Enum.sort()
    |> Enum.map_join("&", fn {k, v} -> enc(k) <> "=" <> enc(v) end)
  end

  defp enc(s), do: URI.encode(s, &URI.char_unreserved?/1)

  @doc """
  Azure Blob Shared Key headers for `method` on `url` (`https://<account>.blob.core.windows.net/...`).
  `creds`: `account`, `key` (the base64 account key). Opts: `body` (signed by its Content-Length, which is
  returned as a header), `headers` (extra `x-ms-*` headers, e.g. `x-ms-blob-type`), `now`.
  """
  @spec azure(String.t(), String.t(), map(), keyword()) :: [{String.t(), String.t()}]
  def azure(method, url, creds, opts \\ []) do
    uri = URI.parse(url)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    date = Calendar.strftime(now, "%a, %d %b %Y %H:%M:%S GMT")

    ms =
      Enum.sort([
        {"x-ms-date", date},
        {"x-ms-version", "2021-08-06"} | Keyword.get(opts, :headers, [])
      ])

    body = opts[:body]
    length = if body, do: Integer.to_string(byte_size(body)), else: ""

    # VERB, then 11 standard headers (Content-Length third, the rest empty), then the x-ms headers and the resource
    to_sign =
      Enum.join([method, "", "", length | List.duplicate("", 8)], "\n") <>
        "\n" <>
        Enum.map_join(ms, "", fn {k, v} -> "#{k}:#{v}\n" end) <>
        "/#{creds.account}#{uri.path}" <> azure_query(uri.query)

    {:ok, key} = Base.decode64(creds.key)
    sig = Base.encode64(hmac(key, to_sign))
    length_header = if body, do: [{"content-length", length}], else: []
    [{"authorization", "SharedKey #{creds.account}:#{sig}"} | ms] ++ length_header
  end

  # the canonicalized resource's query part: each parameter on its own line, names lowercased and sorted, values
  # decoded (List Blobs: `comp:list`, `prefix:…`, `restype:container`)
  defp azure_query(nil), do: ""

  defp azure_query(q) do
    q
    |> URI.query_decoder()
    |> Enum.group_by(fn {k, _} -> String.downcase(k) end, &elem(&1, 1))
    |> Enum.sort()
    |> Enum.map_join(fn {k, vs} -> "\n#{k}:#{vs |> Enum.sort() |> Enum.join(",")}" end)
  end

  defp sha256(data), do: :crypto.hash(:sha256, data)
  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp hex(bin), do: Base.encode16(bin, case: :lower)
end
