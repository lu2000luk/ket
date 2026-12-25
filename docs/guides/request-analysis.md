# Request analysis

Every request to Ket's public listener gets an id, and Ket records a timing trace of it: the router, auth, scripts on
the request path, the AI proxy's routing and upstream call, database queries, and the work done after the client got
its answer. At the end of the request Ket decides whether to keep the trace (errors always, the rest by your
expression and percentage). Kept requests show in **Requests** (sidebar Reliability) as a list and open as a
flamegraph.

## Request ids and headers

Every public response, including errors, 404s, 503s and streams, carries:

| Header | Value |
|---|---|
| `ket-request-id` | `req_…` (on the AI listener `/ai/` the AI request id `air_…`: the same 128-bit value, so `air_X` and `req_X` name the same request) |
| `x-request-id` | your own `x-request-id` when you sent a valid one (1–128 characters of `A-Za-z0-9._:-`), else the `req_` id |
| `traceresponse` | `00-<trace id>-<Ket's root span id>-<flags>` ([W3C Trace Context Level 2](https://www.w3.org/TR/trace-context-2/)); flags `01` while the request is recorded (it may still be dropped at the end) |

CORS exposes all three to browsers. The `req_` id is also the `request_id` of problem+json errors, the logger
metadata, audit entries, ClickHouse `query_id` and `log_comment`, script invocations and the id in dashboard error
toasts. Quote it when you report a problem.

Incoming trace context: a valid `traceparent` (version `00`, lowercase, non-zero ids) is adopted, so Ket's spans join
your distributed trace and show next to your own spans in **Traces** ([OpenTelemetry](opentelemetry.md)); `tracestate`
is kept up to 512 bytes. Invalid values are ignored. Without one, the trace id is derived from the `req_` id. Ket sends
`traceparent` on to AI providers and script invocations.

The incoming sampled flag never forces storage (end users are untrusted). A caller authenticated with a secret key,
a personal or service access token (`pat`, `sat`) or a dashboard session may send `ket-trace: force` to keep its
request regardless of the settings below; other callers' `force` is ignored.

## Settings

Per environment (`request_trace_settings.get` / `update`, or **Requests → Settings**), plus one instance-level set for
requests without an env (sign-in, OAuth, instance Ops: `request_trace_settings.get_instance` / `update_instance`,
instance admins, **Admin → Requests → Settings**).

| Setting | Default | Meaning |
|---|---|---|
| `enabled` | `true` | off: nothing is recorded for the env |
| `percent` | 5 on production envs, 100 on others, 0 for the instance set | share of matching requests kept, 0–100 with two decimals |
| `expression` | empty (= every request) | a [KEX](#expressions) boolean a request must satisfy to be kept |
| `ttl_days` | 7 | 1–90: how long kept traces stay |
| `always_keep_errors` | `true` | keep 5xx answers, failed spans and script errors whatever `percent` and `expression` say |
| `slow_ms` | none | keep requests slower than this like errors |
| `record_ratio` | 1.0 | share of requests recorded at all (head pre-filter, for very high request rates) |
| `max_per_s` | 20 | kept traces per second per env per node (burst 5×) |
| `max_spans` | 512 | 64–2048 spans per trace; beyond it repeated spans merge into aggregates |
| `capture` | `{db_statements: true, script_logs: true}` | store app-DB statement templates; attach script log lines as span events |

Node-wide: `KET_TRACES=off` turns recording off on a node (kill switch); `KET_TRACES_MAX_PER_S` (default 200) caps
kept traces per second per node.

### How the keep decision is made

At the end of each request, in this order:

1. `enabled` off or `KET_TRACES=off`: drop.
2. `ket-trace: force` from an allowed caller: keep (`forced`).
3. An error (with `always_keep_errors`) or slower than `slow_ms`: keep (`error`, `slow`).
4. The expression is false: drop.
5. Percentage: a hash of the trace id decides (`sampled`), so every service and Ket node of one distributed trace
   decides the same way.
6. Over the write budget (`max_per_s`, the node cap, or the ingest WAL above half full): drop. Traces are dropped
   before anything else is slowed down.

`record_ratio` below 1 skips recording for the rest with the same trace-id hash at the start; such a request that
ends in an error still keeps a root-only trace (`partial`). An expression that only allows some request types (a
top-level `request.type == "ai"`, or the same over `request.method`, `request.route` or `request.op`) makes requests
of other types record only their root, so an AI-only expression costs ingest nothing.

Each kept trace's `trace.decide` span says why it was kept (`keep_reason`). Prometheus counts decisions in
`ket_trace_decisions_total{decision, reason}`, expression errors in `ket_trace_expr_errors_total`, write drops in
`ket_trace_write_dropped_total` and truncated traces in `ket_trace_truncated_total`.

## Expressions

The keep expression is KEX, the expression language of flags and AI routing rules, over the variables below.
`request_trace_settings.update` compiles it and rejects errors with their line and column; the editor autocompletes
the variables (`request_trace_settings.variables`) and **Test** (`request_trace_settings.test`) runs it against the
last 24 hours' kept requests or against sample variable maps you give, returning which match and the values it read.

```text
request.type == "ai" && response.duration_ms > 3000
response.status >= 500 || scripts.errors > 0
geo.country in ["IT", "DE"] && request.hour >= 9
"scr_01jf3s8m4kq2t9x7n4k5m3w2ab" in scripts.ids
request.ip.inCidr("10.0.0.0/8")
auth.kind == "sk" && request.op.startsWith("flags.")
ai.cache == "miss" && ai.ttft_ms > 1500
```

| Variable | Type | Value |
|---|---|---|
| `request.id` | string | `req_…` |
| `request.type` | string | `ingest`, `flags`, `ofrep`, `computed`, `ai`, `api`, `mcp`, `git`, `otlp`, `webhook`, `objects`, `oauth`, `other` |
| `request.route` | string | route template, e.g. `/ai/v1/chat/completions`, `/api/v1/flags/{key}` |
| `request.listener` | string | `public` (the admin port is never traced) or `otlp_grpc` |
| `request.method` | string | HTTP method |
| `request.op` | string | Op name of an API or MCP call, else `""` |
| `request.time` | number | start, epoch ms |
| `request.hour`, `request.weekday` | number | 0–23 and 1–7 (ISO, Monday = 1), UTC |
| `request.ip` | string | client IP after the [trusted-proxy rules](../hosting/reverse-proxy.md); `request.ip.inCidr("…")` |
| `request.user_agent` | string | User-Agent header |
| `request.bytes_in` | number | request body bytes |
| `request.sdk` | string | SDK name/version the request names, else `""` |
| `response.status` | number | HTTP status |
| `response.error_code` | string | Ket error code or provider error class, `""` when none |
| `response.duration_ms`, `response.ttfb_ms` | number | root start to the last / first byte sent to the client |
| `response.post_ms` | number | work after the response so far |
| `response.bytes_out` | number | response body bytes |
| `response.streamed`, `response.client_aborted` | bool | streamed answer; the client left before the end |
| `geo.country`, `geo.region`, `geo.city`, `geo.continent` | string | from CDN headers or GeoIP ([reverse proxy guide](../hosting/reverse-proxy.md)); computed even when the env drops IPs |
| `geo.asn` | number | autonomous system number |
| `edge.kind`, `edge.region` | string | the edge the request came through (`railway`) and its region; null without a trusted edge ([reverse proxy guide](../hosting/reverse-proxy.md)) |
| `edge.queue_ms` | number | time between the edge and Ket's start (`X-Request-Start`), clamped to 0–15 min, e.g. `edge.queue_ms > 200` |
| `replica.id`, `replica.region` | string | the Railway replica that served the request; null off Railway |
| `auth.kind` | string | `pk`, `sk`, `pat`, `sat`, `vk`, `session`, `oauth`, `none` |
| `auth.key_id`, `auth.member_id` | string | `key_…`, `mem_…` or `""` |
| `user.id`, `user.app_id`, `user.verified` | string, string, bool | the end user the request names |
| `env.id`, `env.kind`, `project.id` | string | `env.kind`: `production`, `staging`, `development`, `custom` |
| `ai.model`, `ai.alias`, `ai.provider`, `ai.upstream_model` | string | requested model, resolved alias, provider, served model |
| `ai.cache` | string | `hit`, `miss`, `bypass`, `semantic` |
| `ai.attempts`, `ai.input_tokens`, `ai.output_tokens`, `ai.cost_micros`, `ai.ttft_ms` | number | |
| `scripts.ids`, `scripts.hooks` | list | `scr_` ids and hook ids that ran on the request path |
| `scripts.count`, `scripts.errors`, `scripts.max_ms` | number | invocations, of those errors and timeouts, the slowest |
| `scripts.chain_id`, `scripts.grouped` | string, bool | the request's script chain and whether it ran grouped in one worker |
| `cache.hits` | list | caches that answered: `flags_snapshot`, `kex`, `vault`, `bundle`, `ai_response`, `shard_profile` |
| `trace.span_count`, `trace.error_count` | number | spans recorded, spans that failed |

A variable the request does not have is `null` (the AI variables on an ingest request), and a comparison with `null`
is false. A runtime error is false; evaluation stops after 10 000 steps (false). An expression that errors more than
100 times a minute is switched off for 10 minutes (only errors and forced requests are kept meanwhile) and the
settings page says so. A stored expression that no longer compiles keeps nothing by expression.

## The Requests view

- **`/requests`**: the last kept requests: time, type, method and route, status, duration, TTFB, user, model, error
  code, keep reason. Filters (type, status class, slower than, kept because, linked to, errors, plus route, model,
  provider, user, key, script and Op) and the time range live in the URL; live mode refreshes every 5 s. Paste a
  `req_…`, `air_…`, 32-hex trace id or your own `x-request-id` into the id box to open it.
- **`/admin/requests`**: the same for requests without an env, for instance admins.
- The same reads are Ops: `request_traces.list` (paged, default range the last 24 h) and `request_traces.get` (by any
  of those ids; `format: "tree"` returns a compact indented text tree, which is what the agent reads to explain
  where the time went), and `request_traces.list_instance` / `get_instance`.

### Reading the flamegraph

The detail page shows a facts header (status, duration, TTFB, post-response time, type, route, user, key, model,
node, keep reason), chips for linked records, and the trace as a **flamegraph** or a **waterfall**
(`?view=waterfall`).

- The root is on top; x is time, a box's width is its duration, children sit under their parent.
- The **critical path** is highlighted: from the root, the chain of children that decided when each parent ended.
  Shortening anything off that path does not make the request faster.
- The **response sent** marker is where the client got its last byte; boxes after it are hatched: post-response work
  (logging, cache writes, a drained AI stream after the client left). It costs capacity, not the client's latency.
- **Cached** spans (compiled KEX from the snapshot, vault key cache, script bundle, AI response cache, flag
  snapshot) are lighter.
- **Aggregate** boxes stand for many repeats (stream chunks, events of a batch, flag evaluations): the label shows the
  count; the drawer shows the count, the total and the longest one.
- Keys: `j`/`k` or arrows move between spans, `Enter` opens one, `z` zooms to it, `f` fits, double click zooms. The
  drawer shows start offset, duration, self time, attributes, events and log lines, OTel links and, on the root,
  follow-up work (`.background` hooks and jobs the request started, which run later and link back to it).
- **Copy span tree** copies the text tree for an issue or a chat.

Typical span names: `ket.route`; AI `ai.auth`, `ai.parse`, `ai.route` (with `ai.route.<stage>`, `kex.compile`,
`kex.vars`, `kex.eval`), `ai.budgets`, `ai.cache`, `ai.credentials`, `ai.upstream` (`net.connect`, `http.send`,
`http.ttfb`, `ai.stream`, `ai.forward`, `ai.drain`), `ai.observe`, `ai.cleanup`; scripts `script.resolve`,
`script <slug> <hook>` (`script.isolate`, `script.invoke` with one `bridge <op>` per bridge call and the script's own
`utils.trace` spans, `script.result`, `script.validate`); ingest `ingest.read`, `ingest.auth`, `ingest.decode`,
`ingest.consent`, `ingest.enrich`, `ingest.hooks`, `ingest.wal_append`, `ingest.fan_out`; flags `flags.snapshot`,
`flags.evaluate`; Ops `ops.authz`, `ops.run <op>`, `db.query`, `analytics.query`, `audit.write`; `mcp.call <tool>`;
`git.auth`, `git.upload_pack`, `git.receive_pack`; `webhooks.enqueue`, `crashes.accept`; and `trace.decide` last.

### Spans from your scripts

Scripts add their own spans inside `script.invoke` (at most 16 attributes per span, values up to 1 KiB; a thrown error
marks the span failed and is rethrown). No capability is needed, and outside a recorded request the calls do nothing:

```ts
declare function loadPlan(user: string): Promise<{ tier: string }>;
declare const user: string, key: string;

const plan = await utils.trace.span("load-plan", () => loadPlan(user), { tier: "pro" });
utils.trace.event("cache-miss", { key });
console.log(utils.trace.requestId); // "req_…" on a request, else null
```

## Edge on Railway

When Ket runs on Railway ([Running Ket on Railway](../hosting/railway.md)), every request that came through
Railway's edge records the edge's request id, its region and the time it waited between the edge and Ket, plus the
replica, region and deployment that served it. The headers are trusted only from the edge
([reverse proxy guide](../hosting/reverse-proxy.md#railway)).

- **Edge section.** The request detail shows, under the facts, the status the client got at the edge next to Ket's
  status (a warning when they differ: the client got the edge's), the time at the edge, upstream, in Ket and queued
  as one bar, the edge region, the replica (a chip that opens its node), the deployment, protocols, bytes, upstream
  address and errors, and **Open in Railway**. These come from Railway's HTTP log of the request, which Ket reads
  with a Railway connection when you open the request or, with edge sync, every minute. A request whose log is not
  indexed yet, or is past Railway's log retention, shows "Edge log not available".
- **Waterfall.** The waterfall draws an **edge** bar above Ket's root with the queue and upstream time nested in it.
  With Railway tracing on, Railway's real edge spans (and spans of other Railway services in the same trace)
  replace it. Edge time is not CPU time, so the flamegraph shows Ket's spans only.
- **Filters.** `/requests` filters by replica, replica region and edge region, and, from the HTTP logs, by edge
  status (2xx–5xx) and **Edge only**: requests that failed at the edge and never reached Ket (502s during a deploy,
  upstream connect errors, edge timeouts). Columns replica and edge region are hidden by default. An edge-only row
  opens a detail with the HTTP log only.
- **Cross-node spans.** A span that ran on another node (a shard owner call) carries a chip with that replica's
  region and short id.
- **Ops.** `request_traces.list` filters `edge_kind`, `edge_request_id`, `edge_region`, `min_edge_queue_ms`,
  `replica_id`, `replica_region` and `deployment_id`; `request_traces.get` opens a request by its Railway request id
  and returns the `edge` field (`http_log`, `spans_imported`, `console_url`). `railway_edge.list` and
  `railway_edge.http_log` read the stored HTTP logs (`railway_edge.list_instance` and
  `railway_edge.http_log_instance` for requests without an env).
- **Keep expressions** read `edge.queue_ms`, `edge.region`, `replica.id` and `replica.region`, so "keep requests that
  waited more than 200 ms at the edge" is `edge.queue_ms > 200`.

## Edge on Cloudflare

Behind Cloudflare with `KET_TRUSTED_PROXIES=cloudflare` ([setup](../hosting/reverse-proxy.md#cloudflare)), a request
records its ray id and data center. Paste a ray id, with or without its `-FRA`, into the id box on `/requests` to open
the request. What else you see depends on what Cloudflare sends to Ket ([Cloudflare guide](cloudflare.md)). While nothing
does, `/requests` and the Edge section offer **Connect Cloudflare**:

| Sent to Ket | On the request |
|---|---|
| nothing | the ray id and the data center |
| Logpush `http_requests` | status at the edge and at the origin, cache, bytes, TLS, time at the edge, the Worker and the security rule; a **cloudflare.edge** bar in the waterfall |
| Logpush `firewall_events` | the security action and the rule, also for requests that never reached Ket |
| Worker traces | the Worker's spans in the waterfall, in place of the bar, and its outcome, CPU and wall time |
| Worker logs, or Logpush `workers_trace_events` | the Worker's `console` lines in the **Logs** view, next to your scripts' log lines |

- **How a Worker finds its request.** By trace id when the Worker sent `traceparent`: its span is then the parent of
  Ket's. Else by ray id, within 120 seconds of the request (`KET_CLOUDFLARE_JOIN_WINDOW_S`). A Worker that calls Ket
  runs under the ray id of the request that started it, so `@ket/js/edge` sends that one as `ket-edge-ray` and Ket links
  it. Without the SDK the `http_requests` row of the call names it (`ParentRayID`).
- **Blocked requests.** Filter `/requests` by **Edge only** and the edge **Cloudflare** for the requests Cloudflare
  answered without Ket: WAF blocks, 52x errors and Workers that failed. The page of such a request has the edge's facts
  only.
- **Open in Cloudflare** opens Security Events when a rule acted, else Workers Observability. Search the ray id there:
  Cloudflare has no link to a single request.
- **Ops.** `request_traces.get` takes a ray id and returns the `edge` field with `source` `cloudflare`, `security` and
  `worker`. `cloudflare_edge.http_log` reads the same by ray id for a request Ket never saw
  (`cloudflare_edge.http_log_instance` without an environment), and `railway_edge.list` lists the stored rows of both
  edges with `edge_kind`.

HTTP logs live in `edge_http_logs` on ClickHouse, DuckDB and Doris with the env's request trace retention; the IP
follows the env's `ip_mode`, and data subject erasure removes the logs of an erased user's requests.

## Links to other records

A trace is about timing. When a span's work has its own record in Ket, the span links to it instead of copying its
detail, and the record links back to the trace:

| Link | Opens | Needs |
|---|---|---|
| AI request | the AI request log (prompt and response capture, usage, cost, routing decisions) | `ai:read` |
| Script invocation | the invocation in the script's history (bridge calls, console, its own trace) | `scripts:read` |
| Agent run | the run in the agent panel | `agent:read` |
| Crash | the crash occurrence | `crashes:read` |
| Webhook delivery | the delivery on its webhook | `pipelines:read` |
| Flag explain | the flag's explain view for the evaluated context, with a link back | `flags:read` |
| Job | the background job the request enqueued | `jobs:read` |
| Event batch | the ingest batch's events (up to 64 event ids on the span) | `events:read` |
| Worker request | the Cloudflare request whose Worker called Ket | `analytics:read` |
| Customer trace | your distributed trace in **Traces**, when you sent `traceparent` | `analytics:read` |

You see only the links you may open: for the others the chip is missing and the link attributes are removed from the
spans. The AI request page, the script invocation drawer, the agent run, crash occurrences, webhook deliveries and the
flag explain view show **Request trace** when a kept trace exists.

## Privacy

- Attributes and span events go through the env's PII policy like event properties. Without `pii:read` (agents never
  have it) the IP and distinct id are hidden and span attributes, events and messages are masked.
- The stored IP follows the env's `ip_mode` (`drop`, `truncate`, `full`), geo its `geo_precision`; requests without an
  env store no IP.
- Database and connector statements are stored as templates with `?` placeholders, never with bound values, and only
  with `capture.db_statements`. Request headers are not stored except `user-agent`, `content-type`,
  `content-length`, `accept` and non-secret `ket-*` headers. Query strings pass the log redaction filter.
- AI prompts and completions are never in traces: the span links to the AI request log, which has its own log level.
- Script log lines are attached only with `capture.script_logs`, already redacted.
- A kept trace is at most 256 KiB: beyond it the deepest spans' events, then their attributes, then the spans go
  first, and the root says so (`ket.truncated`, `ket.dropped_spans`).
- Data subject erasure covers `request_traces` and Ket's spans by user id. Viewing needs `analytics:read`; changing
  settings `analytics:write`; the instance set instance admin.

## Storage and export

Kept traces go through the ingest WAL into `otel_spans` (service `ket`, scope `ket.request`) and one summary row per
request in `request_traces`, on ClickHouse, DuckDB and Doris alike, with `ttl_days` as the rows' retention. The SQL
editor has a `request_traces` view (no IP). An `otlp` integration with the `request_traces` signal (on by default)
exports kept Ket spans to your own backend with their link attributes, `ket.link.url` (an absolute dashboard URL from
`KET_PUBLIC_URL`) and OTel span links to the linked invocation or AI request span: see
[OpenTelemetry](opentelemetry.md#exporting-to-your-own-backend).

## Errors

Request analysis adds no error codes of its own: every error answer carries `request_id`, and the `ket-request-id`
header is set on it. An invalid expression in `request_trace_settings.update` answers `invalid_input` with
`details.errors[]` (`path`, `message`, `line`, `col`, `hint`). Maintenance mode answers `maintenance` (503, see
[backups](../hosting/backups.md#maintenance-mode)).
