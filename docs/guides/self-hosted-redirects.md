# Hosting short links on your own domain

Ket serves your [short links and referral links](growth.md) at `<KET_PUBLIC_URL>/l/<slug>` and `/r/<code>`. To put
them on your own domain (`https://go.example.com/spring`), or to keep Ket off the public internet, run the redirect
in your own server or edge function. It asks Ket where a slug or code goes and Ket records the click. Your route then
answers the redirect itself.

## How it works

1. A visitor opens `https://go.example.com/l/spring` on your server.
2. Your route calls `redirects.resolve` with a server key. It passes the slug (or the referral code) and the visitor's
   IP address, user agent, referrer and host.
3. Ket finds the live link, records `$link_click` (or `$referral_click`) for a cookieless daily visitor id and returns
   where to redirect.
4. Your route answers `302` with that `Location`, or `404` when Ket says the link does not exist.

Ket's own `/l` and `/r` keep working, so links you already shared stay valid.

## The API

```http
POST /api/v1/environments/{env_id}/redirects/resolve
Authorization: Bearer ket_sk_...
Content-Type: application/json

{"slug": "spring", "ip": "203.0.113.7", "user_agent": "Mozilla/5.0 ...", "referrer": "https://news.example.org/", "host": "go.example.com"}
```

| Field | | |
|---|---|---|
| `slug` or `code` | one of them | a tracked link's slug, or a referral code (any case) |
| `ip` | required | the visitor's IPv4 or IPv6 address, not your server's |
| `user_agent`, `referrer`, `host` | optional | the visitor's `User-Agent`, `Referer` and `Host` headers; `null` is fine |
| `record` | default `true` | `false` resolves without counting a click: link previews, `HEAD` requests, health checks |

A `200` answer:

```json
{"kind": "link", "location": "https://example.com/pricing?utm_source=newsletter", "status": 302, "cache_control": "private, no-store", "recorded": true, "reason": null, "rule": null}
```

Answer the visitor with `status`, `Location: <location>` and `Cache-Control: <cache_control>`. `recorded` is false
when no click was stored, and `reason` says why:

| `reason` | |
|---|---|
| `filtered` | a [click filter](growth.md#click-filters) matched; `rule` names it (`{"list": "block", "type": "ua", "value": "GPTBot", "preset": "ai_crawlers"}`) and the visit is stored as `$link_click_filtered` or `$referral_click_filtered` |
| `not_requested` | you sent `record: false` |
| `failed` | the analytics write failed |

A filtered or failed click never fails the resolve: always redirect. Ket applies the same filters to its own `/l` and
`/r`, so you need not filter bots in your route. Errors are problem documents (`application/problem+json`):

| Status | `code` | Your route answers |
|---|---|---|
| 404 | `not_found` | 404: unknown, paused, archived or expired, or a link of another environment |
| 400 | `invalid_input` | a bug in your route: both or neither of `slug` and `code`, a bad `ip`, an over-long header |
| 401, 403 | `unauthenticated`, `forbidden` | the key is wrong or lacks `events:write` |
| 429 | `rate_limited` | the key's rate limit |

The same Op is the MCP tool `redirects_resolve` and is callable from scripts. See the
[REST reference](../reference/api/messaging/redirects.resolve.md).

## The key

Create a server key (`sk`) for the environment with the single scope `events:write` (**Settings → API keys**, or the
`keys.create` Op). Keep it on the server: never put it in browser code. A key resolves only its own environment's
links and codes.

## Show your URLs in Ket

Under **Links → Link domains** (the `links.settings_update` Op), set:

- `links_base_url`, e.g. `https://go.example.com/l`: Ket shows short links as `<base>/<slug>`.
- `referrals_base_url`, e.g. `https://go.example.com/r`: `referrals.code` returns share links as `<base>/<code>`.

Empty or `null` goes back to Ket's own URLs. These settings only change the URLs Ket shows, so make your routes match
them. The examples below serve `/l/<slug>` and `/r/<code>`.

## Forwarding the visitor

The click is counted for a visitor id that is a hash of IP, user agent and host with a daily salt, and the IP also
gives the click its country. So send the visitor's real address:

- Behind a proxy or CDN, take it from the header your platform sets (`CF-Connecting-IP`, `X-Real-IP`, the first
  `X-Forwarded-For` entry from a trusted proxy) or let your framework do it (Express `trust proxy`, Rails
  `remote_ip`, uvicorn `--proxy-headers`, Plug `RemoteIp`). Never trust `X-Forwarded-For` from the open internet.
- Send `user_agent`, `referrer` and `host` as the visitor sent them. Without them, visitors behind one IP look like
  one visitor.

## Caching

- Never cache the redirect itself. Answer with the `cache_control` Ket returns (`private, no-store`). A cached 302
  sends later visitors on without reaching your route, so their clicks are lost and changes to the link do not
  apply.
- Ket caches the lookup per node and drops it when a link changes, so you do not need your own cache.
- You may cache `slug → location` in your server for a short TTL (seconds to minutes) only if you accept losing the
  clicks served from that cache, and redirects that stay on a link's old destination (or after it is archived) for
  up to the TTL.
- On a timeout or a `5xx` you may send visitors to a fallback page instead of an error. That click is not counted.

## Examples

Each example reads `KET_URL` (your Ket public URL), `KET_ENV_ID` and `KET_REDIRECT_KEY` from the environment. Each
answers 302 with Ket's `Location` and `Cache-Control`, 404 for an unknown link, and 502 when Ket cannot answer (2 s
timeout).

### Any `fetch` runtime: Next.js, Cloudflare Workers, Deno, Bun

One function, used by the four adapters below:

```ts
// ket-redirect.ts
export type KetEnv = { KET_URL: string; KET_ENV_ID: string; KET_REDIRECT_KEY: string };

export async function ketRedirect(req: Request, ip: string | null | undefined, env: KetEnv) {
  const url = new URL(req.url);
  const m = url.pathname.match(/\/(l|r)\/([A-Za-z0-9_-]+)\/?$/);
  if (!m) return new Response("Not found", { status: 404 });
  try {
    const res = await fetch(
      `${env.KET_URL}/api/v1/environments/${env.KET_ENV_ID}/redirects/resolve`,
      {
        method: "POST",
        headers: {
          authorization: `Bearer ${env.KET_REDIRECT_KEY}`,
          "content-type": "application/json",
        },
        body: JSON.stringify({
          [m[1] === "l" ? "slug" : "code"]: m[2],
          ip,
          user_agent: req.headers.get("user-agent"),
          referrer: req.headers.get("referer"),
          host: url.hostname,
          record: req.method !== "HEAD",
        }),
        signal: AbortSignal.timeout(2000),
      },
    );
    if (res.status === 200) {
      const out = await res.json();
      return new Response(null, {
        status: out.status,
        headers: { location: out.location, "cache-control": out.cache_control },
      });
    }
    return new Response(null, { status: res.status === 404 ? 404 : 502 });
  } catch {
    return new Response(null, { status: 502 });
  }
}
```

**Next.js (App Router)**: a route handler in `app/l/[slug]/route.ts`, and the same file in `app/r/[code]/route.ts`.

```ts nocheck Next.js route types and the shared helper file
import type { NextRequest } from "next/server";
import { type KetEnv, ketRedirect } from "@/lib/ket-redirect";

export function GET(req: NextRequest) {
  const ip =
    req.headers.get("x-real-ip") ?? req.headers.get("x-forwarded-for")?.split(",")[0]?.trim();
  return ketRedirect(req, ip, process.env as unknown as KetEnv);
}
```

**Cloudflare Workers, Deno and Bun**: one entry file per runtime. On Workers, route `go.example.com/*` to the
worker, store the key with `wrangler secret put KET_REDIRECT_KEY`, and set `KET_URL` and `KET_ENV_ID` as vars.

```ts nocheck Workers, Deno and Bun runtime globals
// Cloudflare Worker (worker.ts)
import { type KetEnv, ketRedirect } from "./ket-redirect";

export default {
  fetch: (req, env) => ketRedirect(req, req.headers.get("cf-connecting-ip"), env),
} satisfies ExportedHandler<KetEnv>;

// Deno (main.ts; import "./ket-redirect.ts")
Deno.serve((req, info) =>
  ketRedirect(req, info.remoteAddr.hostname, Deno.env.toObject() as KetEnv),
);

// Bun (server.ts)
Bun.serve({
  port: 3000,
  fetch: (req, server) => ketRedirect(req, server.requestIP(req)?.address, process.env as KetEnv),
});
```

### Node.js (Express)

```js
import express from "express";

const KET = `${process.env.KET_URL}/api/v1/environments/${process.env.KET_ENV_ID}/redirects/resolve`;
const app = express();
app.set("trust proxy", "loopback"); // your proxies, so req.ip is the visitor

async function resolve(key, req, res) {
  try {
    const r = await fetch(KET, {
      method: "POST",
      headers: {
        authorization: `Bearer ${process.env.KET_REDIRECT_KEY}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({
        ...key,
        ip: req.ip,
        user_agent: req.get("user-agent"),
        referrer: req.get("referer"),
        host: req.hostname,
      }),
      signal: AbortSignal.timeout(2000),
    });
    if (r.status !== 200) return res.sendStatus(r.status === 404 ? 404 : 502);
    const out = await r.json();
    res.set("cache-control", out.cache_control).redirect(out.status, out.location);
  } catch {
    res.sendStatus(502);
  }
}

app.get("/l/:slug", (req, res) => resolve({ slug: req.params.slug }, req, res));
app.get("/r/:code", (req, res) => resolve({ code: req.params.code }, req, res));
app.listen(3000);
```

### Rust (axum)

`Cargo.toml`: `axum = "0.8"`, `tokio = { version = "1", features = ["full"] }`,
`reqwest = { version = "0.12", features = ["json"] }`, `serde_json = "1"`.

```rust
use axum::{
    extract::{ConnectInfo, Path, State},
    http::{header, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use serde_json::{json, Value};
use std::{env, net::SocketAddr, time::Duration};

#[derive(Clone)]
struct Ket {
    http: reqwest::Client,
    url: String,
    key: String,
}

async fn link(s: State<Ket>, Path(slug): Path<String>, a: ConnectInfo<SocketAddr>, h: HeaderMap) -> Response {
    resolve(s, json!({ "slug": slug }), a, h).await
}

async fn referral(s: State<Ket>, Path(code): Path<String>, a: ConnectInfo<SocketAddr>, h: HeaderMap) -> Response {
    resolve(s, json!({ "code": code }), a, h).await
}

async fn resolve(State(ket): State<Ket>, mut body: Value, ConnectInfo(addr): ConnectInfo<SocketAddr>, h: HeaderMap) -> Response {
    let get = |name| h.get(name).and_then(|v| v.to_str().ok()).map(str::to_owned);
    body["ip"] = json!(addr.ip().to_string()); // behind a proxy: the visitor's address from its header
    body["user_agent"] = json!(get(header::USER_AGENT));
    body["referrer"] = json!(get(header::REFERER));
    body["host"] = json!(get(header::HOST));

    match ket.http.post(&ket.url).bearer_auth(&ket.key).json(&body).send().await {
        Ok(res) if res.status() == StatusCode::OK => match res.json::<Value>().await {
            Ok(out) => (
                StatusCode::FOUND,
                [
                    (header::LOCATION, out["location"].as_str().unwrap_or("/").to_owned()),
                    (header::CACHE_CONTROL, out["cache_control"].as_str().unwrap_or("no-store").to_owned()),
                ],
            )
                .into_response(),
            Err(_) => StatusCode::BAD_GATEWAY.into_response(),
        },
        Ok(res) if res.status() == StatusCode::NOT_FOUND => StatusCode::NOT_FOUND.into_response(),
        _ => StatusCode::BAD_GATEWAY.into_response(),
    }
}

#[tokio::main]
async fn main() {
    let ket = Ket {
        http: reqwest::Client::builder().timeout(Duration::from_secs(2)).build().unwrap(),
        url: format!(
            "{}/api/v1/environments/{}/redirects/resolve",
            env::var("KET_URL").unwrap(),
            env::var("KET_ENV_ID").unwrap()
        ),
        key: env::var("KET_REDIRECT_KEY").unwrap(),
    };
    let app = Router::new()
        .route("/l/{slug}", get(link))
        .route("/r/{code}", get(referral))
        .with_state(ket);
    let listener = tokio::net::TcpListener::bind("0.0.0.0:3000").await.unwrap();
    axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>())
        .await
        .unwrap();
}
```

### Go (net/http)

Go 1.22 or later, standard library only.

```go
package main

import (
	"bytes"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"time"
)

var (
	ketURL = os.Getenv("KET_URL") + "/api/v1/environments/" + os.Getenv("KET_ENV_ID") + "/redirects/resolve"
	client = &http.Client{Timeout: 2 * time.Second}
)

func resolve(w http.ResponseWriter, r *http.Request, field, value string) {
	ip, _, _ := net.SplitHostPort(r.RemoteAddr) // behind a proxy: the visitor's address from its header
	body, _ := json.Marshal(map[string]any{
		field: value, "ip": ip, "user_agent": r.UserAgent(), "referrer": r.Referer(), "host": r.Host,
	})
	req, _ := http.NewRequestWithContext(r.Context(), http.MethodPost, ketURL, bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+os.Getenv("KET_REDIRECT_KEY"))
	req.Header.Set("Content-Type", "application/json")
	res, err := client.Do(req)
	if err != nil {
		http.Error(w, "redirect unavailable", http.StatusBadGateway)
		return
	}
	defer res.Body.Close()

	var out struct {
		Location     string `json:"location"`
		Status       int    `json:"status"`
		CacheControl string `json:"cache_control"`
	}
	switch {
	case res.StatusCode == http.StatusOK && json.NewDecoder(res.Body).Decode(&out) == nil:
		w.Header().Set("Cache-Control", out.CacheControl)
		http.Redirect(w, r, out.Location, out.Status)
	case res.StatusCode == http.StatusNotFound:
		http.NotFound(w, r)
	default:
		http.Error(w, "redirect unavailable", http.StatusBadGateway)
	}
}

func main() {
	http.HandleFunc("GET /l/{slug}", func(w http.ResponseWriter, r *http.Request) {
		resolve(w, r, "slug", r.PathValue("slug"))
	})
	http.HandleFunc("GET /r/{code}", func(w http.ResponseWriter, r *http.Request) {
		resolve(w, r, "code", r.PathValue("code"))
	})
	http.ListenAndServe(":3000", nil)
}
```

### Elixir (Plug, Phoenix)

With [Req](https://hex.pm/packages/req). In Phoenix, mount it with `forward "/go", MyAppWeb.Redirector` in your
router (the links are then `/go/l/<slug>`). Behind a proxy, set `conn.remote_ip` with a plug such as `RemoteIp`.

```elixir
defmodule MyAppWeb.Redirector do
  use Plug.Router

  plug :match
  plug :dispatch

  get "/l/:slug", do: resolve(conn, %{slug: slug})
  get "/r/:code", do: resolve(conn, %{code: code})
  match _, do: send_resp(conn, 404, "")

  defp resolve(conn, key) do
    body =
      Map.merge(key, %{
        ip: conn.remote_ip |> :inet.ntoa() |> to_string(),
        user_agent: header(conn, "user-agent"),
        referrer: header(conn, "referer"),
        host: conn.host
      })

    url =
      "#{System.fetch_env!("KET_URL")}/api/v1/environments/#{System.fetch_env!("KET_ENV_ID")}/redirects/resolve"

    case Req.post(url,
           json: body,
           auth: {:bearer, System.fetch_env!("KET_REDIRECT_KEY")},
           receive_timeout: 2_000
         ) do
      {:ok, %{status: 200, body: %{"location" => location, "cache_control" => cc, "status" => status}}} ->
        conn
        |> put_resp_header("location", location)
        |> put_resp_header("cache-control", cc)
        |> send_resp(status, "")

      {:ok, %{status: 404}} ->
        send_resp(conn, 404, "")

      _ ->
        send_resp(conn, 502, "")
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()
end
```

### Ruby (Rack, Rails)

One helper, standard library only:

```ruby
# lib/ket_redirects.rb
require "json"
require "net/http"

module KetRedirects
  URL = URI("#{ENV.fetch("KET_URL")}/api/v1/environments/#{ENV.fetch("KET_ENV_ID")}/redirects/resolve")

  # => [status, location, cache_control]; location is nil unless the status is a redirect
  def self.resolve(key, ip:, user_agent:, referrer:, host:)
    body = key.merge(ip: ip, user_agent: user_agent, referrer: referrer, host: host).to_json
    res = Net::HTTP.start(URL.host, URL.port, use_ssl: URL.scheme == "https", open_timeout: 2, read_timeout: 2) do |http|
      http.post(URL.path, body, "Authorization" => "Bearer #{ENV.fetch("KET_REDIRECT_KEY")}",
                                "Content-Type" => "application/json")
    end
    return [res.code == "404" ? 404 : 502, nil, nil] unless res.code == "200"

    out = JSON.parse(res.body)
    [out["status"], out["location"], out["cache_control"]]
  rescue StandardError
    [502, nil, nil]
  end
end
```

**Rack** (`config.ru`):

```ruby
require_relative "lib/ket_redirects"

run lambda { |env|
  req = Rack::Request.new(env)
  key = case req.path_info
        when %r{\A/l/([A-Za-z0-9_-]+)\z} then { slug: Regexp.last_match(1) }
        when %r{\A/r/([A-Za-z0-9_-]+)\z} then { code: Regexp.last_match(1) }
        end
  next [404, {}, []] unless key

  status, location, cache_control = KetRedirects.resolve(
    key, ip: req.ip, user_agent: req.user_agent, referrer: req.referer, host: req.host
  )
  location ? [status, { "location" => location, "cache-control" => cache_control }, []] : [status, {}, []]
}
```

**Rails**:

```ruby
# config/routes.rb
get "/l/:slug", to: "redirects#show"
get "/r/:code", to: "redirects#show"

# app/controllers/redirects_controller.rb
class RedirectsController < ActionController::API
  def show
    key = params[:slug] ? { slug: params[:slug] } : { code: params[:code] }
    status, location, cache_control = KetRedirects.resolve(
      key, ip: request.remote_ip, user_agent: request.user_agent, referrer: request.referer, host: request.host
    )
    return head(status) unless location

    response.headers["Cache-Control"] = cache_control
    redirect_to location, status: status, allow_other_host: true
  end
end
```

### Python (FastAPI)

With [httpx](https://www.python-httpx.org/). Behind a proxy, run uvicorn with `--proxy-headers
--forwarded-allow-ips=<your proxies>` so `request.client.host` is the visitor.

```python
import os

import httpx
from fastapi import FastAPI, Request, Response
from fastapi.responses import RedirectResponse

KET = f"{os.environ['KET_URL']}/api/v1/environments/{os.environ['KET_ENV_ID']}/redirects/resolve"
client = httpx.AsyncClient(
    timeout=2, headers={"Authorization": f"Bearer {os.environ['KET_REDIRECT_KEY']}"}
)
app = FastAPI()


async def resolve(key: dict, request: Request) -> Response:
    body = key | {
        "ip": request.client.host if request.client else None,
        "user_agent": request.headers.get("user-agent"),
        "referrer": request.headers.get("referer"),
        "host": request.url.hostname,
    }
    try:
        res = await client.post(KET, json=body)
    except httpx.HTTPError:
        return Response(status_code=502)
    if res.status_code != 200:
        return Response(status_code=404 if res.status_code == 404 else 502)
    out = res.json()
    return RedirectResponse(
        out["location"], status_code=out["status"], headers={"Cache-Control": out["cache_control"]}
    )


@app.get("/l/{slug}")
async def link(slug: str, request: Request) -> Response:
    return await resolve({"slug": slug}, request)


@app.get("/r/{code}")
async def referral(code: str, request: Request) -> Response:
    return await resolve({"code": code}, request)
```

### PHP

Plain PHP with curl. Route `/l/*` and `/r/*` to this file in your web server.

```php
<?php
$path = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
if (!preg_match('#/(l|r)/([A-Za-z0-9_-]+)/?$#', $path, $m)) {
    http_response_code(404);
    exit;
}

$ch = curl_init(getenv('KET_URL') . '/api/v1/environments/' . getenv('KET_ENV_ID') . '/redirects/resolve');
curl_setopt_array($ch, [
    CURLOPT_POST => true,
    CURLOPT_RETURNTRANSFER => true,
    CURLOPT_TIMEOUT => 2,
    CURLOPT_HTTPHEADER => [
        'Authorization: Bearer ' . getenv('KET_REDIRECT_KEY'),
        'Content-Type: application/json',
    ],
    CURLOPT_POSTFIELDS => json_encode([
        ($m[1] === 'l' ? 'slug' : 'code') => $m[2],
        'ip' => $_SERVER['REMOTE_ADDR'], // behind a proxy: the visitor's address from its header
        'user_agent' => $_SERVER['HTTP_USER_AGENT'] ?? null,
        'referrer' => $_SERVER['HTTP_REFERER'] ?? null,
        'host' => $_SERVER['HTTP_HOST'] ?? null,
    ]),
]);
$res = curl_exec($ch);
$status = curl_getinfo($ch, CURLINFO_RESPONSE_CODE);

if ($status === 200) {
    $out = json_decode($res, true);
    header('Cache-Control: ' . $out['cache_control']);
    header('Location: ' . $out['location'], true, $out['status']);
} else {
    http_response_code($status === 404 ? 404 : 502);
}
```
