defmodule Ket.Ingest.Region do
  @moduledoc """
  The client's consent region for `auto` mode (06 §5.3.1): an ISO 3166-1 alpha-2 country (`"DE"`), with an
  ISO 3166-2 subdivision when known (`"US-CA"`), or `nil` when unknown (the consent step then applies the strictest
  mode). Sources, first match wins:

  1. A geo header set by a trusted proxy: `config :ket, :ingest, region_header: "cf-ipcountry"` and optionally
     `region_subdivision_header: "cf-region-code"` (`KET_INGEST_REGION_HEADER`,
     `KET_INGEST_REGION_SUBDIVISION_HEADER`). Read only when the socket peer is in `trusted_proxies`, like
     `X-Forwarded-For`. Cloudflare's `XX` (unknown) and `T1` (Tor) count as unknown.
  2. `config :ket, :ingest, region_lookup: Module`, a module with this behaviour; without one, the bundled GeoIP
     City database (`Ket.Ingest.Geo.consent_region/2`, 02 §3.4).
  """

  alias Ket.Ingest.Geo

  @doc "The region of a client IP, or nil. Must be fast (it runs per ingest request) and must not raise."
  @callback lookup(ip :: String.t()) :: String.t() | nil

  @spec resolve(:inet.ip_address(), [{String.t(), String.t()}], String.t()) :: String.t() | nil
  def resolve(peer, headers, client_ip) do
    cfg = Application.get_env(:ket, :ingest, [])
    from_header(cfg, peer, headers) || lookup(cfg[:region_lookup], client_ip)
  end

  defp from_header(cfg, peer, headers) do
    with name when is_binary(name) <- cfg[:region_header],
         true <- Ket.Ingest.trusted_peer?(peer),
         country when country not in [nil, "XX", "T1"] <- valid(header(headers, name)) do
      case header(headers, cfg[:region_subdivision_header]) do
        sub when is_binary(sub) -> valid(country <> "-" <> String.trim(sub)) || country
        nil -> country
      end
    else
      _ -> nil
    end
  end

  defp lookup(nil, ip), do: valid(Geo.consent_region(ip))
  defp lookup(mod, ip), do: valid(mod.lookup(ip))

  defp header(_headers, nil), do: nil

  # the last value: a proxy that appends its header puts it after any the client sent
  defp header(headers, name) do
    name = String.downcase(name)
    Enum.reduce(headers, nil, fn {k, v}, acc -> if k == name, do: v, else: acc end)
  end

  @doc "An upper-cased `CC` or `CC-SUB` region code, or nil."
  @spec valid(term()) :: String.t() | nil
  def valid(code) when is_binary(code) do
    code = code |> String.trim() |> String.upcase()
    if code =~ ~r/\A[A-Z]{2}(-[A-Z0-9]{1,3})?\z/, do: code
  end

  def valid(_), do: nil
end
