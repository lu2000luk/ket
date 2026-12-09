defmodule Ket.Proxy.Presets do
  @moduledoc """
  The `KET_TRUSTED_PROXIES` presets (12 §3.2): where each one's ranges come from, the client-IP headers it owns
  (§3.3) and its CDN geo header mapping (§3.4).

  Ranges: `:fetched` (Cloudflare, Fastly, CloudFront: `Ket.Proxy.Ranges`, refreshed daily, bundled snapshot),
  `:listed` (Vercel and Akamai publish none: the CIDRs listed next to the preset are its ranges) or a fixed list
  (`private`: RFC 1918, CGNAT, ULA and loopback, for a local nginx/Caddy/Traefik/ingress; `railway`: every address
  outside those and link-local, 27 §9.1).

  `railway` (R-46): Railway's edge publishes no address ranges, and a container is reached from outside only through
  the edge and from inside the project only over the private network, so the preset trusts every peer that is not
  private and owns `X-Real-IP`; a private-network peer (another service of the project) is never trusted, so it
  cannot forge the client address. Turned on by `Ket.Proxy` when Railway is detected (`Ket.Railway.Env`).
  """
  import Bitwise
  alias Ket.Proxy.CIDR

  @private ~w(10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 127.0.0.0/8 fc00::/7 ::1/128)

  # every IPv4 and IPv6 prefix outside the private ranges, link-local, 0.0.0.0/8 and ::/8
  @railway_excluded @private ++ ~w(169.254.0.0/16 0.0.0.0/8 fe80::/10 ::/8)

  @presets [
    {"cloudflare",
     %{
       ranges: :fetched,
       headers: ~w(cf-connecting-ipv6 cf-connecting-ip true-client-ip),
       geo: "cloudflare"
     }},
    {"fastly", %{ranges: :fetched, headers: ~w(fastly-client-ip), geo: "fastly"}},
    {"cloudfront",
     %{ranges: :fetched, headers: ~w(cloudfront-viewer-address), geo: "cloudfront"}},
    {"vercel", %{ranges: :listed, headers: ~w(x-vercel-forwarded-for x-real-ip), geo: "vercel"}},
    {"akamai", %{ranges: :listed, headers: ~w(true-client-ip), geo: nil}},
    {"railway", %{ranges: :railway, headers: ~w(x-real-ip), geo: nil}},
    {"private", %{ranges: @private, headers: [], geo: nil}}
  ]

  # field => header; Cloudflare: "Add visitor location headers" managed transform (cf-ipcountry is on by default);
  # CloudFront: origin request policy headers; Fastly: the guide's VCL sets these names
  @geo %{
    "cloudflare" => [
      country_code: "cf-ipcountry",
      region_code: "cf-region-code",
      region: "cf-region",
      city: "cf-ipcity",
      continent: "cf-ipcontinent",
      latitude: "cf-iplatitude",
      longitude: "cf-iplongitude",
      postal_code: "cf-postal-code",
      timezone: "cf-timezone",
      metro_code: "cf-metro-code"
    ],
    "vercel" => [
      country_code: "x-vercel-ip-country",
      region_code: "x-vercel-ip-country-region",
      city: "x-vercel-ip-city",
      continent: "x-vercel-ip-continent",
      latitude: "x-vercel-ip-latitude",
      longitude: "x-vercel-ip-longitude",
      postal_code: "x-vercel-ip-postal-code",
      timezone: "x-vercel-ip-timezone"
    ],
    "cloudfront" => [
      country_code: "cloudfront-viewer-country",
      region_code: "cloudfront-viewer-country-region",
      region: "cloudfront-viewer-country-region-name",
      city: "cloudfront-viewer-city",
      latitude: "cloudfront-viewer-latitude",
      longitude: "cloudfront-viewer-longitude",
      postal_code: "cloudfront-viewer-postal-code",
      timezone: "cloudfront-viewer-time-zone",
      metro_code: "cloudfront-viewer-metro-code"
    ],
    "fastly" => [
      country_code: "fastly-geo-country",
      region_code: "fastly-geo-region",
      city: "fastly-geo-city"
    ]
  }

  # these send percent-encoded city and region names
  @percent_encoded ~w(vercel cloudfront)

  @doc "Preset names in precedence order (a peer in two presets' ranges uses the first one's headers)."
  @spec names() :: [String.t()]
  def names, do: Enum.map(@presets, &elem(&1, 0))

  @doc "The preset's spec: `ranges` (`:fetched`, `:listed` or a CIDR list), `headers`, `geo` (mapping name or nil)."
  @spec get(String.t()) :: map() | nil
  def get("railway"), do: %{ranges: railway_ranges(), headers: ~w(x-real-ip), geo: nil}
  def get(name), do: elem(List.keyfind(@presets, name, 0, {nil, nil}), 1)

  @doc "The `railway` preset's ranges: the complement of the private, loopback and link-local prefixes."
  @spec railway_ranges() :: [String.t()]
  def railway_ranges do
    case :persistent_term.get({__MODULE__, :railway}, nil) do
      nil ->
        ranges = complement(4, @railway_excluded) ++ complement(6, @railway_excluded)
        :persistent_term.put({__MODULE__, :railway}, ranges)
        ranges

      ranges ->
        ranges
    end
  end

  # the fewest prefixes of `fam` covering every address outside `excluded`
  defp complement(fam, excluded) do
    bits = if fam == 4, do: 32, else: 128
    ex = for c <- excluded, {:ok, {^fam, p, l}} <- [CIDR.parse(c)], do: {p, l}
    split({0, 0}, ex, bits) |> Enum.map(&format(fam, &1, bits))
  end

  defp split({p, l} = prefix, ex, bits) do
    cond do
      Enum.any?(ex, fn {ep, el} -> el <= l and p >>> (l - el) == ep end) ->
        []

      Enum.any?(ex, fn {ep, el} -> el > l and ep >>> (el - l) == p end) ->
        split({p <<< 1, l + 1}, ex, bits) ++ split({(p <<< 1) + 1, l + 1}, ex, bits)

      true ->
        [prefix]
    end
  end

  defp format(4, {p, l}, bits) do
    n = p <<< (bits - l)
    "#{n >>> 24 &&& 255}.#{n >>> 16 &&& 255}.#{n >>> 8 &&& 255}.#{n &&& 255}/#{l}"
  end

  defp format(6, {p, l}, bits) do
    n = p <<< (bits - l)
    words = for i <- 7..0//-1, do: n >>> (i * 16) &&& 0xFFFF
    "#{words |> List.to_tuple() |> :inet.ntoa()}/#{l}"
  end

  @doc "Every dedicated client-IP header (12 §3.3 step 1)."
  @spec dedicated_headers() :: [String.t()]
  def dedicated_headers, do: @presets |> Enum.flat_map(&elem(&1, 1).headers) |> Enum.uniq()

  @doc "The presets that own a dedicated header (empty for `forwarded`, `x-forwarded-for` and custom headers)."
  @spec owners(String.t()) :: [String.t()]
  def owners(header), do: for({name, %{headers: hs}} <- @presets, header in hs, do: name)

  @doc "Geo mapping names (`KET_GEO_HEADERS` values besides `auto`, `off` and `custom`)."
  @spec geo_names() :: [String.t()]
  def geo_names, do: ~w(cloudflare vercel cloudfront fastly)

  @doc "The `[field: header]` mapping of a geo mapping name, or nil."
  @spec geo(String.t() | nil) :: keyword() | nil
  def geo(name), do: Map.get(@geo, name)

  @doc "Whether a mapping's city and region names are percent-encoded."
  @spec percent_encoded?(String.t() | nil) :: boolean()
  def percent_encoded?(name), do: name in @percent_encoded

  @doc "The geo fields a mapping may carry, in display order."
  @spec geo_fields() :: [atom()]
  def geo_fields, do: Keyword.keys(@geo["cloudflare"])
end
