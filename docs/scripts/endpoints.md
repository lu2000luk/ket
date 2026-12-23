# HTTP routes, computed values and incoming webhooks

Three hook families turn a script into an endpoint:

| Family | URL | Called by | Waits for the script |
|---|---|---|---|
| [HTTP routes](#http-routes) `http.route("GET /x").handle` | `/c/v1/fn/<script>/<path>` | your app, with a Ket key | yes: the handler's result is the response |
| [Computed values](#computed-values) `computed.value(key).compute` | `/c/v1/compute/<key>` | your app, with a Ket key | on a cache miss |
| [Incoming webhooks](#incoming-webhooks) `webhooks.incoming(name).receive` | `/i/v1/hooks/<whk_id>` | a third party, with no Ket key | no: Ket answers 202 and runs the handler as a job |

## HTTP routes

```ts
capabilities({ users: "read", kv: "read" });

http.route("GET /credits/:userId").handle = hook({ auth: "sk" }, async (ctx) => {
  const user = await users.get({ appId: ctx.params.userId });
  if (!user) return new Response("unknown user", { status: 404 });
  return { user: ctx.params.userId, credits: (await user.kv.get("credits")) ?? 0 };
});
```

Call it from your backend with a secret key:

```sh
curl "https://ket.example.com/c/v1/fn/billing/credits/u_42" \
  -H "authorization: Bearer ket_sk_…"
```

`billing` is the script's slug; the rest of the path is matched against the script's routes.

### Matching

- Methods: `GET`, `POST`, `PUT`, `PATCH`, `DELETE`. `HEAD` runs the `GET` route and sends no body.
- `:name` segments match one path segment each and land in `ctx.params`. A literal segment beats a `:param`
  segment, left to right.
- A path that only other methods match answers `405` with an `Allow` header. No match at all is `404`.

### The request

`ctx.request` is a standard `Request`; `ctx.query` is its `URLSearchParams`.

```ts
http.route("POST /feedback").handle = hook({ auth: "pk" }, async (ctx) => {
  const body = (await ctx.request.json()) as { text?: string };
  if (!body.text) return new Response("text is required", { status: 400 });
  ctx.log.info("feedback", { from: ctx.auth.kind, length: body.text.length });
  return { ok: true };
});
```

- The body is at most 128 KiB (`413` beyond).
- Headers are an allowlist (`accept`, `accept-language`, `content-type`, `if-match`, `if-none-match`, `origin`,
  `referer`, `user-agent`) plus every `x-*` header. `authorization`, `cookie` and `ket-user-token` never reach
  the script.
- `ctx.auth` is `{ kind: "pk" | "sk", keyId }`. `ctx.user` is the user a valid user token proves, else `null`.

### The response

| Handler returns | Response |
|---|---|
| a `Response` | its status, headers and body |
| a string | `200`, `text/plain` |
| any other JSON value | `200`, `application/json` |
| `undefined` or `null` | `204` |
| throws, times out, or returns something else | `500 script_error` |

The response body is at most 256 KiB, buffered (no streaming). Response headers pass an allowlist
(`cache-control`, `content-disposition`, `content-language`, `content-type`, `etag`, `expires`,
`last-modified`, `location`, `retry-after`, `vary`) plus `x-*`; `set-cookie` and CORS headers are dropped.

### Options

```ts
http.route("GET /me/badges").handle = hook(
  {
    auth: "pk_verified",
    cors: { origins: ["https://app.example.com"], credentials: true },
    rateLimit: { perSecond: 5, burst: 10, by: "user" },
    timeoutMs: 2000,
  },
  async (ctx) => ({ user: ctx.user?.appId ?? null, badges: [] }),
);
```

| Option | Values | Default |
|---|---|---|
| `auth` | `"sk"`: secret keys only (a public key gets `404`, so the route stays hidden); `"pk"`: any key; `"pk_verified"`: a secret key, or a public key with a valid [user token](../recipes/identity-verification/README.md) (`403 identity_unverified` without one) | `"sk"` |
| `cors` | `origins` (exact origins or `"*"`), `credentials`, `expose` | Ket's default `*` |
| `rateLimit` | a token bucket per route and caller on top of the key's own limit: `perSecond`, `burst`, `by` (`"ip"`, `"key"` or `"user"`); empty → `429` with `Retry-After` | none |
| `timeoutMs` | the route's deadline | the [hook reference](../reference/hooks.md) value |

Preflight `OPTIONS` requests are answered by the edge for every route; the `cors` option decides what the actual
response allows. A browser on an origin not in the list gets no CORS grant and cannot read the response.

An HTTP route is a request-path hook: it has a short deadline and the tight [bridge limits](limits.md). Keep
slow work in a job or a `.background` hook.

## Computed values

A computed value is a key your app reads, whose value a script produces on demand and Ket caches.

```ts
capabilities({ kv: "read" });

computed.value("plan_badge", { ttlMs: 300_000 }).compute = async (ctx) => {
  const plan = await ctx.user?.kv.get("plan");
  return plan === "pro" ? "PRO" : null;
};
```

```sh
curl "https://ket.example.com/c/v1/compute/plan_badge" \
  -H "authorization: Bearer ket_pk_…" -H "ket-user-token: $USER_TOKEN"
```

```json
{ "key": "plan_badge", "value": "PRO", "expires_at": "2026-12-12T10:05:00Z", "stale": false }
```

How a read works:

1. Ket checks the key's visibility and the caller (below).
2. A fresh cached result is served as is.
3. Otherwise the hook runs once per environment, key, user and query parameters, even when many nodes miss at
   once, and the result is cached for `ttlMs` (default 60 s).
4. If the hook fails, a stale result is served with `"stale": true`; with none, the answer is
   `503 compute_failed`.

Query parameters arrive in `ctx.params` (at most 32, query string at most 4096 bytes); `ctx.key` is the key.
Values are JSON of at most 64 KiB. `POST /c/v1/compute:batch` with `{"items": [{"key", "params"}]}` reads up to
20 keys in one request.

### Define the key

[`computed.define`](../reference/api/computed/computed.define.md) sets how a key may be read:

| Field | Values |
|---|---|
| `scope` | `global` (one value per environment) or `user` (one per end user); fixed once defined |
| `visibility` | `secret` (secret keys only, the default), `public` (any public key) or `public_verified` (a public key with a valid user token for that user) |
| `ttl_seconds` | the default lifetime of a stored value |
| `webhook` | send `computed.updated` to your outbound webhooks |

A user-scoped key is computed for the user a valid `ket-user-token` proves; one user's value is never served to
another.

### Write values from scripts

Any script can also store values directly, with `capabilities({ computed: "write" })`:

```ts
capabilities({ computed: "write", kv: "read" });

events.event("plan_changed").trigger.background = async (ctx) => {
  if (!ctx.user) return;
  const plan = await ctx.user.kv.get("plan");
  await computed.set("plan_badge", plan === "pro" ? "PRO" : null, { user: ctx.user, ttlMs: 86_400_000 });
};
```

Stored values are served by `/c/v1/values`, the value streams and `computed.updated` webhooks. A key with a
`compute` handler uses the handler on a miss; a key without one serves the stored value, `404` when missing.

## Incoming webhooks

An incoming webhook lets Stripe, GitHub, Slack or any other service call your script. Ket verifies the request
first, stores it, answers `202` and runs your handler as a durable job.

```ts
capabilities({ events: ["purchase"] });

webhooks.incoming("stripe").receive = async (ctx) => {
  const evt = ctx.webhook.json<{ type: string; data: { object: { client_reference_id?: string; amount_total?: number } } }>();
  if (evt.type !== "checkout.session.completed") return;
  const appId = evt.data.object.client_reference_id;
  if (!appId) return;
  await events.trigger("purchase", { user: { appId }, props: { amount: evt.data.object.amount_total ?? 0 } });
};
```

### Create the endpoint

1. **Scripts & automation → Webhooks → Incoming → Add incoming endpoint**, or
   [`incoming_webhooks.create`](../reference/api/webhooks/incoming_webhooks.create.md).
2. **Name** it like the handler: `stripe` above.
3. Pick the **scheme** that verifies the sender: `standard_webhooks`, `stripe`, `github`, `gitlab`, `gitea`,
   `slack`, `shopify`, `twilio`, `jwt`, `basic`, `hmac`, `bearer`, `grafana`, `cap`, `typeform`, `tally`,
   `surveymonkey`, `url_secret`, `docusign`, `dropbox_sign`, `documenso`, `opensign` or `none`. Stripe, Slack, Shopify and Twilio need the provider's signing secret;
   for the others Ket generates one and shows it once.
4. Optional: `allowed_cidrs` (the provider's published address ranges) and `handlers` (only these script slugs
   run for this endpoint).
5. Give the provider the endpoint's URL: `https://<your host>/i/v1/hooks/whk_…`.

### What Ket does with a request

1. A body over 1 MiB is refused (`413`) before anything else.
2. The signature is checked over the raw body. A failure is `401` and only a log row is kept.
3. The body must be UTF-8 text of at most 48 KiB.
4. Ket answers `202 {"status":"accepted"}` and queues the job. A redelivery within the scheme's replay window
   gets the same `202` and no second job.
5. The job runs every `webhooks.receive:<name>` handler of the environment. It is always durable: a failure is
   retried with backoff, then kept as a dead letter (see [Jobs and schedules](jobs-and-schedules.md)).

`ctx.webhook` has `id`, `name`, `receivedAt`, `headers`, the raw `body`, `json()` and `verified` (the scheme that
verified the request). The endpoint page lists every delivery with its outcome;
[`incoming_webhooks.replay`](../reference/api/webhooks/incoming_webhooks.replay.md) runs a stored delivery again.

## Next

- [Identity verification](../recipes/identity-verification/README.md): user tokens for `pk_verified` routes and
  per-user computed values.
- [Test a script](testing.md): run routes and webhook handlers with test input.
