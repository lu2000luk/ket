<!-- ket: aliases=guides/reverse-proxy.md -->
# Running behind a reverse proxy or CDN

Ket needs the real client address on every path of the public listener: per-IP rate limits, API-key IP allowlists,
member sessions, login throttling and audit entries use it, and ingest uses it (plus the CDN's geo headers) for the
country, region and city of events and for the consent region. Behind a proxy that Ket does not trust, every client
shares the proxy's address and country.

Ket trusts a forwarding header only when the TCP peer is a trusted proxy. A request from any other address is
taken at face value: nothing a client sends can change its address. The admin listener (`KET_ADMIN_PORT`) never
reads forwarding headers.

## Settings

| Variable | Default | |
|---|---|---|
| `KET_TRUSTED_PROXIES` | — | IPs, CIDRs and presets: `cloudflare`, `fastly`, `cloudfront`, `vercel`, `akamai`, `railway`, `private` |
| `KET_CLIENT_IP_HEADERS` | `auto` | header order: the presets' own headers, then `forwarded`, then `x-forwarded-for`; or a list |
| `KET_GEO_HEADERS` | `auto` | CDN geo headers: `auto`, `off`, `cloudflare`, `vercel`, `cloudfront`, `fastly`, `custom` |
| `KET_GEO_SOURCE` | `headers_then_geoip` | `geoip` ignores geo headers, `headers` never reads the GeoIP file |
| `KET_GEO_CUSTOM_HEADERS` | — | the `custom` mapping: `country_code=x-geo-country,region_code=x-geo-region,city=x-geo-city` |
| `KET_PROXY_RANGES_AUTO_UPDATE` | `true` | daily refresh of the Cloudflare, Fastly and CloudFront ranges; `false` keeps the bundled list |

The same settings are on **Admin → Network** (`/admin/network`) and in the Ops `proxy_settings.get`,
`proxy_settings.update` and `proxy_settings.refresh_ranges` (REST `GET|PATCH /api/v1/orgs/{org_id}/admin/network`,
MCP, scripts). A variable that is set wins and shows read-only; a change made there reaches every node at once,
without a restart.

`KET_INGEST_TRUSTED_PROXIES` still works as an alias of `KET_TRUSTED_PROXIES` and logs a warning at boot.
`KET_INGEST_REGION_HEADER` / `KET_INGEST_REGION_SUBDIVISION_HEADER` are the country and subdivision of the `custom`
mapping.

## Check the result

`GET /_ket/whoami` (with a dashboard session or any API key) answers with the socket peer, whether it was trusted
and by which preset, the header that gave the client address, the client IP, the scheme and the geo fields:

```sh
curl -s https://ket.example.com/_ket/whoami -H "authorization: Bearer $KET_KEY"
# {"peer":"172.70.1.9","trusted":true,"preset":"cloudflare","header":"cf-connecting-ip",
#  "client_ip":"203.0.113.7","scheme":"https","geo":{"country_code":"DE","city":"Berlin"}}
```

The network page shows the same answer for your own request.

## How the client address is chosen

1. Dedicated headers (`cf-connecting-ipv6`, `cf-connecting-ip`, `true-client-ip`, `fastly-client-ip`,
   `cloudfront-viewer-address`, `x-vercel-forwarded-for`, `x-real-ip`) count only when the peer is in the ranges of
   a preset that owns the header: a request from a Fastly address cannot set `CF-Connecting-IP`. A header no
   active preset owns (you listed it yourself in `KET_CLIENT_IP_HEADERS`) is read from any trusted peer.
   `cf-connecting-ipv6` counts only when `cf-connecting-ip` is a Pseudo IPv4 address (240.0.0.0/4). Fetched CDN
   range lists with a block wider than /8 (IPv4) or /24 (IPv6) are refused and the last good list stays.
2. `Forwarded` (RFC 7239) and then `X-Forwarded-For` are walked from right to left past trusted hops; the first
   address that is not trusted is the client. Entries left of it are client supplied and never used. If every hop
   is trusted, the leftmost one is used. An `unknown` or obfuscated node stops the walk at the last trusted hop
   (counted in `ket_proxy_unknown_client_total`).

The scheme comes from `Forwarded proto=`, `X-Forwarded-Proto` or `CloudFront-Forwarded-Proto` of a trusted peer
and decides `Secure` cookies. Links Ket generates (emails, OAuth redirects, SDK snippets, git clone URLs) always come
from `KET_PUBLIC_URL`, never from `Host` or `X-Forwarded-Host`.

Firewall the origin to the proxy's ranges as well: trusting a CDN does not stop anyone from reaching the origin
directly with forged headers from an address you trust.

## Geolocation

With `KET_GEO_SOURCE=headers_then_geoip`, each geo field the CDN sends wins. Missing fields come from the GeoIP file
only when the GeoIP country equals the header country, so a VPN exit and a CDN country never mix into a wrong city.
Events keep only country, region and city; latitude, longitude, postal code, timezone and continent are shown by
`whoami` and dropped. The environment's privacy settings (`geo_precision`, `$geoip_disable`) apply afterwards.

## Cloudflare

`KET_TRUSTED_PROXIES=cloudflare`. Ket reads `CF-Connecting-IPv6` (Pseudo IPv4 "overwrite" mode) or
`CF-Connecting-IP`, and `True-Client-IP` from the Enterprise managed transform. `CF-IPCountry` is sent by default;
for region and city turn on **Rules → Transform Rules → Managed Transforms → Add visitor location headers**
(`cf-region`, `cf-region-code`, `cf-ipcity`, ...).

Cloudflare Tunnel: the peer is the local `cloudflared`, not a Cloudflare address. Trust it instead and name the
header yourself: `KET_TRUSTED_PROXIES=127.0.0.1`, `KET_CLIENT_IP_HEADERS=cf-connecting-ip`,
`KET_GEO_HEADERS=cloudflare`.

Every kept [request trace](../guides/request-analysis.md#edge-on-cloudflare) also records Cloudflare's ray id and data
center (`CF-Ray`), and `CF-Worker` when a Worker made the request. Ket takes them only from Cloudflare's addresses, so
not through a Tunnel. Cloudflare sends no start time. To see how long a request took to reach Ket, add one:
**Rules → Transform Rules → Modify Request Header**, for all incoming requests, **Set dynamic**, header name
`x-request-start` and this value:

```txt
concat("t=", to_string(http.request.timestamp.sec), ".", substring(concat("00", to_string(http.request.timestamp.msec)), -3))
```

## Fastly

`KET_TRUSTED_PROXIES=fastly`. Fastly passes a `Fastly-Client-IP` a client sent unless your VCL resets it, and sends
no geo headers by default. In `vcl_recv`:

```vcl
set req.http.Fastly-Client-IP = client.ip;
set req.http.fastly-geo-country = client.geo.country_code;
set req.http.fastly-geo-region = client.geo.region;
set req.http.fastly-geo-city = client.geo.city;
```

## Amazon CloudFront

`KET_TRUSTED_PROXIES=cloudfront` (the `CLOUDFRONT_ORIGIN_FACING` ranges). Add an origin request policy with the
headers `CloudFront-Viewer-Address`, `CloudFront-Forwarded-Proto`, `CloudFront-Viewer-Country`,
`CloudFront-Viewer-Country-Region`, `CloudFront-Viewer-Country-Region-Name` and `CloudFront-Viewer-City` (and the
latitude/longitude/postal code/time zone ones if you want `whoami` to show them).

## Vercel

Vercel publishes no IP ranges: `KET_TRUSTED_PROXIES=vercel,<the egress CIDRs you see in whoami>`. Ket reads
`x-vercel-forwarded-for`, then `x-real-ip`, and the `x-vercel-ip-*` geo headers. Whether Vercel forwards those to an
external origin (a rewrite) is not documented: check with `whoami`.

## Akamai

`KET_TRUSTED_PROXIES=akamai,<your Akamai CIDRs>`. Turn on "Send True Client IP Header" and keep "Allow Clients To
Set True Client IP Header" off.

## Railway

On Railway the `railway` preset is on by default (`KET_RAILWAY=off` turns it off). Railway's edge publishes no
address ranges, so the preset trusts every peer outside the private ranges (a container is reached from outside only
through the edge) and never a peer on the project's private network, which could forge the headers. From the edge
Ket reads the client address from `X-Real-IP` and records on each request trace the edge's request id
(`X-Railway-Request-Id`), its region (`X-Railway-Edge`) and the time the request waited between the edge and Ket
(`X-Request-Start`, clamped to 0–15 minutes; a negative value from clock skew stores 0 and marks the root span
`ket.edge.skew`), plus the replica, region and deployment that served it. `request_traces.list` filters on them
(`edge_region`, `min_edge_queue_ms`, `replica_id`, ...), `request_traces.get` opens a request by its Railway request
id, and the trace expression reads `edge.queue_ms`, `edge.region` and `replica.region`
([request analysis](../guides/request-analysis.md)).

## nginx, Caddy, Traefik and Kubernetes ingress

`KET_TRUSTED_PROXIES=private` trusts RFC 1918, CGNAT, ULA and loopback addresses and reads `X-Forwarded-For`; list
the proxy's CIDR instead when it runs on a public address.

- nginx: `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto
  $scheme;`. Let Ket do the walk rather than `real_ip_header` (with `real_ip`, nginx would also need the CDN
  ranges). For streams: `proxy_buffering off; proxy_read_timeout 3600s;` on `/i/`, `/f/`, `/ai/` and `/api/v1/`
  (SSE and WebSockets), plus `proxy_http_version 1.1; proxy_set_header Upgrade $http_upgrade; proxy_set_header
  Connection "upgrade";`.
- Caddy: `reverse_proxy` sets `X-Forwarded-For` and `X-Forwarded-Proto`; behind a CDN add
  `trusted_proxies cloudflare` (or the CIDRs) in Caddy's `servers` block so it keeps the CDN's entry. Caddy does
  not buffer streams.
- Traefik: set `forwardedHeaders.trustedIPs` on the entry point to the CDN ranges in front of it (otherwise Traefik
  replaces the header); responses stream unbuffered.
- Kubernetes ingress-nginx: `use-forwarded-headers: "true"` and `proxy-buffering: "off"` in the controller
  ConfigMap, `KET_TRUSTED_PROXIES` = the pod CIDR (or `private`).
