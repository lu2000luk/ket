defmodule Ket.Proxy.Presets do
  @moduledoc """
  The `KET_TRUSTED_PROXIES` presets (12 §3.2): where each one's ranges come from, the client-IP headers it owns
  (§3.3) and its CDN geo header mapping (§3.4).

  Ranges: `:fetched` (Cloudflare, Fastly, CloudFront: `Ket.Proxy.Ranges`, refreshed daily, bundled snapshot),
  `:listed` (Vercel and Akamai publish none: the CIDRs listed next to the preset are its ranges) or a fixed list
  (`private`: RFC 1918, CGNAT, ULA and loopback, for a local nginx/Caddy/Traefik/ingress).
  """

  @private ~w(10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 127.0.0.0/8 fc00::/7 ::1/128)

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
  def get(name), do: elem(List.keyfind(@presets, name, 0, {nil, nil}), 1)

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
