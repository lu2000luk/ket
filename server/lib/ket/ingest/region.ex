defmodule Ket.Ingest.Region do
  @moduledoc """
  The client's consent region for `auto` mode (06 §5.3.1): an ISO 3166-1 alpha-2 country (`"DE"`), with an
  ISO 3166-2 subdivision when known (`"US-CA"`), or `nil` when unknown (the consent step then applies the strictest
  mode). Sources, first match wins:

  1. The CDN geo headers of a trusted proxy (`Ket.Proxy`, 12 §3.4: presets' mappings, or the `custom` one whose
     country and subdivision are `KET_INGEST_REGION_HEADER` / `KET_INGEST_REGION_SUBDIVISION_HEADER`). Cloudflare's
     `XX` (unknown) and `T1` (Tor) count as unknown.
  2. `config :ket, :ingest, region_lookup: Module`, a module with this behaviour; without one, the bundled GeoIP
     City database (`Ket.Ingest.Geo.consent_region/2`, 02 §3.4). Skipped with `KET_GEO_SOURCE=headers`.
  """

  alias Ket.Ingest.Geo

  @doc "The region of a client IP, or nil. Must be fast (it runs per ingest request) and must not raise."
  @callback lookup(ip :: String.t()) :: String.t() | nil

  @doc "The region of the CDN `geo` fields (`Ket.Proxy.result/0`), else the lookup of `client_ip`."
  @spec resolve(map() | nil, String.t()) :: String.t() | nil
  def resolve(geo, client_ip) do
    from_geo(geo) ||
      if Ket.Proxy.geo_source() != :headers,
        do: lookup(Application.get_env(:ket, :ingest, [])[:region_lookup], client_ip)
  end

  @doc "`resolve/2` for a socket `peer` and its request headers (resolved through `Ket.Proxy`)."
  @spec resolve(:inet.ip_address(), [{String.t(), String.t()}], String.t()) :: String.t() | nil
  def resolve(peer, headers, client_ip),
    do: resolve(Ket.Proxy.resolve(peer, headers).geo, client_ip)

  defp from_geo(%{country_code: c} = geo) when is_binary(c) do
    case geo[:region_code] do
      sub when is_binary(sub) -> valid(c <> "-" <> sub) || valid(c)
      nil -> valid(c)
    end
  end

  defp from_geo(_), do: nil

  defp lookup(nil, ip), do: valid(Geo.consent_region(ip))
  defp lookup(mod, ip), do: valid(mod.lookup(ip))

  @doc "An upper-cased `CC` or `CC-SUB` region code, or nil."
  @spec valid(term()) :: String.t() | nil
  def valid(code) when is_binary(code) do
    code = code |> String.trim() |> String.upcase()
    if code =~ ~r/\A[A-Z]{2}(-[A-Z0-9]{1,3})?\z/, do: code
  end

  def valid(_), do: nil
end
