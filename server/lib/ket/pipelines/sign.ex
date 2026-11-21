defmodule Ket.Pipelines.Sign do
  @moduledoc """
  Request signing for the few object-store calls Ket makes itself (the probe delete of `export_destinations.test`;
  ClickHouse does every data write): AWS Signature Version 4 for S3-compatible stores (AWS, R2, GCS HMAC interop,
  MinIO) and Azure Blob Shared Key.
  """

  @empty_sha256 "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

  @doc """
  SigV4 headers for `method` on `url` (an S3 object URL, path style or virtual-hosted) with an empty body.
  `headers` are extra headers to sign (lowercase names). `now` is a `DateTime` (tests).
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

    headers =
      Enum.sort([
        {"host", host},
        {"x-amz-content-sha256", @empty_sha256},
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
          @empty_sha256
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
  Azure Blob Shared Key headers for a body-less `method` on `url` (`https://<account>.blob.core.windows.net/...`).
  `creds`: `account`, `key` (the base64 account key).
  """
  @spec azure(String.t(), String.t(), map(), keyword()) :: [{String.t(), String.t()}]
  def azure(method, url, creds, opts \\ []) do
    uri = URI.parse(url)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    date = Calendar.strftime(now, "%a, %d %b %Y %H:%M:%S GMT")
    ms = [{"x-ms-date", date}, {"x-ms-version", "2021-08-06"}]

    # VERB, then 11 standard headers (all empty for a body-less request), then the x-ms headers and the resource
    to_sign =
      Enum.join([method | List.duplicate("", 11)], "\n") <>
        "\n" <>
        Enum.map_join(ms, "", fn {k, v} -> "#{k}:#{v}\n" end) <>
        "/#{creds.account}#{uri.path}"

    {:ok, key} = Base.decode64(creds.key)
    sig = Base.encode64(hmac(key, to_sign))
    [{"authorization", "SharedKey #{creds.account}:#{sig}"} | ms]
  end

  defp sha256(data), do: :crypto.hash(:sha256, data)
  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp hex(bin), do: Base.encode16(bin, case: :lower)
end
