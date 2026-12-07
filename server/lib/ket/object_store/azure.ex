defmodule Ket.ObjectStore.Azure do
  @moduledoc """
  A read-only Azure Blob Storage client (22 §9.6, #542): List Blobs and Get Blob with Shared Key
  (`Ket.Pipelines.Sign.azure/4`, `x-ms-version` 2021-08-06 **[verify the current version]**) over `Ket.Egress`, with
  the same address guard as `Ket.ObjectStore.S3` (private networks allowed, loopback and metadata refused unless the
  host is in `config :ket, Ket.ObjectStore, allow_hosts: [...]`).

  A config is `%{endpoint, account, key, container}`: `endpoint` defaults to
  `https://<account>.blob.core.windows.net`; an emulator (Azurite) or a test fake gives its own base URL.
  """

  alias Ket.Pipelines.Sign

  @type t :: %{endpoint: String.t(), account: String.t(), key: String.t(), container: String.t()}
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc "A config from string- or atom-keyed `attrs` (`endpoint`, `account`, `key`, `container`)."
  @spec new(map()) :: t()
  def new(attrs) do
    a = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    endpoint = a["endpoint"] || "https://#{a["account"]}.blob.core.windows.net"

    %{
      endpoint: String.trim_trailing(endpoint, "/"),
      account: a["account"],
      key: a["key"],
      container: a["container"]
    }
  end

  @doc """
  List Blobs under `prefix` (every page, at most `max` blobs, default 50 000): `{:ok, [%{key, size, last_modified,
  etag}]}` with `last_modified` as ISO 8601 UTC, sortable like S3's.
  """
  @spec list(t(), String.t(), keyword()) :: {:ok, [map()]} | {:error, Ket.Error.t()}
  def list(cfg, prefix, opts \\ []), do: list_pages(cfg, prefix, opts[:max] || 50_000, nil, [])

  defp list_pages(cfg, prefix, max, marker, acc) do
    q =
      [{"restype", "container"}, {"comp", "list"}, {"prefix", prefix}] ++
        if(marker, do: [{"marker", marker}], else: [])

    url = container_url(cfg) <> "?" <> URI.encode_query(q, :rfc3986)

    with {:ok, body} <- get(cfg, url, 16 * 1_048_576) do
      acc = acc ++ blobs(body)

      case tag(body, "NextMarker") do
        m when m in [nil, ""] -> {:ok, Enum.take(acc, max)}
        _m when length(acc) >= max -> {:ok, Enum.take(acc, max)}
        m -> list_pages(cfg, prefix, max, m, acc)
      end
    end
  end

  defp blobs(xml) do
    for [_, b] <- Regex.scan(~r{<Blob>(.*?)</Blob>}s, xml) do
      %{
        key: tag(b, "Name"),
        size: b |> tag("Content-Length") |> to_int(),
        last_modified: b |> tag("Last-Modified") |> iso(),
        etag: tag(b, "Etag")
      }
    end
  end

  @doc "Get Blob of `key` into memory (at most `max` bytes, default 64 MiB): `{:ok, body}`."
  @spec get_object(t(), String.t(), keyword()) :: {:ok, binary()} | {:error, Ket.Error.t()}
  def get_object(cfg, key, opts \\ []) do
    url = container_url(cfg) <> "/" <> encode_key(key)
    get(cfg, url, opts[:max] || 64 * 1_048_576)
  end

  defp container_url(cfg), do: cfg.endpoint <> "/" <> cfg.container

  defp get(cfg, url, max) do
    headers = Sign.azure("GET", url, %{account: cfg.account, key: cfg.key})
    allow = Application.get_env(:ket, Ket.ObjectStore, [])[:allow_hosts] || []

    opts = [
      timeout: 120_000,
      max_body: max,
      overflow: :error,
      allow_private: true,
      allow_hosts: allow
    ]

    case Ket.Egress.request("GET", url, headers, "", opts) do
      {:ok, %{status: s, body: body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %{status: 404}} ->
        {:error, Ket.Error.new(:not_found, "Azure Blob answered 404")}

      {:ok, %{status: s, body: body}} ->
        {:error,
         Ket.Error.new(:upstream_error, "Azure Blob answered HTTP #{s}", %{
           code: tag(body, "Code")
         })}

      {:error, :too_large} ->
        {:error, Ket.Error.new(:payload_too_large, "the blob is larger than #{max} bytes")}

      {:error, reason} ->
        {:error, Ket.Error.new(:upstream_error, "Azure Blob failed: #{inspect(reason)}")}
    end
  end

  defp encode_key(key),
    do:
      key
      |> String.split("/")
      |> Enum.map_join("/", fn seg -> URI.encode(seg, &URI.char_unreserved?/1) end)

  defp tag(xml, name) do
    case Regex.run(~r{<#{name}>(.*?)</#{name}>}s, xml || "") do
      [_, v] -> unescape(v)
      _ -> nil
    end
  end

  defp unescape(s),
    do:
      s
      |> String.replace("&quot;", "\"")
      |> String.replace("&apos;", "'")
      |> String.replace("&lt;", "<")
      |> String.replace("&gt;", ">")
      |> String.replace("&amp;", "&")

  defp to_int(nil), do: 0

  defp to_int(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> 0
    end
  end

  @doc "An RFC 1123 date (`Sun, 01 Dec 2026 10:00:00 GMT`) as ISO 8601 UTC; nil when it does not parse."
  @spec iso(String.t() | nil) :: String.t() | nil
  def iso(nil), do: nil

  def iso(s) do
    with [_, d, mon, y, t] <-
           Regex.run(
             ~r/\A\w{3}, (\d{1,2}) (\w{3}) (\d{4}) (\d{2}:\d{2}:\d{2}) GMT\z/,
             String.trim(s)
           ),
         m when is_integer(m) <- Enum.find_index(@months, &(&1 == mon)),
         {:ok, date} <- Date.new(String.to_integer(y), m + 1, String.to_integer(d)) do
      "#{Date.to_iso8601(date)}T#{t}.000Z"
    else
      _ -> nil
    end
  end
end
