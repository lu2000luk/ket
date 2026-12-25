# 28 — Cloudflare observability

Status: v1 plan · 2026-12-07. Owner ruling R-47 (10-decisions Part 2). Roadmap **Milestone H** (09, #579–#590). This file is binding for Cloudflare as a source of observability data in Ket: Ket as an OpenTelemetry destination for Cloudflare Workers traces and logs, the guided "Connect Cloudflare" flow (copy-paste and API modes), Logpush to Ket, correlation of Cloudflare worker and edge data with Ket's request traces, Cloudflare worker metrics as KRM platform metrics, and what Ket can and cannot send back to Cloudflare. It extends 12 §6.2 (the OTLP receiver, #235), 21 (observability integrations), 26 (KRM storage, alerts, Grafana) and 27 (the `platform_*` capabilities, the `edge_*` request-trace columns and `edge_http_logs`). Where it disagrees with 12 §3 (the `cloudflare` proxy preset reads no `cf-ray`) or 27 §9–§11 (edge enrichment named only for Railway), this file wins for Cloudflare; those sections stay valid for everything else.

Why a new file: 12 already trusts Cloudflare as a proxy and reads its geo headers, and 21 already receives any OTLP. What is missing is everything Cloudflare-specific around that: a per-destination ingest key Cloudflare can hold, a way to set the destination up without copying values by hand, an endpoint for Logpush's own format, the attribute and dataset mappings, the ray id as the join key between Cloudflare's view and Ket's, and a poller for Cloudflare's analytics API.

Cloudflare facts below come from developers.cloudflare.com and the Cloudflare API reference as read on 2026-12-07 (§3 names the page of each fact). **[verify]** marks a fact not confirmed on a primary source page; the build row confirms it against the docs, records a fixture and only then lands. Several Cloudflare features used here are beta (Workers traces, OTLP export destinations); §25 covers that risk.

**Hook ids in this file are written in bold, not as code**, until their build rows add them to `packages/script-types/hooks.json` (same rule as 16, 25, 26 and 27). The type sketch is a `ts nocheck` block; the authoritative `.d.ts` (03 §7) changes with the build rows.

## 1. Goals and non-goals

Goals

- **G1 Ket is a first-class destination.** A Cloudflare account can send Workers traces and Workers logs to Ket through the dashboard's Observability → Export → OpenTelemetry → "Add Destination" form or the destinations API, with a dedicated, revocable key per destination, and Ket accepts exactly what Cloudflare sends.
- **G2 No hand copying.** A guided "Connect Cloudflare" flow shows the values to paste (endpoint, header, name, wrangler snippet) or, with a Cloudflare API token in the vault, creates the destinations, turns them on for chosen workers and creates Logpush jobs itself.
- **G3 Logpush to Ket.** Ket is a Logpush HTTP destination for Workers Trace Events, HTTP requests, firewall events and the other datasets worth having, mapped to Ket logs, edge request rows, events and annotations.
- **G4 One request, one view.** Cloudflare worker spans and logs, Cloudflare's HTTP request row and Ket's own request trace are joined through `traceparent`, the `cf-ray` id and Ket request ids, and shown in the request detail and waterfall like Railway's edge data (27 §11).
- **G5 Worker metrics.** Requests, errors, subrequests, CPU time and wall time per worker are pulled from Cloudflare's GraphQL Analytics API into the KRM tables as platform monitors, usable in alerts, queries, scripts and Grafana like any KRM metric.
- **G6 Every feature is an Op** (R-3): REST, MCP, the agent and scripts use the one registry.

Non-goals

- No Ket-hosted Cloudflare Worker that Ket deploys into the customer's account by default: the Tail Worker of §19 idea 1 is a template the admin deploys (or Ket deploys in API mode only when asked).
- No changes to workers or zones Ket was not asked to touch: API mode writes only the destinations, worker observability settings and Logpush jobs the admin picked, each named `ket-…` and each listed with an undo.
- No sending of Ket's data into Cloudflare's observability store: Cloudflare has no inbound OTLP (§16).
- No live Cloudflare account in tests: a fake Cloudflare API, a fake Logpush sender and recorded fixtures only (§24). No benchmarks run by agents (owner rule).

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| OTLP/HTTP receiver, span and log store | 12 §6.2, #235 | Cloudflare's OTLP export lands here (§5) |
| `source` and `integration_id` on OTel rows | 21 §4.2, #397 | Cloudflare rows carry `source = 'cloudflare'` and the install id (§5.4) |
| Forward rules | 21 §5.2, #402 | Cloudflare data can be forwarded on like any received OTLP |
| Federated query | 21 §4.4, #400 | Workers Logs as a federated source (§19 idea 6) |
| Integrations framework and vault | 12 §2, #230 | the `cloudflare` kind, its API token, health and runs (§7) |
| Proxy preset `cloudflare` and geo headers | 12 §3, #231 | trust of `cf-ray` and `cf-connecting-ip` on Ket's own requests (§13.1) |
| Keys with surfaces and grants | 01 §4.3, R-19, #145 | the per-destination ingest key (§6) |
| Request ids, `Ket.Trace`, request detail | 13 §12–§17, #256–#259 | correlation and the Edge section (§13–§14) |
| `platform_*` capabilities, `edge_*` columns, `edge_http_logs`, platform monitors | 27 §5.1, §6.2, §9.2, §10.1, #563, #564, #566, #567 | reused for Cloudflare with `edge_kind = 'cloudflare'` and `platform = 'cloudflare'` |
| KRM tables, rollups, alerts, Grafana generation | 26, #552, #555, #556, #559 | worker metrics (§15) |
| Crashes | 06, `Ket.Crashes` | worker exceptions as crash occurrences (§19 idea 2) |
| Annotations | 22 §19, #431 | worker deployments and zone changes (§19 idea 3) |

**Dependency direction.** The reused Railway pieces (#563, #564, #566, #567) are Milestone I rows, and these rows are Milestone H. The build order of the work queue runs track I before H, and #128 (H) already depends on I rows, so H rows depending on I rows is the existing direction; no I row depends on anything here.

## 3. Cloudflare facts

### 3.1 Workers OTLP export ([export guide](https://developers.cloudflare.com/workers/observability/exporting-opentelemetry-data/), [OpenTelemetry export](https://developers.cloudflare.com/workers/observability/opentelemetry-export/), [export format](https://developers.cloudflare.com/observability/export/opentelemetry/))

- **Destinations are account-level.** Dashboard Observability → Destinations → Add destination takes a destination name, a type (Traces or Logs), the OTLP endpoint and custom headers. One destination carries one signal.
- **Workers name destinations.** A worker turns export on in its wrangler config; "each name must match a destination configured in the dashboard"; a config change needs a redeploy; delivery "may take several minutes":

```jsonc
{ "observability": {
    "traces": { "enabled": true, "destinations": ["tracing-destination-name"], "head_sampling_rate": 0.05, "persist": false },
    "logs":   { "enabled": true, "destinations": ["logs-destination-name"], "head_sampling_rate": 0.6, "persist": false } } }
```

  `persist` defaults to `true` (the data is also kept in Cloudflare's Workers Observability); `invocation_logs = false` under `[observability.logs]` turns off the per-invocation log record ([Workers Logs](https://developers.cloudflare.com/workers/observability/logs/workers-logs/)).
- **Encoding: OTLP/HTTP with JSON only.** "Cloudflare does not support the binary format for OTLP ingestion"; traces and logs go to separate full URLs (typically `…/v1/traces`, `…/v1/logs`); bodies carry `resourceSpans` or `resourceLogs`, and empty arrays are valid; success is HTTP 200 with body `{}`. Compression, batch size, retry policy and delivery guarantees are not documented **[verify on the wire with a recorded fixture]**.
- **Signals.** Traces and logs only: "Workers infrastructure metrics and custom metrics cannot be exported."
- **Status.** The dashboard shows "Last: n minutes ago", "Never run" or "Error" per destination; the API returns `jobStatus {error_message, last_complete, last_error}`.
- **Beta.** Workers tracing is "early beta" ([traces](https://developers.cloudflare.com/workers/observability/traces/)).

### 3.2 Attributes ([spans and attributes](https://developers.cloudflare.com/workers/observability/traces/spans-and-attributes/), [known limitations](https://developers.cloudflare.com/workers/observability/traces/known-limitations/))

- **On every span:** `cloud.provider = cloudflare`, `cloud.platform = cloudflare.workers`, `faas.name`, `faas.invocation_id`, `faas.version`, `faas.invoked_region`, `service.name`, `cloudflare.colo`, `cloudflare.script_name`, `cloudflare.script_tags`, `cloudflare.script_version.id`, `telemetry.sdk.language = javascript`, `telemetry.sdk.name = cloudflare`. Which of them are resource attributes and which span attributes is not stated **[verify on a fixture]**.
- **Root span:** `faas.trigger`, `cloudflare.ray_id`, `cloudflare.handler_type`, `cloudflare.outcome`, `cloudflare.cpu_time_ms`, `cloudflare.wall_time_ms`. **Outbound fetch spans:** `url.full`, `server.address`, `http.request.method`, `http.response.status_code` and others; Cloudflare also creates spans for its bindings (KV, R2, D1, Durable Objects, …).
- **Known bug:** `service.name` and `faas.name` are set on some spans only; Cloudflare's own UI groups by script instead.
- **Logs:** `console.*` output, plus one invocation log per request tagged `$cloudflare.$metadata.type = "cf-worker-event"` in Workers Logs; the OTLP log record layout (body, severity, attributes) is not documented **[verify on a fixture]**.

### 3.3 Trace context ([known limitations](https://developers.cloudflare.com/workers/observability/traces/known-limitations/), [changelog 2026-05-07](https://developers.cloudflare.com/changelog/post/2026-05-07-automatic-tracing-across-do-and-worker-subrequests/), [Cloudflare Traces configuration](https://developers.cloudflare.com/observability/traces/configuration/))

- "Trace context is not propagated outside Cloudflare": a worker's `fetch` to a non-Cloudflare origin (Ket) carries no `traceparent` today. Inside Cloudflare, context propagates across worker-to-worker calls, service bindings and Durable Objects since 2026-05-07; external W3C propagation is "up next".
- The script settings API has `observability.traces.propagation_policy` (`authenticated` or `accept`) for **inbound** `traceparent`/`tracestate`, behind "the trace propagation feature" **[verify availability]**.
- **Zone-level Cloudflare Traces** (dashboard Observability → Traces, beta): "Incoming trace context" (W3C, default Reject) and "Forward to origin" (sends trace context to the origin); configured with a Zone Observability Read or Edit token. Header names and whether zone traces can use the export destinations are **[verify]**.
- **Ray id** ([HTTP headers](https://developers.cloudflare.com/fundamentals/reference/http-headers/)): `Cf-Ray: 230b030023ae2822-SJC`, the suffix is the data center; the same value reaches the origin and returns to the visitor; Argo Smart Routing can change the suffix to the data center that connected to the origin. Worker `fetch()` subrequests carry `CF-Worker: <zone>`.

### 3.4 Destinations and worker settings API

All under `https://api.cloudflare.com/client/v4`:

| Call | Path | Token permission |
|---|---|---|
| List destinations | `GET /accounts/{account_id}/workers/observability/destinations` (`page`, `perPage` 5–50, `order`, `orderBy`) ([list](https://developers.cloudflare.com/api/resources/workers/subresources/observability/subresources/destinations/methods/list/)) | Workers Observability Read (or Observability Read, Workers Metadata Read) |
| Create | `POST …/destinations` with `{name, enabled, configuration: {type: "logpush", url, headers, logpushDataset: "opentelemetry-traces" \| "opentelemetry-logs" \| "opentelemetry-metrics"}, skipPreflightCheck?}`; the result adds `slug`, `scripts[]`, `jobStatus` ([create](https://developers.cloudflare.com/api/resources/workers/subresources/observability/subresources/destinations/methods/create/)) | Workers Observability Write (or Observability Write) |
| Update | `PATCH …/destinations/{slug}` with `{enabled, configuration?: {headers, type, url, replaceHeaders?}}` | same |
| Delete | `DELETE …/destinations/{slug}` | same |
| Worker settings | `PATCH /accounts/{account_id}/workers/scripts/{script_name}/script-settings` with `observability {enabled, head_sampling_rate, logs {enabled, invocation_logs, destinations, head_sampling_rate, persist}, traces {enabled, destinations, head_sampling_rate, persist, propagation_policy}, …}`, plus `logpush`, `tags`, `tail_consumers` ([edit settings](https://developers.cloudflare.com/api/resources/workers/subresources/scripts/subresources/settings/methods/edit/)) | Workers Scripts Write |
| Telemetry query | `POST /accounts/{account_id}/workers/observability/telemetry/query` and `/keys`, `/values`, `/live-tail` ([observability API](https://developers.cloudflare.com/api/resources/workers/subresources/observability/)) | **[verify]** |

The destination `type: "logpush"` and the `logpushDataset` values show that destinations are delivered by Cloudflare's Logpush machinery. `opentelemetry-metrics` exists in the API although the docs say metrics cannot be exported **[verify what it sends]**. Whether the preflight check (skipped with `skipPreflightCheck`) posts an empty export request is **[verify]**; Ket answers an empty request with 200 `{}` either way (§5.1). Whether a later `wrangler deploy` without an `observability` block overwrites settings written through the API is **[verify]**; §8.4 assumes it does.

**Confirmed (#581, read 2026-12-22).** `wrangler deploy` turns observability off when the config has no block and `wrangler versions deploy` leaves it ([changelog](https://developers.cloudflare.com/changelog/post/2025-11-21-wrangler-deploy-remote-config-management/)). Cloudflare sends a test export with the destination's headers before it saves the destination, so the key must be valid by then. `create` answers 201; `update` needs `enabled` and cannot change `logpushDataset`; the results hold the headers in clear, so Ket never keeps or logs them. Errors of these paths have no code: the reason is in `detail`. `…/script-settings` is marked deprecated in favour of `PATCH /accounts/{account_id}/workers/workers/{worker_id}`, which takes the same `observability` object; Ket uses `script-settings` in one place (`Ket.Cloudflare.WorkerExports`). `propagation_policy` is `null` for accounts without the feature, and Wrangler documents no option for it.

### 3.5 Pricing ([Observability pricing](https://developers.cloudflare.com/observability/pricing/))

From 2026-12-01, persisted logs and traces count toward one Observability allowance: Free 0.5 GB per day (ingestion stops at the limit, 7 days retention, no overage); Paid 50 GB ingest and 10 GB-month storage per cycle, then $0.25 per GB ingested and $0.10 per GB-month. Whether export with `persist: false` is billed, and whether export needs Workers Paid, is **[verify]**; the connect flow shows the persist choice and links the pricing page instead of stating a cost.

### 3.6 Logpush and Tail Workers ([Logpush](https://developers.cloudflare.com/logs/logpush/), [HTTP destination](https://developers.cloudflare.com/logs/get-started/enable-destinations/http/), [ownership](https://developers.cloudflare.com/logs/logpush/logpush-job/logpush-ownership-challenge/), [jobs API](https://developers.cloudflare.com/api/resources/logpush/subresources/jobs/methods/create/), [Tail Workers](https://developers.cloudflare.com/workers/observability/logs/tail-workers/))

- **HTTP destination.** `destination_conf` is an HTTPS URL with a trusted certificate taking POST; headers ride as URL-encoded `header_<Name>=<value>` query parameters (e.g. `https://logs.example.com?header_Authorization=Bearer%20…`), which Cloudflare sends as request headers and does not forward as query parameters **[verify]**. Bodies are gzip-compressed batches in the job's output format (NDJSON by default). Job validation uploads a gzipped `{"content":"tests"}`.
- **Ownership challenge** is required only for S3 (or S3 access keys), GCS, Azure Blob and Sumo Logic, not for HTTP destinations. The API still has `POST …/logpush/ownership` (returns `filename`) and `POST …/logpush/ownership/validate`.
- **Jobs.** `POST /accounts/{account_id}/logpush/jobs` or `/zones/{zone_id}/logpush/jobs` with `destination_conf`, `dataset`, `enabled`, `filter`, `filter_attack_traffic`, `kind`, `name`, `ownership_challenge`, `max_upload_bytes` (5 MB–1 GB uncompressed), `max_upload_records` (1 000–1 000 000), `max_upload_interval_seconds` (30–300), `output_options {output_type: ndjson | csv, field_names, sample_rate, batch_prefix/suffix, record_prefix/suffix/delimiter, record_template, field_delimiter, timestamp_format, merge_subrequests, …}`; token permission Logs Write.
- **Loss.** Logs of a time a job was disabled or failing "are permanently lost"; there is no backfill. Cloudflare's retry policy for HTTP is **[verify]**.
- **Datasets.** Zone: `http_requests`, `firewall_events`, `dns_logs`, `nel_reports`, `page_shield_events`, `spectrum_events`, `websocket_analytics`, `zaraz_events`, `account_abuse_protection_events`. Account (33): among them `workers_trace_events`, `audit_logs`, `audit_logs_v2`, `ai_gateway_events`, `access_requests`, `gateway_dns`, `gateway_http`, `gateway_network`, `firewall_events`, `http_requests`, `network_analytics_logs`, `dns_firewall_logs`, `casb_findings`, `zero_trust_network_sessions` ([zone datasets](https://developers.cloudflare.com/logs/logpush/logpush-job/datasets/zone/), [account datasets](https://developers.cloudflare.com/logs/logpush/logpush-job/datasets/account/)).
- `workers_trace_events` fields: `CPUTimeMs`, `DispatchNamespace`, `Entrypoint`, `Event`, `EventTimestampMs`, `EventType`, `Exceptions`, `Logs`, `Outcome` (`ok`, `canceled`, `exception`, `unknown`), `ScriptName`, `ScriptTags`, `ScriptVersion`, `WallTimeMs`; needs Workers Paid.
- `http_requests` fields used here: `RayID`, `ParentRayID`, `ClientRequestHost`, `ClientRequestMethod`, `ClientRequestURI`, `ClientRequestPath`, `ClientIP`, `ClientRequestUserAgent`, `EdgeResponseStatus`, `OriginResponseStatus`, `EdgeStartTimestamp`, `EdgeEndTimestamp`, `EdgeTimeToFirstByteMs`, `OriginResponseDurationMs`, `CacheCacheStatus`, `EdgeColoCode`, `SecurityAction`, `WorkerScriptName`, `WorkerCPUTime` (µs), `WorkerStatus`, `WorkerSubrequest`, `EdgeResponseBytes`; no trace context field. Whether `http_requests` and `firewall_events` Logpush need Enterprise is **[verify]** (the Logpush page lists Logpush on every plan with 1 000 jobs per account on Free, Pro and Business); the names `EdgeColoCode`, `SecurityAction`, `ClientRequestUserAgent` and `EdgeResponseBytes` are **[verify against the field list]**.
- **Tail Workers.** `async tail(events, env)` runs after the producer finishes; each item has `scriptName`, `outcome`, `eventTimestamp`, `event.request`, `logs[]`, `exceptions[]`, `diagnosticsChannelEvents[]`; configured with `tail_consumers = [{ service = "<tail worker>" }]`; Workers Paid and Enterprise, billed by CPU time; may `fetch` any HTTP endpoint.
- **Workers Logs** keeps 7 days, ≤ 256 KB per log, 5 billion logs per account per day (then a 1 % sample).

### 3.7 Analytics ([GraphQL API](https://developers.cloudflare.com/analytics/graphql-api/), [limits](https://developers.cloudflare.com/analytics/graphql-api/limits/), [Workers metrics tutorial](https://developers.cloudflare.com/analytics/graphql-api/tutorials/querying-workers-metrics/), [Analytics Engine SQL](https://developers.cloudflare.com/analytics/analytics-engine/sql-api/))

- `POST https://api.cloudflare.com/client/v4/graphql`, API token with Account Analytics Read; 300 queries per 5 minutes per user; adaptive datasets keep at least 31 days; "the newest few minutes" may lag.
- `viewer { accounts(filter: {accountTag}) { workersInvocationsAdaptive(limit, filter: {scriptName, datetime_geq, datetime_leq}) { sum { requests errors subrequests } quantiles { cpuTimeP50 cpuTimeP99 } dimensions { datetime scriptName status } } } }`; wall-time ("duration") quantile names are **[verify on the schema]** (introspection is allowed with a token).
- Analytics Engine: `POST /accounts/{account_id}/analytics_engine/sql`, SQL as the body, Account Analytics Read; Analytics Engine is written only from inside a worker through its binding.

# Part A — Ket as an OTLP destination

## 4. What Cloudflare sends and where

### 4.1 Endpoints

Cloudflare sends OTLP/HTTP JSON to the full URL of each destination. Ket's are the #235 receiver paths, unchanged:

| Destination type | Endpoint to enter at Cloudflare |
|---|---|
| Traces | `<KET_PUBLIC_URL>/otlp/v1/traces` |
| Logs | `<KET_PUBLIC_URL>/otlp/v1/logs` |

No Cloudflare-specific path: the key (§6) tells Ket that a request is from a Cloudflare destination, which one and which env. A metrics destination is not offered (§3.1); if Cloudflare's `opentelemetry-metrics` dataset turns out to send OTLP metrics, `/otlp/v1/metrics` already takes them and #580 adds the destination type.

### 4.2 Encoding

The #235 receiver already accepts `application/json` (OTLP/JSON: hex ids, integer enums, lowerCamelCase) with `Content-Encoding: gzip`, partial success and `Retry-After`, so **no new encoding support is added**. #580 records Cloudflare's real requests as fixtures and makes the JSON decoder accept what the fixtures show where it differs from the strict OTLP/JSON rules, and only that: the proto3 JSON mapping lets a sender use original field names (`resource_spans`) and enum names (`SPAN_KIND_SERVER`) and 64-bit integers as strings or numbers, so `Ket.Otel.Decode` accepts all of them on every OTLP request (a strict superset; nothing that decodes today changes). A full success answers 200 with `{}` (the empty `Export*ServiceResponse`), which is what Cloudflare expects.

### 4.3 Attribute mapping

Applied by `Ket.Cloudflare.Otel` on OTLP requests authenticated by a Cloudflare destination key, before the 12 §6.2 linking and PII policy:

| Ket field | From (first present) |
|---|---|
| `service_name` | the destination's `service_map[script]`, else `service.name`, else `cloudflare.script_name`, else `faas.name`, else the script name of another span of the same `faas.invocation_id` in the request (the known bug of §3.2), else `cloudflare-worker` |
| `source`, `integration_id` | `cloudflare` (21 §4.2), the destination's install (zero in copy-paste mode without an install) |
| env | the destination's env (from its key) |
| resource attributes added | `ket.cf.destination` (`cfd_`), `cloud.account.id` (the destination's Cloudflare account when known) |
| ray id (searchable, §13.4) | `cloudflare.ray_id` (root span), copied onto the invocation's other spans and its logs by `faas.invocation_id` within the request, as `cloudflare.ray_id` |
| span status | kept; additionally `cloudflare.outcome` in `exception`, `exceededCpu`, `exceededMemory` **[verify the value set]** sets status `ERROR` when Cloudflare left it unset |
| user | the 12 §6.2 linking unchanged (`user.id`, `ket.distinct_id`, `enduser.id`), so a worker that sets `user.id` links its spans to the Ket user |

Nothing else is renamed: Cloudflare's attributes stay as sent, so `/traces`, `/logs`, the Tempo and Loki APIs of 21 §5.3 and forwarding see the same names Cloudflare documents.

## 5. Receiving Cloudflare OTLP

### 5.1 Request handling

- Same pipeline as every OTLP request (edge WAL record kinds, batchers, backpressure, 12 §6.2). The key lookup returns the binding (§6.1); a bound key may only post the signal its destination carries (a logs key on `/otlp/v1/traces` is 403).
- **Empty and test requests** (`resourceSpans: []`, Cloudflare's preflight) answer 200 `{}` and set the destination's `verified_at`, so the dashboard shows "Cloudflare reached Ket" before any worker runs.
- **Counters** per destination (items, rejected, bytes, last delivery, last error) are kept in ETS and flushed every minute to `cloudflare_destinations` (§20).

### 5.2 Sampling

- Cloudflare samples first (`head_sampling_rate`, per worker and per signal). The guide (§8.2) explains it and the API mode sets it per worker.
- Ket can sample again per destination (`sample_ratio`, default 1.0), by trace id so a trace stays whole; spans with status `ERROR` and logs at `error` or above are always kept, as #238 does for export.
- Forward rules of 21 §5.2 apply to Cloudflare data like any received OTLP (for example: keep everything in Ket, forward 10 % to another backend).

### 5.3 Deduplication

Cloudflare's delivery guarantees are not documented (§3.1). Logpush-style delivery can resend a batch after a timeout. Ket dedupes whole requests: the key `sha256(cfd_id, decompressed body)` is kept for 15 minutes in the edge node's ETS (and Valkey when configured, so a retry landing on another node is caught); a repeat answers an empty success in the request's own format (`{}` in JSON) and writes nothing, counted as `deduped`. Spans are not deduped one by one: a request is the unit Cloudflare retries, and a per-span check would cost a read per span on the hot path.

### 5.4 Limits

- The #235 limits apply (10 MiB decompressed, 10 000 items per request, attribute and body caps).
- Per destination: ≤ `limits.items_per_min` (default 200 000); above it Ket answers 429 with `Retry-After` and counts it (items the WAL could not take are given back, so a resend after a 503 is not charged twice), so one runaway worker cannot take an env's ingest. The env's `otel` settings (`enabled = false`) refuse Cloudflare data like any OTLP (the destination shows "Ket refused: OTLP disabled in env").
- Retention, DSR and PII are the OTel ones (12 §6.2): Cloudflare spans and logs expire with the env's `otel` retention.

## 6. The per-destination ingest key

### 6.1 Decision: a bound `ket_sk_`, not a new key kind

Each destination gets its own `ket_sk_` key, created by Ket with:

- `surfaces: ["sdk"]` (edge endpoints only, so no Op on `/api/v1`, no MCP, no git) and no grants;
- a new `binding` column on `api_keys` (§20): `{kind: "cloudflare_destination", id: "cfd_…"}` or `{kind: "cloudflare_logpush", id: "cfj_…"}`. `Ket.Keys.authenticate_public/2` refuses a bound key on every edge path except the binding's (`/otlp/v1/traces` or `/otlp/v1/logs` for a destination of that signal, the Logpush path of §10 for a job), so a leaked destination key can write telemetry for one env and nothing else;
- the name `Cloudflare: <destination name>`, so the keys page shows where it is used.

Why not a new kind such as KRM's `ket_krm_`: a KRM token has its own agent API and enrollment; a Cloudflare key only needs what an `sk` already has (per-env auth on the OTLP receiver, rotation with grace, instant revoke with ≤ 1 s propagation, usage counters of #146, IP allowlists, expiry). A new prefix would add a parser, a lookup path and a registry entry for no new authority. The binding is the one missing piece and is generic: a later push integration can bind its key the same way.

`ip_allow` stays empty by default: Cloudflare's published ranges (12 §3.2 refresh job) are those of its proxies, and whether export and Logpush deliveries come from them is **[verify]**; the destination page offers "Restrict to Cloudflare IP ranges" as a one-click option once confirmed.

### 6.2 Creating a destination binding

`cloudflare_destinations.create {env, name, signals, install?, mode}` creates one binding per signal (Cloudflare destinations carry one signal each), mints the key, and returns once:

- `name` at Cloudflare (default `ket-<env slug>-traces` / `ket-<env slug>-logs`, ≤ 64 characters, unique per account **[verify the name rules]**),
- the endpoint (§4.1),
- the header: `Authorization: Bearer ket_sk_…`,
- the wrangler snippet (§8.2).

### 6.3 Rotation and revoke

- `cloudflare_destinations.rotate_key` mints a new key with a 24 h grace for the old one. In API mode Ket updates the destination's headers itself (`PATCH …/destinations/{slug}` with `replaceHeaders: true`) and revokes the old key after the destination's next successful delivery with the new one (or the grace). In copy-paste mode the dialog shows the new header to paste.
- Deleting a binding revokes its key at once: Cloudflare's next delivery gets 401 and the destination shows "Error" at Cloudflare.

**As built (Milestone H, #580).** `Ket.Cloudflare.Otel` (`authenticate/3`, `export/1`, `map/3`), `Ket.Cloudflare.Destinations`, the table `cloudflare_destinations` and `api_keys.binding` (migration `20270201130001`). `KetWeb.Edge.Otlp` tries the bound key only after the normal key lookup refused the token, so other keys pay nothing. Ops: `cloudflare_destinations.list|get|create|update|rotate_key|delete|guide`.

- Bound keys are refused by `Ket.Keys.authenticate/3` as a whole, for every surface, not only by `authenticate_public/2`; `Ket.Keys.authenticate_bound/2` is the one way in. gRPC refuses them (Cloudflare sends HTTP). `keys.rotate` refuses a bound key and names `cloudflare_destinations.rotate_key`. The binding kinds are `Ket.Keys.Key.bindings/0`; `cloudflare_logpush` is there for #582.
- One row per signal: the column is `signal`, and `create` takes `signals` and returns one destination and token each. Names are `<base>-traces` / `<base>-logs`; the default base is `ket-<env slug>`, with the project's slug added when another env of the org has the name.
- The dedupe mark is set after the WAL acknowledged the data, so a refused request can be retried. Two copies in flight at the same moment are both written.
- The limit is a token bucket: `items_per_min` per minute, at most one minute's worth at once.
- Decoder: proto field names, enum names, and string or number integers and doubles are accepted on every OTLP/JSON request. Malformed ids still fail.
- Fixtures (`server/test/support/fixtures/cloudflare`) are built from Cloudflare's documented attributes, not captured from Cloudflare.

**As built (Milestone H, #581): rotation at Cloudflare.** For a destination in API mode `rotate_key` issues the key, sends the `PATCH` and only then moves the row to it. The old key ends with its grace, or with the first request with data that has the new key (an empty test request does not count). When Cloudflare refuses, the new key is revoked and nothing changed. When the answer is lost, Ket reads the destination back and compares the header. No token is returned: there is nothing to paste. `delete` works at Cloudflare first and then in Ket; `ket_only` leaves Cloudflare out.

# Part B — Connect Cloudflare

## 7. The `cloudflare` integration kind

- New kind `cloudflare` on the integrations framework (12 §2.3), category observability, with the capabilities `platform_metrics` (§15) and `platform_edge` (§13–§14) named in 27 §5.1, `platform_events` (§19 idea 3), `otel_federated` (Workers Logs, §19 idea 6) and a new capability `otel_push_setup` (the kind can configure the vendor to push OTLP to Ket: §8.4). An install holds a Cloudflare API token in `credentials_enc` and, in `config`, the account ids and zone ids it uses, the tracked workers (§15.1), the env mapping and the poll settings.
- **Copy-paste mode needs no install.** Destination bindings and Logpush bindings can exist without a `cloudflare` install (`integration_id` null): the admin only needs Ket's values. An install adds API mode, worker metrics, Workers Logs federation and job health.
- **Token** (`Ket.Cloudflare.Client`): `Authorization: Bearer <token>`, base `KET_CLOUDFLARE_API_URL`, no redirects followed, every call through `Ket.Egress`. Cloudflare's global API key (email + key) is refused: only scoped API tokens.
- **Health** (12 §2.4) every 5 minutes: `GET /user/tokens/verify` (or `/accounts/{id}/tokens/verify` for an account-owned token **[verify]**), the destinations' `jobStatus` and the Logpush jobs' `last_complete` and `last_error` (§9); three failures → `failing`.

**As built (Milestone H, #579).** `Ket.Cloudflare` (context), `Client`, `TokenCheck`, `Kind` and the test fake `Ket.Test.FakeCloudflare`. Ops: `cloudflare.token_check`, `cloudflare.connect` (creates an install, or with `id` replaces its token; the new token must reach the same accounts), `cloudflare.status` (install, health, Cloudflare's rate limit, its destinations).

- Global API keys are recognised before any call: their `cfk` prefix, or the older 37 to 45 lowercase hex characters. User tokens (prefix `cfut`) verify at `/user/tokens/verify`, account-owned ones (prefix `cfat`) at `/accounts/{id}/tokens/verify`.
- Health checks the token only; job status joins it in #581 and #582. A token that ends within 7 days (`KET_CLOUDFLARE_TOKEN_WARN_DAYS`) makes the install `degraded`; a call held back by Cloudflare's rate limit counts neither way.
- A 429 pauses that token on the node until `Retry-After`; further calls fail locally with `rate_limited`.

## 8. Guided flow ("Connect Cloudflare")

### 8.1 Entry points

Settings → Integrations → Add → Cloudflare; the `/traces` and `/logs` empty states ("Send Cloudflare Workers data"); the request detail Edge section when a request has a ray id and no Cloudflare data is connected; and a banner on `/requests` when the `cloudflare` proxy preset sees ray ids but no destination exists.

### 8.2 Copy-paste mode

One dialog, three steps, no Cloudflare token:

1. **Choose** the env, the signals (traces, logs; both by default) and whether Cloudflare should also keep the data ("Store in Cloudflare too": `persist`, off by default, with a link to the pricing page of §3.5).
2. **Paste into Cloudflare.** For each signal a card with copy buttons, in the order of Cloudflare's form: **Destination name**, **Destination type**, **OTLP endpoint**, **Custom header** name `Authorization` and value `Bearer ket_sk_…` (shown once; the card says so), plus a link to the account's Observability destinations page (`https://dash.cloudflare.com/?to=/:account/workers-and-pages/observability/destinations` **[verify the URL]**).
3. **Wire your workers.** The wrangler snippet in both formats with the destination names filled in and the chosen `persist`:

```toml
[observability]
enabled = true

[observability.traces]
enabled = true
destinations = ["ket-prod-traces"]
head_sampling_rate = 1
persist = false

[observability.logs]
enabled = true
destinations = ["ket-prod-logs"]
head_sampling_rate = 1
persist = false
invocation_logs = true
```

  and the JSONC form of §3.1. The step waits live for the first request on each binding (empty preflight or data, §5.1) and turns each card green; a "Send a test" button is not offered because Ket cannot trigger Cloudflare.

`cloudflare_destinations.guide` returns the same values (key masked after creation) for docs, the agent and scripts.

### 8.3 Token check

API mode starts with a Cloudflare API token. The dialog links Cloudflare's token page with a prefilled template **[verify that the dashboard accepts a permission template in the URL]** and lists the permissions per feature:

| Feature | Permission |
|---|---|
| Destinations | Account · Workers Observability · Edit |
| Turn export on for workers, Tail Worker | Account · Workers Scripts · Edit |
| Logpush jobs | Account · Logs · Edit; Zone · Logs · Edit for zone datasets |
| Worker metrics | Account · Account Analytics · Read |
| Zone traces settings (§13.1) | Zone · Observability · Edit **[verify the name]** |
| Read-only alternative | the Read variants: Ket then shows paste values for writes and still polls metrics |

`cloudflare.token_check {token}` verifies the token, lists the accounts and zones it reaches, and probes each feature with one harmless read (list destinations, list scripts, list Logpush jobs, one GraphQL query for the last 5 minutes); it returns `{accounts, zones, can: {destinations_read, destinations_write, scripts_write, logpush_write, analytics_read, zone_logpush_write}, expires_at}`. Write permissions are not probed by writing; a probe the token lacks shows as "missing" with the permission to add.

### 8.4 API mode

`cloudflare.connect {token, accounts, env}` creates the install. Then the flow offers, each step optional and previewed before it runs:

1. **Destinations.** `POST …/workers/observability/destinations` for each signal with the binding's URL and `Authorization` header (`logpushDataset` `opentelemetry-traces` / `opentelemetry-logs`, `enabled: true`). The Cloudflare `slug` is stored in `cloudflare_ref`. An existing destination of the same name is adopted after confirmation (its headers are replaced).
2. **Workers.** A list of the account's workers (`GET /accounts/{id}/workers/scripts`) with their current observability block and last deploy; for the chosen ones, `cloudflare_workers.enable` sends `PATCH …/scripts/{name}/script-settings` with `observability.traces` / `observability.logs` `{enabled: true, destinations: [<Ket's names> ∪ existing], head_sampling_rate, persist}` and keeps the worker's other destinations.
3. **Commit the config.** A settings write is overwritten by the next `wrangler deploy` that has its own `observability` block (§3.4 **[verify]**), so the flow shows the per-worker wrangler diff to commit, and Ket re-checks the worker after each deployment it sees (§19 idea 3): a worker whose Ket destination disappeared after a deploy shows "Export removed by a deploy" with the diff again (and fires **cloudflare.deliveryChanged**).
4. **Logpush** (Part C): datasets with checkboxes and the zones to cover; Ket creates the jobs (§12).
5. **Metrics** (Part E): the workers to track, preselected to those just enabled.

Every write is an audit entry with the Cloudflare request id, and `cloudflare.status` lists everything Ket created with "Remove from Cloudflare" (destinations deleted, workers' Ket destinations removed from their lists, jobs deleted).

**As built (Milestone H, #579 and #580).** The copy-paste values come from `cloudflare_destinations.guide` (Wrangler TOML and JSONC, the header with the key cut, notes on what still blocks delivery). Cloudflare's own documentation links the destinations page as `https://dash.cloudflare.com/?to=/:account/observability/destinations`, so Ket does too. Token check: `can` also has the read permissions (`scripts_read`, `logpush_read`, `zone_logpush_read`); a `*_write` is `false` when its read is refused and `null` (unknown) otherwise, because Ket never writes to find out. A feature is `true` only when every account allows it. The token template URL cannot name Workers Observability (Cloudflare documents no key for it), so the admin adds that permission by hand. API mode's create, adopt and remove are #581, the dialog is #590.

**As built (Milestone H, #581): API mode.** `Ket.Cloudflare.Api` (account, permission names, one write at a time per install over the cluster), `Remote` (destinations), `WorkerExports` (workers), `Observability` (the block as pure functions, and Wrangler TOML, JSONC and diffs). Ops: `cloudflare_destinations.adopt`, `cloudflare_workers.list|enable|disable`, `cloudflare.remove`; `cloudflare_destinations.create|rotate_key|delete` act at Cloudflare when the destination has a connection.

- `create` with `integration` makes all destinations or none. Ket's rows and keys are committed first because of Cloudflare's test request, and taken back when it fails. Names in use in the account are avoided for the default name and are a `conflict` for a given one.
- `adopt` takes over a destination that sends to this Ket, or that has the name of a pasted row of the env (the row then keeps its id and counters). One that sends to another service is refused (`elsewhere`), also when it has the name: replacing its headers would cut that service off. `cloudflare_destinations.list` with `integration` lists the candidates (`unmanaged`).
- `enable` sends the whole normalized block (both signals spelled out), so nothing depends on how Cloudflare merges a partial one. `cloudflare_worker_exports` (`cfw_`) keeps the block without Ket's names, which `disable` restores per signal unless the section was changed since. A signal that was off starts with `persist: false`. Each worker is a write of its own, at most 50 per call; the call fails only when all fail. The row is written before the `PATCH` and taken back when Cloudflare refuses; when the answer is lost Ket reads the settings back, and while they cannot be read the row stays, so `disable` and `cloudflare.remove` still undo the write. `dry_run` shows the diff.
- The re-check runs with the install's health check (every 5 minutes): one script list per account, and one settings read for each worker that seems to have lost a name. A worker that lost one is `removed`, its connection `degraded` with "Export of <worker> removed by a deploy", and its undo state follows the new config. When a call of the re-check fails, what was known to be wrong stays reported. An immediate re-check after a deploy Ket sees comes with the deployments stream (#587).
- Audit entries of these Ops have `cloudflare_request_id` (`cf-ray`), one or a list. Such an Op cannot be part of an atomic batch (`not_in_transaction`).
- `cloudflare.remove` undoes workers, then destinations, and lists what failed. The Logpush jobs of #582 join its list when both are merged.

**As built (Milestone H, #588): the dialog and the page.** `apps/web/src/components/cloudflare/`: `connect.tsx` (the dialog, both modes in one stepper), `token.tsx`, `paste-steps.tsx`, `api-steps.tsx`, `logpush-step.tsx`, `banner.tsx`, and the page `/settings/integrations/cloudflare` with the tabs Overview, Workers, Logpush, Metrics and Zones (`overview.tsx`, `workers.tsx`, `logpush.tsx`, `metrics.tsx`, `zones.tsx`; `?connection=` when there are several). Differences:

- The entry points of §8.1 open the same dialog. The catalog and a `cloudflare` row in the integrations list lead to it and to the page in place of the generic form. The banner on `/requests` floats over the end of the list, so it moves nothing, and is dismissed per environment.
- API mode is the default for organization admins, copy-paste for others. An existing connection can be used again, so a second environment needs no token.
- "Send a test" stays out (§8.2). Both modes end in a list that asks every few seconds until each destination delivered; it can be closed.
- Each step is idempotent: "Back" shows what was made, a retry repeats only what failed, and closing the dialog keeps it all. A pasted key is shown until the dialog closes; "New key" makes another.
- The Tail Worker (§19) is set up from the Workers tab, the trace settings of a zone (§13.2) from Zones. The usage card of §19 is on Metrics.
- New Op `cloudflare_zones.list` (§17): the zones for the Logpush step and the Zones tab.

## 9. Delivery health

- Per destination and job: Ket's side (last delivery, items per minute, rejects by reason, dedupes) and, in API mode, Cloudflare's side (`jobStatus.last_complete`, `last_error`, `error_message`; Logpush `last_complete`, `last_error`, `error_message`).
- **Silence.** A binding with no delivery for `silence_after` (default 30 min, per binding; off for workers with little traffic) is `silent`, shown on the integrations page, and fires **cloudflare.deliveryChanged** and the alert metric `cloudflare.delivery` (§15.4); Cloudflare-side errors do too. A binding that never received anything after 24 h shows the checklist (destination name matches, worker redeployed, persist and sampling, the key not revoked).

**As built (Milestone H, #581).** `Ket.Cloudflare.Delivery`: `delivery {state, reason, checklist}` on every destination, with the states `failing`, `export_removed`, `silent`, `waiting` and `ok` (the first that holds). `silence_after_s` per destination, else `KET_CLOUDFLARE_SILENCE_AFTER_S` (1800, 0 = never); the last delivery is written every `KET_CLOUDFLARE_FLUSH_S`, so a silence shorter than that plus a minute is not seen. A destination that never got data is `waiting`, not `silent`, and has the checklist after `KET_CLOUDFLARE_FIRST_DELIVERY_H` (24). Cloudflare's side (`jobStatus`, the workers, and `problem`: deleted, turned off or another URL there) is read by the health check and ignored when it is over an hour old. Rates per minute are not kept: the row has totals. **cloudflare.deliveryChanged** is #586, on these states.

**As built (Milestone H, #588).** The state is a badge on Overview and Logpush; the sheet of a destination or job has both sides, the reason, the checklist, the counters that are not zero, the limits and "New key". A Worker whose export a deploy removed is named above the Workers list with "Turn on again", and its sheet shows the lines to commit.

# Part C — Logpush to Ket

## 10. Logpush endpoint

### 10.1 Path and auth

- `POST /logpush/v1/<dataset>` on the public listener (`edge` role), routed by `KetWeb.PathDispatch` to `KetWeb.Logpush`; `<dataset>` is the Cloudflare dataset name (`workers_trace_events`, `http_requests`, …). The dataset in the path must equal the job binding's dataset, so a misconfigured job fails loudly instead of being parsed with the wrong mapper.
- Auth: `Authorization: Bearer ket_sk_…`, the job binding's key (§6.1), carried by Cloudflare as `header_Authorization=Bearer%20ket_sk_…` in `destination_conf` (§3.6). A key in the query string is never accepted: Cloudflare turns `header_*` parameters into headers, and any other query parameter is ignored.
- The resulting `destination_conf` is `<KET_PUBLIC_URL>/logpush/v1/<dataset>?header_Authorization=Bearer%20<key>` (`cloudflare_logpush.guide` builds it, §12). Anyone who can read the job at Cloudflare (Logs Read) sees the key in `destination_conf`; that is why it is a bound key that can only write this job's dataset into one env (§6.1).

### 10.2 Validation and ownership

- **Validation upload.** A gzipped body that decodes to `{"content":"tests"}` (one line) answers 200, writes nothing and sets the job binding's `verified_at`.
- **Ownership challenge.** Not required for HTTP destinations (§3.6). Ket still handles it so a future requirement does not break jobs: a body whose only line is an ownership file (`{"content": "<token>"}` with a token that is not `tests` **[verify the challenge body shape]**) is stored on the job binding for 10 minutes, and `cloudflare_logpush.create` (API mode) passes it to `…/logpush/ownership/validate` when Cloudflare asks for one.

### 10.3 Body handling

- `Content-Encoding: gzip` (Cloudflare always compresses; an uncompressed body is accepted too), decompressed as a stream with a cap of `KET_LOGPUSH_MAX_BODY_MB` (default 100, matching a job's `max_upload_bytes` of 100 MB set by Ket, §12) and a ratio guard (> 200× → 413).
- Output type NDJSON (the default; Ket's jobs set it explicitly). CSV and custom `record_template` jobs are refused at creation in API mode; in copy-paste mode a non-JSON line is rejected and counted (`bad_line`) and the job binding shows the reason.
- Lines are parsed one by one (`Jason`, 1 MiB per line), mapped by the dataset's mapper (§11) and appended to the edge WAL as the existing record kinds (`otel_log`, `otel_span`, `edge_http_log`, `event`), in chunks of ≤ 10 000 items, so a 1 GB upload never sits in memory as one term.
- **Answer.** 200 when every chunk is in the WAL (bad lines are counted, not fatal); 503 with `Retry-After` when the WAL is above its shed threshold, before reading the body. Because Logpush loses data a failing job did not deliver (§3.6), Ket never answers 4xx for a body it could parse partly, and the WAL shed threshold is the only refusal on a valid key.
- **Dedupe.** Like §5.3: `sha256(cfj_id, compressed body)` for 15 minutes (the compressed body is hashed so a retry is caught before decompression).

### 10.4 Copy-paste mode

`cloudflare_logpush.guide {env, dataset, scope}` creates a job binding and key and returns the `destination_conf`, the recommended `output_options` (`output_type: "ndjson"`, `field_names` of §11, `timestamp_format: "unixnano"`, `sample_rate`) and a ready `curl` for the jobs API, for admins who keep Cloudflare tokens out of Ket.

## 11. Dataset mapping

### 11.1 Included datasets

| Dataset (scope) | Lands in | Mapping |
|---|---|---|
| `workers_trace_events` (account) | `otel_logs` (`source = 'cloudflare:logpush'`) | one log per `Logs[]` entry (`Level` → severity, `Message` joined → body, `TimestampMs` → ts) and one invocation record per event (severity `INFO`, or `ERROR` when `Outcome` is `exception`, body `"<ScriptName> <EventType> <Outcome>"`, attributes `cloudflare.script_name`, `cloudflare.script_version.id`, `cloudflare.outcome`, `cloudflare.cpu_time_ms`, `cloudflare.wall_time_ms`, `cloudflare.ray_id` from `Event.RayID`, `http.request.method` and `url.full` from `Event.Request` with the query stripped as in 13 §20.1, `cloudflare.dispatch_namespace`, `cloudflare.entrypoint`); `Exceptions[]` → one `ERROR` log each with `exception.type` and `exception.message`, and a crash occurrence (§19 idea 2); `service_name` = `ScriptName` |
| `http_requests` (zone) | `edge_http_logs` (`edge_kind = 'cloudflare'`) | `RayID` → `edge_request_id`, `EdgeStartTimestamp` → ts, `ClientRequestMethod`, `ClientRequestPath` (query stripped), `ClientRequestHost`, `EdgeResponseStatus` → `status`, `EdgeEndTimestamp − EdgeStartTimestamp` → `total_ms`, `OriginResponseDurationMs` → `upstream_ms`, `EdgeColoCode` → `edge_region`, `ClientIP` per the env's `ip_mode`, `ClientRequestUserAgent`, bytes, `OriginResponseStatus` → `upstream_errors` text when 5xx, `CacheCacheStatus` → `cache_status`, `SecurityAction` → `security_action`, `WorkerScriptName` → `worker_script`; `request_id` matched by ray id (27 §10.2); `edge_only = 1` when no kept trace has the ray id |
| `firewall_events` (zone or account) | `otel_logs` (`service_name = 'cloudflare-security'`) and `edge_http_logs.security_action` of the same ray id | one log per event with `Action`, `Source`, `RuleID`, `Description`, `ClientIP` (per `ip_mode`), `ClientRequestPath`, `RayID`; the `cloudflare.security` count series (§15.2) |
| `audit_logs_v2` (account), `audit_logs` (fallback) | annotations (#431) and `otel_logs` | worker deploys, DNS, WAF, Page Rules and Logpush changes as annotations "Cloudflare: <action> <resource> by <actor email masked>" when the action is in the annotation list (default: worker deployments, WAF rules, DNS records, cache purges); every row also as a log |
| `nel_reports` (zone) | `otel_logs` (`service_name = 'cloudflare-nel'`) | Network Error Logging reports from browsers: the client's view of failed requests to the zone (DNS, TCP, TLS, HTTP errors) |
| `dns_logs`, `page_shield_events`, `spectrum_events`, `websocket_analytics` (zone), `access_requests`, `gateway_*`, `zero_trust_network_sessions`, `network_analytics_logs`, `dns_firewall_logs`, `casb_findings`, `account_abuse_protection_events` (account) | `otel_logs` (`service_name = 'cloudflare-<dataset>'`) | generic mapping: the record's timestamp field (the dataset's `*Timestamp*` field named in the mapper table, `Datetime` otherwise) → ts, the whole record as attributes (`cloudflare.<Field>`), body = a one-line summary per dataset (mapper table in `server/priv/cloudflare/logpush_datasets.json`, generated from Cloudflare's field lists at build time and checked by a test) |
| `ai_gateway_events` (account) | `ai_requests` as imported rows | §19 idea 4 |
| `zaraz_events` (zone) | `events` | §19 idea 5 |

Every dataset passes the env's PII policy at ingest (06 §5.4) like OTLP logs; `ClientIP` fields follow `ip_mode`; request paths drop query strings. A dataset Ket has no mapper for is refused when the job is created and, in copy-paste mode, by the endpoint (404 naming the dataset).

### 11.2 Volume control

- `http_requests` is the big one. Defaults for jobs Ket creates: `filter` dropping cache hits on static assets (`CacheCacheStatus` in `hit`, `stale`, `revalidated` and `EdgeResponseStatus` < 400 **[verify the filter grammar]**), `sample_rate` 1.0 for the rest, and the zones the admin picked. The mapping writes only the fields of §11.1 (`field_names` set to them), and edge rows expire with the request trace TTL (27 §10.1).
- `edge_http_logs` rows from Cloudflare without a Ket trace are written only when they are errors or blocks (`status ≥ 500`, a security action, or a worker exception) unless the job's `edge_mode` is `all`; this mirrors Railway's `errors` mode (27 §10.2), so `/requests` shows "edge only" rows that matter and the table does not grow by every CDN hit.

## 12. Logpush jobs from Ket

- `cloudflare_logpush.create {install, dataset, scope: {account | zone}, fields?, filter?, sample_rate?, edge_mode?}` creates the job binding and key, then `POST /accounts|zones/{id}/logpush/jobs` with `name: "ket-<env slug>-<dataset>"`, `destination_conf` (§10.1), `dataset`, `enabled: true`, `output_options {output_type: "ndjson", field_names, timestamp_format: "unixnano", sample_rate}`, `max_upload_bytes` 100 MB, `max_upload_interval_seconds` 30 (the minimum, for freshness), `filter`. Cloudflare validates the destination with the test upload (§10.2) before it accepts the job.
- `update` changes fields, filter, sample rate and `enabled`; `delete` deletes the job and revokes its key after confirmation; `cloudflare_logpush.list` also shows jobs Ket did not create whose `destination_conf` points at this Ket (matched by host), with "Adopt" (a binding is created and the job's header is rotated to its key).
- **Health** (§9) reads each job's `last_complete`, `last_error` and `error_message` every 5 minutes.
- Zone datasets need a zone scope: the flow lists the token's zones and creates one job per zone and dataset.

**As built (Milestone H, #582; §10–§12).** `KetWeb.Edge.Logpush` (the endpoint), `Ket.Cloudflare.Logpush` (`authenticate/3`, `admit/0`, `open/1`, `feed/2`, `finish/1`), `Logpush.Mapper`, `Logpush.Datasets`, `LogpushJob`, `LogpushJobs`; `BoundKey` and `Dedupe` are shared with the destinations, and `Ket.Traces.Edge` (the match of edge request ids to kept traces) with Railway. Migrations `20270201240001` and analytics `0582`. Ops: `cloudflare_logpush.list`, `get`, `create`, `update`, `adopt`, `rotate_key`, `delete`, `guide`; `cloudflare.status` lists the jobs, and the health check reads their state every 5 minutes. Differences:

- **Dedupe is per chunk**, not per compressed body (§10.3): the body is stored while it streams, so its hash is known only at the end. Chunks are cut by lines alone (2,000 lines or 2 MiB), so a retry gives the same chunks, and one of a half-stored body writes only the missing ones. A chunk of several WAL records writes its edge rows first (their tables replace by ray id) and remembers each record of logs, so a failure between them repeats no log.
- **Refusals on a valid key** besides the WAL's 503: 413 over a limit, 400 for broken gzip, 415 for another encoding and 404 for the wrong dataset. The first carries the job setting to lower; Ket sets `max_upload_bytes` and `max_upload_records` from its own limits.
- **Test upload and ownership.** Cloudflare's page documents `{"content": "test"}`; `test` and `tests` are both taken. An ownership file is a lone token or `{"content": "<token>"}`. HTTP destinations need none today; `create` answers a challenge when Cloudflare asks for one.
- **`guide` creates nothing**: it is a read. `create` without `integration` makes the row and the key and returns `destination_conf`, the body of the jobs API and a `curl` once.
- **Scopes.** Cloudflare has `http_requests` and `firewall_events` per zone and per account now; a job takes either, the zone being the default. The dataset file has 36 datasets, generated from Cloudflare's field lists by `scripts/cloudflare/logpush-datasets.mjs` (run by hand, its output is checked in). Left out: `dlp_forensic_copies` (request bodies), and `ai_gateway_events` and `zaraz_events`, which are #587's.
- **`firewall_events`** whose rule ended the request write an edge-only row unless `http_requests` already brought the request; the other events are logs only. A row that both bring keeps the later of the two.
- **Edge rows** match a kept trace of the ray id with or without its data center, in an env of the job's org. What has no column (origin status, worker status and CPU time, rule, TTFB, zone) is JSON in `response_details`. The rate cap drops whole chunks of rows over it and counts them (`limited`).
- **Annotations** use kind `deploy` for workers and the new automatic kind `infra` (22 §19) for the rest; `page_rules` and `logpush` are off unless the job asks. At most `KET_LOGPUSH_MAX_ANNOTATIONS` (50) per chunk; `last_error` counts the rest.
- **API mode writes outside the Op's transaction** (`prepare/3`), because Cloudflare uploads the test file before it answers: these Ops refuse to run inside an atomic batch. A PUT with `filter: ""` clears a filter **[verify: Cloudflare's reference does not say how a filter is removed]**.
- Not here: the `cloudflare.delivery` series and the silence alert (#581), the `cloudflare.security` series (#585), crash occurrences of worker exceptions (#587).

**As built (Milestone H, #588): §12 in the dashboard.** The Logpush step picks datasets and zones and lists the jobs it will make; what exists already for a dataset and zone is left out. The Logpush tab lists the jobs with "New job" and "Take over" for the unmanaged ones; a job's sheet edits its filter, share, edge mode, annotations and silence. Without a connection "New job" makes the values to paste (`destination_conf` and the `curl`).

# Part D — Correlation

## 13. Ray ids and trace context

Three ids join Cloudflare's view and Ket's:

| Id | Where Cloudflare has it | Where Ket has it |
|---|---|---|
| **Ray id** (`cf-ray`, `<16 hex>-<COLO>`; Logpush `RayID` holds the 16 hex digits) | every proxied request (request header to the origin), HTTP requests dataset `RayID`, Workers Trace Events `Event.RayID`, worker OTLP spans and logs (§4.3) | the new `edge_request_id` of a request that came through Cloudflare (§13.1) |
| **W3C trace id** (`traceparent`) | worker spans (§4.3); outgoing subrequests carry `traceparent` when Cloudflare propagates it, which it does not do to external origins yet (§3.3) | `request_traces` trace id: adopted from `traceparent` (13 §12.2) |
| **Ket request id** (`req_`, `ket-request-id` response header) | nowhere by itself; a worker can log it, and §13.3 makes the shipped helpers do so | `request_traces.request_id` |

### 13.1 Ket behind Cloudflare: the `cloudflare` proxy preset reads `cf-ray`

- When the `cloudflare` preset of 12 §3.2 is active and the peer is in Cloudflare's ranges, `KetWeb.Plugs.ClientIP` also reads `cf-ray` and `cf-worker` (the zone of the worker that made the subrequest, §3.3). From any other peer they are ignored, so a client cannot forge a ray id.
- The root span and the 27 §9.2 `request_traces` columns record: `edge_kind = 'cloudflare'`, `edge_request_id` = the ray id as sent (`[0-9a-f]{16}` with an optional `-<COLO>` suffix of 3–4 capitals; anything else is dropped), `edge_region` = the colo code after the dash (`FRA`, `SJC`, …). `edge_queue_us` stays 0: Cloudflare sends no request-start time by default; when the zone adds one with a Request Header Transform Rule (`concat("t=", to_string(http.request.timestamp.sec), ".", substring(concat("00", to_string(http.request.timestamp.msec)), -3))`: `http.request.timestamp.msec` alone is 0–999, [verified](https://developers.cloudflare.com/ruleset-engine/rules-language/fields/reference/http.request.timestamp.msec/)), the preset reads it exactly as Railway's (27 §9.2), and the Cloudflare guide (§26) shows the rule. `replica_*` columns are not touched (they describe Ket's own node).
- Span attributes: `cloudflare.ray_id`, `cloudflare.colo`, `cloudflare.worker` (from `cf-worker`) and `ket.edge.queue_us` when present. The tail decision variables (13 §16.2) gain nothing new: `edge_region` and `edge_queue_ms` from 27 §9.2 cover Cloudflare too.

### 13.2 Zone traces in front of Ket

When the zone in front of Ket has Cloudflare Traces with "Forward to origin" on (§3.3), the edge sends W3C trace context to Ket, Ket adopts it (13 §12.2) and Ket's root span's parent is Cloudflare's edge span. If zone traces can be exported to a destination **[verify]**, the edge spans arrive through §5 and draw above Ket's root; otherwise the parent shows as "Cloudflare edge (not exported)" with the ray id. The guide (§26) and API mode (§19 idea 7) turn "Forward to origin" on for the zone in front of Ket.

### 13.3 Worker → Ket

- Today a worker's `fetch` to Ket carries no `traceparent` (§3.3). So a worker calling Ket (the AI proxy, flag evaluation, ingest or a custom route) is joined by ray id: the subrequest reaches Ket with its own `cf-ray` (and `cf-worker`) when Ket is behind Cloudflare, and the worker's invocation carries the ray id of the request that started it. Ket records the subrequest's ray id (§13.1); the worker span is found by its `cloudflare.ray_id`, and Logpush `http_requests` rows give `ParentRayID` for worker subrequests, which links the two rays.
- The `@ket/js` edge build (02 §14) also sends `ket-edge-ray: <the invocation's ray id>` on its own calls to Ket from a worker (read from `request.headers.get("cf-ray")` of the incoming request), so the join works when Ket is not behind Cloudflare. Ket stores it as a `request_traces.links` entry `cloudflare_ray:<ray>` (new link kind, §13.5).
- When Cloudflare propagates W3C context to external origins (announced as "up next", §3.3), Ket adopts `traceparent` as for any caller and the worker span becomes the parent of Ket's root with no change here; #583 has a fixture for that case.

### 13.4 Ket → customer worker

The customer's app behind Cloudflare calls Ket's SDK endpoints from the browser; those requests do not pass the customer's worker. When a customer worker is itself called by Ket (a script's `fetch`, a destination, an endpoint behind a custom route), Ket sends `traceparent` (13 §15) and, with `observability.traces.propagation_policy = "accept"` on that worker (§3.3; API mode offers to set it for workers Ket calls), the worker's spans join Ket's trace.

### 13.5 Joins at read time

- **OTLP spans to request traces.** Kept traces with an `edge_request_id` or a trace id that also appears with `source = 'cloudflare'` in `otel_spans` show the worker spans in the waterfall. The lookup is one bounded query per detail view: by trace id (bloom filter on `otel_spans.trace_id`, 12 §6.2) and, when no trace id matches, by the `cloudflare.ray_id` attribute (§4.3) of `source = 'cloudflare'` rows within ±2 min of the request. No new column: the time bound and the `source` filter keep the attribute read small, and a ray id lookup is rare (detail views only).
- **Logpush rows to request traces.** HTTP requests rows go to `edge_http_logs` with `edge_kind = 'cloudflare'`, `edge_request_id` = ray id, and `request_id` filled when a kept trace has that ray id, through the 27 §10.2 matcher (no new mechanism). Workers Trace Events rows land in `otel_logs` with the ray id in their attributes (§11).
- **New link kind** `cloudflare_ray` in `Ket.Trace.Links` (13 §15.5): id = ray id, route `/requests?edge=<ray>` (the edge-only view, §14), permission `analytics:read`, reverse link: the edge row's `request_id`.

**As built (Milestone H, #583).** `Ket.Trace.Edge` (`read/3` clause `cloudflare`, `ray/1`, `caller_ray/1`), `Ket.Traces.Workers` (the read-time joins) and `Ket.Cloudflare.Edge` (the `edge` field, `cloudflare_edge.http_log` and `cloudflare_edge.http_log_instance`). No migration. Differences:

- Behind both edges (Cloudflare in front of Railway) `cloudflare` wins; the Railway request id is then not recorded.
- The window is `KET_CLOUDFLARE_JOIN_WINDOW_S` (120, 1–3600). A Worker span starts before Ket's root, so the trace id read also starts that much earlier (at least 60 s: Railway's spans of 27 §10.3 use the same read). Ket's own spans come first under its 5,000 span limit.
- The ray joins run in this order: trace id; the request's own ray and the `cloudflare_ray` links together; the `ParentRayID` of the stored HTTP row. Later ones run only when the earlier ones found nothing. A failed ray read is logged and leaves the Worker out of the answer.
- `ket-edge-ray` counts from any peer. It is a claim, so it becomes a link and never an edge column. The SDK sends it inside `withRequest(request, fn)` of the edge build.
- Worker spans are marked by the row's `source`, not by an attribute the sender could write. The trace export (12 §7.4) leaves them out: they came from outside.
- A ray id is looked up by its 16 digits everywhere; stored rows of Logpush have no data center.
- 13.2: Ket cannot tell a zone's trace context from the caller's, so an unknown parent reads "Not exported (Cloudflare or the caller)".
- 13.4 needs nothing on Ket's side (Ket already sends `traceparent`); setting the propagation policy is #581.

## 14. Request detail and waterfall

- **Edge section** (27 §11.1) with `source: "cloudflare"`: colo, ray id (copy), edge status vs origin status (from the HTTP requests row: `EdgeResponseStatus`, `OriginResponseStatus`), cache status, security action and rule (firewall events joined by ray id), worker script and outcome, CPU and wall time (Workers Trace Events or span attributes), bytes, TLS and HTTP protocol, and "Open in Cloudflare" (the Workers Observability event view or the Security Events view for the ray id **[verify the URL patterns]**).
- **Waterfall.** Real worker spans from the OTLP export draw above Ket's root (or beside it when the worker called Ket as a subrequest), with Cloudflare's own spans (KV, R2, D1, fetch subrequests, §4.3) nested. Without worker spans, the 27 §11.2 synthetic edge bar is drawn from the HTTP requests row: `EdgeStartTimestamp` to `EdgeEndTimestamp`, with an origin segment of `OriginResponseDurationMs` **[verify field]** aligned to Ket's root. Real spans replace the synthetic bar.
- **Logs tab.** Worker `console.*` lines for the same ray id or trace id (from OTLP logs or Workers Trace Events) listed next to Ket's script logs.
- **`/requests`.** The 27 §11.2 filters (edge region, edge status, edge only) work for `edge_kind = 'cloudflare'`; a new filter "edge kind" (railway, cloudflare) and a column ray id (hidden by default). Edge-only rows from Cloudflare are requests that Cloudflare answered without Ket (cache hits are excluded by default, §11.2; WAF blocks, origin errors 52x and worker-only responses are shown).
- **`/traces/$traceId`** (12 §6.4) shows the same worker spans with a Cloudflare source chip and, when a kept Ket request trace shares the trace id, a "Request trace" link.

**As built (Milestone H, #584).** `components/requests/cloudflare.tsx` (facts, Logs view), `edge.tsx`, `lib/requests.ts`. Differences:

- "Open in Cloudflare": neither view takes a ray id in its URL, so it opens `?to=/:account/<zone>/security/analytics/events` when a rule acted, else `?to=/:account/workers-and-pages/observability`.
- Rows of both edges come from `railway_edge.list` (new filter `edge_kind`); there is no `cloudflare_edge.list`. The table was shared from the start.
- The Logs view reads `otel_logs.search` by trace id and by ray id, 5 minutes around the request, and adds the script log lines of the trace.
- `/requests?edge=<ray>` (the route of the `cloudflare_ray` link) opens that ray's page.
- The HTTP row stores the TLS version too (`ClientSSLProtocol`); jobs created before #583 with a hand-picked field list need the field added.
- The security action comes from the HTTP row, else from the newest firewall event of the ray.

# Part E — Worker metrics

## 15. GraphQL analytics poller (`Ket.Cloudflare.Poller`, jobs role)

### 15.1 Monitors (extends 27 §6.2)

- **One platform monitor per tracked worker**: `krm_monitors` row with `platform = 'cloudflare'`, `platform_ref` `{account_id, script_name}`, `group_key` `cloudflare:<account id>`, name `cf.<script-slug>` (26 §5.1 name rule, deduplicated). Workers are tracked by `cloudflare_workers.track` (preselected in the connect flow to the workers whose export Ket turned on); a worker that disappears from the account's script list for 24 h is `retired` (27 §6.2 state) and deleted after `retired_keep`.
- **State** comes from the data: `online` while the last poll returned requests or the worker exists, `degraded` when its error ratio over the last 15 min is above 5 % (default, per monitor), `offline` never (a worker with no traffic is not down); **krm.statusChanged** fires on these changes as for every monitor.
- Cloudflare monitors have no token, no agent API and no config editor; their settings are the tracked-worker settings.

### 15.2 Streams and mapping

One Oban cron job per minute per install (unique, as `Ket.Railway.Poller`), running the due streams in priority order within the budget:

| Stream | Query | Default every |
|---|---|---|
| Workers | `workersInvocationsAdaptive` per account, `filter: {datetime_geq: watermark − 10 min, datetime_leq: now − 2 min}` grouped by `datetime` (minute), `scriptName`, `status`, all tracked scripts in one query (`scriptName_in`) **[verify the filter name]** | 5 min |
| Scripts | `GET /accounts/{id}/workers/scripts` (existence, last modified, observability settings) | 15 min |
| Zone traffic (opt-in per zone) | `httpRequestsAdaptiveGroups` by minute and `edgeResponseStatus` class **[verify the dataset name]** | 5 min |
| Usage (§19 idea 8) | the account's Workers usage | 1 h |

| Cloudflare | Ket metric (unit, kind) | Labels |
|---|---|---|
| `sum.requests` | `cloudflare.worker.requests` (`{request}`, counter by accumulation) | `cloudflare.status` (`success`, `clientDisconnected`, `scriptThrewException`, `exceededResources`, `internalError` **[verify]**) |
| `sum.errors` | `cloudflare.worker.errors` (`{request}`, counter) | |
| `sum.subrequests` | `cloudflare.worker.subrequests` (`{request}`, counter) | |
| `quantiles.cpuTimeP50`, `cpuTimeP99` | `cloudflare.worker.cpu_time` (`us`, gauge **[verify unit]**) | `quantile` = `0.5`, `0.99` |
| wall time quantiles **[verify field names]** | `cloudflare.worker.wall_time` (`us`, gauge) | `quantile` |
| zone traffic | `cloudflare.zone.requests` (`{request}`, counter) | `http.response.status_class`, `cloudflare.zone` |
| firewall events (from Logpush, §11.1) | `cloudflare.security.events` (`{event}`, counter) | `cloudflare.action`, `cloudflare.source` |

- Every series carries `cloudflare.account`, `cloudflare.script` (workers) or `cloudflare.zone`; names follow 26 §4.1 and join the KRM catalog under the collector name `cloudflare`.
- Points go through the `krm` WAL record kind and batcher (26 §12.4) as if a monitor had sent them; minutes up to 10 min old are re-read each poll and replace earlier points through the 26 §12.1 replace key, because "the newest few minutes" lag (§3.7).

### 15.3 Budget and backfill

- GraphQL allows 300 queries per 5 minutes per user (§3.7). Ket uses at most `cloudflare.budget_share` of it (default 30 %), with one query per account per stream, so 20 accounts at the defaults use 20 queries per 5 minutes. Over budget, streams stretch as in 27 §7.3; a rate-limit error pauses the token's streams until the next window.
- `cloudflare_metrics.backfill {worker, days}` (default 7, at most 31 = the adaptive retention) reads hourly-grouped history in 1-day chunks through the late-data path of 26 §12.2, so the 1 h and 1 d rollups fill.

### 15.4 Alerts, queries, Grafana (reused from 26)

- `krm.metric` works on Cloudflare monitors unchanged ("errors of worker `api` / requests > 2 % for 10 min", "p99 CPU time > 40 ms").
- New catalog metrics (#232 engine): `cloudflare.delivery` (a destination or Logpush job is silent or failing, §9), `cloudflare.exceptions` (worker exceptions per minute from spans, Logpush or a Tail Worker, by script), `cloudflare.security` (security events per minute by action).
- Shipped rules (seeded disabled, no route): worker error ratio > 2 % for 10 min, a delivery silent 30 min, exceptions > 10 per minute over 15 min (Logpush batches arrive minutes late).
- `krm_metrics.query`, `utils.metrics`, the PromQL subset (`job = "cloudflare"`, `instance = <monitor>`) and generated Grafana dashboards (26 §17.2: "Cloudflare: workers" and "Cloudflare: worker (`$script`)") read them like any KRM series; the "Cloudflare worker" board template joins `dashboards.templates` (tiles: requests, errors, CPU and wall time, exceptions, recent worker logs and traces through the 21 §7 tiles).

**As built (Milestone H, #581).** `cloudflare.delivery` (`Ket.AlertRules.CloudflareDelivery`): env scope, count, filters and group-by `kind` (`destination`; Logpush jobs join with #582), `name`, `signal`, `state`. Without a `state` filter it counts `failing`, `export_removed` and `silent`. The seeded rule "Cloudflare delivery silent or failing" (> 0, by `name`) is disabled and without routes; the silence time is the destination's, not the rule's.
**As built (Milestone H, #585).** `Ket.Cloudflare.Queries` (every GraphQL query as `Ket.Railway.GQL` data, validated in a test against `server/priv/cloudflare/graphql_schema.json`, which `scripts/cloudflare-graphql-schema.mjs` writes), `Mapping` (pure), `Poller` (Oban cron, state in the install's cursor under `metrics`), `Monitors`, `Workers`, `Events`, `Ket.AlertRules.Cloudflare`. Resolved **[verify]** items: the script filter is `scriptName_in`; the minute and hour dimensions are `datetimeMinute` and `datetimeHour`; CPU and wall time quantiles are `cpuTimeP50|P99` and `wallTimeP50|P99` in microseconds; the zone dataset is `httpRequestsAdaptiveGroups` with `edgeResponseStatus`, end-user requests only (`requestSource = "eyeball"`). The types a saved introspection does not cover are written by hand from Cloudflare's documentation and listed in the snapshot under `not_introspected`; running the script with a token replaces them.

- **Late minutes.** KRM counters are running totals, Cloudflare reports counts per minute and corrects them. Each series keeps its total before the last 15 minutes and the counts of those minutes; a re-read puts the new counts in and writes only the points whose total changed, which replace the stored ones through the 26 §12.1 key. A new series starts with a 0 one minute earlier. A full answer (10 000 rows) is read again in halves.
- **Two queries per account and 100 workers** (counts by status, quantiles without it), so 20 accounts use 40 queries per 5 minutes, not 20. Zones take one query each and are in the install's `traffic_zones` (at most `KET_CLOUDFLARE_MAX_TRAFFIC_ZONES`, 50). `budget_share` and `metrics_every_s` are install settings; the share is per install.
- **Tracked workers** live in the install's config (`workers`, `worker_envs`, `worker_error_ratios`), set by `cloudflare_workers.track|untrack`. A worker nobody ever saw gets no monitor.
- **Backfill** covers workers, not zones, and ends at the first live minute. A gap after an outage is read by the normal stream, at most `KET_CLOUDFLARE_METRICS_CATCHUP_H` back.
- **Exceptions** are counted per path (spans, OTLP invocation logs, `cloudflare:logpush`, `cloudflare:tail`) and the largest path counts, because one exception can arrive on several. The Logpush and Tail Worker rows are #582 and #586: `Ket.Cloudflare.Events` reads the `source` and `event_name` values this plan gives them.
- **Added**: the alert metric `cloudflare.error_ratio`, because a `krm.metric` rule cannot divide two series; the shipped error rule uses it. The "delivery silent" rule comes with `cloudflare.delivery` (#581), into the same seeded set (`alerts_cloudflare_seeded`).

# Part F — Ket to Cloudflare

## 16. Inbound OTLP at Cloudflare: not possible

Cloudflare's observability documents export only; there is no OTLP ingest endpoint for third parties to send traces, logs or metrics into Workers Observability (§3.1; inferred from the docs having no ingest endpoint, re-checked by #590 before release). So Ket does **not** add an "export to Cloudflare" target. What exists instead:

- Workers Analytics Engine is written only from inside a worker through its binding (§3.7), so Ket's data could reach it only through a worker the customer deploys; not planned (no Cloudflare view would show it better than Ket does).
- Ket's spans already join a worker's trace in Ket (§13.2), and when Cloudflare starts propagating `traceparent` to external origins (§3.3), Ket's response `traceresponse` and request ids let Cloudflare-side tooling find Ket's part by id.
- If Cloudflare adds OTLP ingest later, the existing `otlp` kind (12 §6.3) exports to it with no new code; #590 re-checks the docs.

# Part G — Common

## 17. Ops

All are in the Op registry (REST, MCP, the agent's tools, scripts through the Op bridge), R-3. Install-level Ops live under `/api/v1/orgs/:org_id/integrations/:id/cloudflare`; env-level reads under `/api/v1/environments/:env_id/cloudflare`.

| Op | Permission | What |
|---|---|---|
| `cloudflare.token_check` | `integrations:admin` | §8.3: verifies a Cloudflare API token, lists the accounts and zones it reaches and the permission probes; `rest` and MCP, the token is never echoed |
| `cloudflare.connect` | `integrations:admin` | §8.4: creates the install with the token; `rest`-only (carries a token) |
| `cloudflare.status` | `integrations:read` | install health, API budget, destinations, Logpush jobs, workers with their observability state |
| `cloudflare_destinations.list`, `cloudflare_destinations.get` | `integrations:read` | §6: destination bindings with their key (prefix only), signals, counters, last delivery |
| `cloudflare_destinations.create` | `integrations:admin` + `keys:write` | §6.2: binding plus a newly minted key; returns the paste values once (copy-paste mode) or pushes them to Cloudflare (API mode); `rest`-only |
| `cloudflare_destinations.update`, `cloudflare_destinations.delete` | `integrations:admin` | signals, env mapping, sampling, limits; delete revokes the key and, in API mode, deletes the destination at Cloudflare after confirmation |
| `cloudflare_destinations.rotate_key` | `integrations:admin` + `keys:write` | §6.3: new key, previous one valid for the grace; API mode updates the destination header itself |
| `cloudflare_destinations.guide` | `integrations:read` | §8.2: the paste values (key masked unless just created), the wrangler snippet in TOML and JSONC, and the dashboard path |
| `cloudflare_workers.list` | `integrations:read` | workers of the account with their observability settings, destinations in use and last deploy (API mode) |
| `cloudflare_workers.enable`, `cloudflare_workers.disable` | `integrations:admin` | §8.4: turns traces and/or logs export on or off for chosen workers through the script settings API; returns the wrangler diff to commit |
| `cloudflare_logpush.list`, `cloudflare_logpush.get` | `integrations:read` | §12: Logpush jobs Ket created or adopted, with dataset, fields, state and last error |
| `cloudflare_logpush.create`, `cloudflare_logpush.adopt`, `cloudflare_logpush.rotate_key` | `integrations:write` + `keys:write`; with a connection also `integrations:admin` where it lives | §12: create a job (by hand or at Cloudflare), take over one that already delivers here, replace its key; `create` and `rotate_key` are `rest`-only |
| `cloudflare_logpush.update`, `cloudflare_logpush.delete` | `integrations:write`, `integrations:delete`; with a connection also `integrations:admin` | §12: change and remove a job, at Cloudflare too when Ket made or adopted it |
| `cloudflare_zones.list` | `integrations:read` | §12, §13.2: the zones a connection's token reaches, searched by domain |
| `cloudflare_logpush.guide` | `integrations:read` | §10.4: the `destination_conf` string, body and field list to paste in copy-paste mode |
| `cloudflare_edge.http_log` | `analytics:read` | one Cloudflare HTTP request row by ray id or Ket request id (§14); masked without `pii:read` |
| `cloudflare_metrics.streams`, `cloudflare_metrics.backfill` | `monitors:read` / `monitors:write` | §15: stream intervals, watermarks, throttling; history backfill |
| `cloudflare_workers.track`, `cloudflare_workers.untrack` | `monitors:write` | §15.1: which workers become platform monitors |
| `integrations.*` (existing) | existing | the `cloudflare` kind's install, credentials, health, runs, `integrations.query` for Workers Logs (§19 idea 6) |
| `request_traces.get` (extended) | existing | the `edge` field with `source: "cloudflare"` (§14) |
| `alert_rules.metrics` (extended) | existing | §15.4 |

## 18. Scripts and hooks

### 18.1 `utils.cloudflare`

Capability `cloudflare: "read" | "admin"` (`read` is included in `capabilities("all")`, R-26; `admin` must be granted by name because it changes the customer's Cloudflare account):

```ts nocheck planned script API (R-47): lands in packages/script-types/index.d.ts and the 03 §7 block with #586
interface CloudflareDestination {
  id: string; name: string; signals: ReadonlyArray<"traces" | "logs">; envId: string;
  cloudflareName: string | null; mode: "paste" | "api" | "tail"; lastDeliveryAt: EpochMs | null; itemsLastHour: number;
}
interface CloudflareWorker {
  name: string; accountId: string; traces: boolean; logs: boolean;
  destinations: ReadonlyArray<string>; headSamplingRate: number | null; tracked: boolean; lastDeployAt: EpochMs | null;
}
interface CloudflareEdgeLog {
  rayId: string; ts: EpochMs; method: string; host: string; path: string; status: number; originStatus: number | null;
  colo: string; cacheStatus: string | null; securityAction: string | null; workerScript: string | null; totalMs: number | null;
}
interface CloudflareLogpushJob { id: string; dataset: string; enabled: boolean; lastComplete: EpochMs | null; lastError: string | null }
interface CloudflareApi {
  destinations(): Promise<ReadonlyArray<CloudflareDestination>>;
  workers(): Promise<ReadonlyArray<CloudflareWorker>>;
  edgeLog(rayOrRequestId: string): Promise<CloudflareEdgeLog | null>;
  logpushJobs(): Promise<ReadonlyArray<CloudflareLogpushJob>>;
  setWorkerExport(worker: string, q: { traces?: boolean; logs?: boolean }): Promise<{ ok: boolean; wranglerDiff: string }>;
}
interface Utils { cloudflare: CloudflareApi }
interface Capabilities { cloudflare?: "read" | "admin" }
```

`setWorkerExport` needs `admin`. Metrics are read through `utils.metrics` (26 §15.2) with the `cloudflare.*` names and labels of §15.2; spans and logs through `utils.obs` (21 §10) with `source: "cloudflare"`.

### 18.2 Hook families (roles per R-36; added to `HookCatalog`, `hooks.json`, `index.d.ts` and 03 §6.2 by #586)

| Family | Role | Keyed | Sync | What |
|---|---|---|---|---|
| **cloudflare.workerException** | trigger | no | `.background` | a worker invocation ended with outcome `exception` (from an OTLP span status, a Workers Trace Events row or a Tail Worker batch), with the worker, ray id, exception name and message, and the linked Ket request id when known |
| **cloudflare.deployChanged** | trigger | no | `.background` | a tracked worker got a new deployment or version (§19 idea 3) |
| **cloudflare.deliveryChanged** | trigger | no | `.background` | a destination or Logpush job went silent, recovered, or Cloudflare reported a job error (§9) |

**As built (Milestone H, #586).** `Ket.Cloudflare.Script` (`utils.cloudflare`), `Ket.Cloudflare.Hooks` (the three families) and `Ket.Cloudflare.DeliveryWatch` (each minute on one node). Differences:
- `capabilities("all")` gives `cloudflare: "read"`; `"admin"` is refused unless named, as for Railway. `workers()`, `destinations()` and `logpushJobs()` answer for the script's env only. `edgeLog` runs the Op `cloudflare_edge.http_log` and takes a ray id or a request id.
- `setWorkerExport` uses the install's destinations of the script's env and writes the worker as `cloudflare_workers.enable` does; `wranglerDiff` is what the repository needs. It is audited like the Op.
- `workerException` fires once per exception (§19 idea 2), also with `KET_CLOUDFLARE_CRASHES=false`. `deployChanged` fires once per new active deployment; the first one Ket sees of a worker is only remembered.
- `deliveryChanged` has `change` (`silent`, `failing`, `export_removed`, `recovered`). It compares the delivery state with the one last reported (`watch_state`, new on both tables), so a restart fires nothing twice.

## 19. Other ideas (beyond the ruling)

Each is **included by default** (owner rule: features default yes) unless marked otherwise.

1. **Tail Worker template.** `packages/cloudflare-tail` (a small TypeScript worker, built and tested with the JS packages): a Tail Worker that turns `TraceItem`s into OTLP/JSON logs (one invocation record, its `logs[]` and `exceptions[]`, the ray id from `event.request` headers, `scriptName`, `outcome`) and posts them to `/otlp/v1/logs` with a destination key whose binding has `mode = 'tail'` (rows get `source = 'cloudflare:tail'`). For accounts that want exceptions and logs without destinations or Logpush, and as a second path that also works on dispatch namespaces. Copy-paste mode shows the `tail_consumers` snippet and a `wrangler deploy` command; API mode uploads the worker (`PUT /accounts/{id}/workers/scripts/ket-tail` **[verify the multipart upload shape]**) and adds it to the chosen workers' `tail_consumers` on request. Included.
2. **Worker exceptions as crashes.** Exceptions from OTLP spans (`exception` span events, `cloudflare.outcome = exception`), Workers Trace Events and the Tail Worker become crash occurrences (06) with platform `cloudflare-worker`, release = `cloudflare.script_version.id`, grouped by script, exception type and the top frame of the stack, tagged with the ray id and trace id, so they get issues, alerts, assignment and the crash UI; **cloudflare.workerException** fires per occurrence. The same exception seen through two paths (span and Logpush) is one occurrence (dedupe by ray id and exception index). Included.
3. **Deploy annotations.** The scripts stream (§15.2) reads each tracked worker's deployments (`GET /accounts/{id}/workers/scripts/{name}/deployments` **[verify]**) and `audit_logs_v2` rows when that job exists; a new version becomes an annotation ("Cloudflare: deployed `api` v3f2a…"), fires **cloudflare.deployChanged**, and re-checks that the worker still exports to Ket (§8.4 step 3). Included.
4. **AI Gateway events.** The `ai_gateway_events` Logpush dataset mapped to `otel_logs` with GenAI attributes (`gen_ai.provider.name`, `gen_ai.request.model`, `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`, cost, cache status, gateway id **[verify the field list]**) and a "Cloudflare AI Gateway" board template, so AI traffic that does not go through Ket's proxy is visible next to it. Prompts and responses are not mapped (06 PII rules; the dataset's body fields are left out of `field_names`). Included.
5. **Zaraz events.** `zaraz_events` mapped to Ket `events` with `source = 'import:cloudflare_zaraz'` (12 §9.5) when the record carries an event name and a client id **[verify the record shape; the mapper is dropped if Zaraz logs are debug records only]**; deduped against Ket's SDK events by 12 §9.4. Off by default (one checkbox). Included.
6. **Workers Logs as a federated source and backfill.** The `cloudflare` kind provides `otel_federated` and `otel_backfill` (21 §4.3–§4.4) over the telemetry query API (§3.4): `/logs`, trace detail and tiles can include Cloudflare's stored Workers Logs (7 days) without copying them, and the connect flow offers "import the last 7 days" so `/logs` is not empty on day one. Only where the account persists logs at Cloudflare. Included.
7. **Zone trace context setup.** API mode turns on "Forward to origin" (and, if chosen, "Incoming trace context: accept") for the zone in front of Ket and for zones the admin picks **[verify the zone Traces API]**; copy-paste mode shows the dashboard path. Included.
8. **Usage and cost.** Workers usage (requests, CPU milliseconds) and Observability ingest per account into `cloudflare.usage.*` series hourly, with an estimate card on the integration page (labelled approximate, priced from §3.5 and Workers pricing kept in a dated table in `server/priv/cloudflare/pricing.json`). Included.
9. **Cron and queue health.** Workers with cron triggers (`GET /accounts/{id}/workers/scripts/{name}/schedules` **[verify]**) get a schedule check: a missed run (no invocation with `faas.trigger = timer` within the expected minute plus a grace) fires the alert metric `cloudflare.cron` and shows on the worker's monitor; queue consumers get backlog and retry counts when the GraphQL queue datasets are available **[verify]**. Included.
10. **Ray id lookup everywhere.** The command palette, `/requests` search and `/logs` search accept a ray id (`230b030023ae2822-SJC` or the 16 hex digits) and open the matching Ket request trace, Cloudflare edge row, worker trace or logs. Included.
11. **Restrict destination keys to Cloudflare ranges** once the delivery source addresses are confirmed (§6.1). Included (off until confirmed).
12. **Cloudflare Ops in the agent.** The dashboard agent and MCP get the Cloudflare Ops with the usual exposure, so "why did worker `api` fail at 14:00" reads exceptions, logs, metrics and edge rows. Included (no new code beyond the Ops).
13. **Other edge log pushes** (Fastly real-time logging, CloudFront real-time logs, Vercel log drains, Netlify log drains) on the same Logpush-style endpoint and `edge_kind` values. **Not included**: each needs its own research and ruling.

**As built (Milestone H, #587).** Ideas 1 to 12; the dashboard page and the usage card are #588.
1. `packages/cloudflare-tail`, compiled into `server/priv/cloudflare/tail_worker.js`, which the server hands out and uploads (`Ket.Cloudflare.TailWorker`). Ops `cloudflare_tail.create`, `attach`, `detach`, `guide`. The upload is multipart with a `metadata` part, `main_module` and a `secret_text` binding for the key ([metadata](https://developers.cloudflare.com/workers/configuration/multipart-upload-metadata/)). A deploy that drops `tail_consumers` is reported like a dropped export.
2. `Ket.Cloudflare.Exceptions`. The dedupe key is worker, invocation and the place among the invocation's different exceptions. The invocation is the ray id; without one the cron and its scheduled minute, or the event time (`cloudflare.event_time`, set by the Logpush mapper and the Tail Worker), and the invocation id. An exception known only by its outcome waits `KET_CLOUDFLARE_EXCEPTION_WAIT_S` for a path with details. Without a stack the normalized message is part of the fingerprint.
3. `Ket.Cloudflare.Deploys`, in the `scripts` stream. An `audit_logs_v2` row about a worker only makes the poller look at once, so there is one annotation per deployment.
4. `ai_gateway_events` in the dataset table, without its body fields; board template `cloudflare_ai_gateway`. LogQL labels `gen_ai_…` now find the attributes `gen_ai.…`.
5. `zaraz_events` has event records (`zaraz.track`), so the mapper stays. The event needs a user or client id among its properties. Off unless a job for the dataset is created.
6. `Ket.Cloudflare.WorkersLogs`: `otel_federated` and `otel_backfill` for logs. Traces are not federated: the telemetry query API answers with events, not with whole traces. A line that came over another path with another text or time is stored twice by the import, so its range must end where the export began.
7. `cloudflare_zones.tracing` and `set_tracing` (beta API at Cloudflare, permission Zone Observability). The state before is kept and `cloudflare.remove` puts it back.
8. `cloudflare_usage.get` and the hourly series on the monitor `cf.account.<id>`; prices in `server/priv/cloudflare/pricing.json` with the day they were read.
9. `Ket.Cloudflare.Crons`: runs are found in the stored traces and logs, not at Cloudflare. A worker whose runs come only over sampled paths (head sampling, a destination's `sample_ratio`, a job's `sample_rate` or filter) is `sampled`, never `missed`; the newest missed run stays until a run comes; expressions with `L`, `W`, `#` or both a day of the month and a weekday are `unsupported`. `KET_CLOUDFLARE_CRON_GRACE_S` (600). Queues: backlog and retries from the GraphQL queue datasets.
10. The palette opens a request by ray, request, AI or trace id; the search of Logs turns a ray id into a filter on `cloudflare.ray_id`; `/requests` took them since #584.
11. `KET_CLOUDFLARE_RESTRICT_IPS`, off: Cloudflare still does not document the source addresses.
12. The Ops are in the `integrations` toolset, `cloudflare_crons.list` in `monitors`. Ops that answer with a key are REST only.

## 20. Data model summary

**Analytics (ClickHouse, DuckDB and Doris; parity per 11 §4):**

| Table | Change | DSR |
|---|---|---|
| `otel_spans`, `otel_logs`, `otel_traces` | Cloudflare rows with `source = 'cloudflare'` (OTLP export), `'cloudflare:logpush'` (Workers Trace Events and other log datasets) or `'cloudflare:tail'` (§19 idea 1), and `integration_id` = the install; no new columns | existing (`user_id` from the 12 §6.2 linking) |
| `edge_http_logs` (27 §10.1) | rows with `edge_kind = 'cloudflare'`; new columns `cache_status`, `security_action` (LowCardinality(String), empty for Railway) and `worker_script` (String) | unchanged (`subject_columns=user_id` plus erasure by matched `request_id`) |
| `request_traces` | none: the 27 §9.2 `edge_*` columns hold Cloudflare values (§13.1) | unchanged |
| `krm_samples`, `krm_rollups`, `krm_series` | none: Cloudflare series under Cloudflare platform monitors (§15) | exempt (`no_subject`), unchanged |

**App DB (Postgres, SQLite, Turso; adapter-neutral per 01 §5.3):**

| Table | Id | Notes |
|---|---|---|
| `cloudflare_destinations` | `cfd_` | one per Cloudflare OTLP destination Ket serves: `integration_id` (nullable: copy-paste mode needs no install), `env_id`, `name`, `signals`, `key_id` (the bound `sk`), `cloudflare_name` and `cloudflare_ref` (API mode), `mode` (`paste`, `api`, `tail`), `verified_at`, `sample_ratio`, `limits`, `service_map` (worker → Ket service name), counters flushed every minute (`items_total`, `rejected_total`, `last_delivery_at`, `last_error`) |
| `cloudflare_logpush_jobs` | `cfj_` | one per Logpush job delivering to Ket: `integration_id`, `env_id`, `dataset`, `scope` (`account` or `zone` and its id), `cloudflare_job_id`, `key_id`, `fields`, `filter`, `mode`, counters as above |
| `krm_monitors` | `krm_` | `platform = 'cloudflare'` service monitors per tracked worker (§15.1); the 27 §6.2 columns, no new ones |
| `api_keys` | `key` | new nullable column `binding` (JSON `{kind, id}`) restricting a key to one destination or job (§6.1) |
| `integrations` | `int_` | kind `cloudflare`; config holds account ids, zones, tracked workers and poll settings; the API token in `credentials_enc` |

**WAL:** no new record kinds (OTLP record kinds of #235, `edge_http_log` of #567, `krm` of #552). **Object storage:** none.

**As built (Milestone H, #580).** `cloudflare_destinations`: `signal` instead of `signals`, `items_per_min` instead of `limits`, no `cloudflare_name` (`name` is the name at Cloudflare), and the counters `requests`, `items`, `bytes`, `rejected`, `deduped`, `sampled`, `limited`, with `last_delivery_at`, `last_error` and `last_error_at`. They are counted per node and flushed every minute. The table is in the `env` backup class. `cloudflare_logpush_jobs` (#582) has the same counters and class, plus `scope_id`, `scope_name`, `sample_rate`, `edge_mode`, `annotate`, `enabled`, the ownership file for 10 minutes and what Cloudflare last said of the job.

**As built (Milestone H, #581).** `cloudflare_destinations` also has `account_id`, `previous_key_id` (the key a rotation replaced, until the new one delivers), `silence_after_s` and Cloudflare's side (`cloudflare_last_complete`, `cloudflare_last_error`, `cloudflare_error`, `cloudflare_problem`, `cloudflare_workers`, `cloudflare_checked_at`). New table `cloudflare_worker_exports` (`cfw_`): one row per worker Ket turned on (`integration_id`, `account_id`, `script`, `destinations`, `before`, `written`, `state`, `removed_at`, `deployed_at`, `deployed_from`, `checked_at`), deleted with its install.

**As built (Milestone H, #586, #587).** `watch_state` on `cloudflare_destinations` and `cloudflare_logpush_jobs` (the delivery state last reported), `silence_after_s` on the latter. No new table and no new ID prefix.

## 21. Permissions

- No new permission resource. Connecting, destinations, worker settings and Logpush jobs need `integrations:admin` at the install's scope (copy-paste destinations without an install need `integrations:write` in the env plus `keys:write` for the key); reads need `integrations:read`.
- Cloudflare spans, logs and edge rows are read with `analytics:read` and masked without `pii:read`; worker metrics and their monitors use `monitors` (26 §23).
- The Cloudflare API token is integration credentials (vault, write-only, never returned, never given to a model); `secrets:reveal` does not reveal it either. Destination keys are shown once on creation (Ops `rest`-only), like every key.

## 22. Configuration (registered in 01 §10.4)

| Var | Default | Meaning |
|---|---|---|
| `KET_CLOUDFLARE_API_URL` | `https://api.cloudflare.com/client/v4` | REST and GraphQL (`/graphql`) base URL of the Cloudflare API (tests point it at the fake) |
| `KET_CLOUDFLARE_API_TIMEOUT_MS` | 15000 | timeout of one Cloudflare API call (#579) |
| `KET_CLOUDFLARE_ITEMS_PER_MIN` | 200000 | items per minute a destination takes unless it sets its own (#580) |
| `KET_CLOUDFLARE_DEDUPE_S` | 900 | how long a stored request is remembered; 0 turns dedupe off (#580) |
| `KET_CLOUDFLARE_JOIN_WINDOW_S` | 120 | how far apart a Worker's spans and a request may be to join by ray id, 1–3600 (#583) |
| `KET_CLOUDFLARE_MAX_DESTINATIONS` | 50 | destinations per env (#580) |
| `KET_CLOUDFLARE_MAX_INSTALLS` | 10 | installs per org, enforced by `cloudflare.connect` (#579) |
| `KET_CLOUDFLARE_TOKEN_CHECK_TIMEOUT_MS` | 30000 | time limit of one whole token check; reads not reached are listed in `not_checked` (#579) |
| `KET_CLOUDFLARE_TOKEN_WARN_DAYS` | 7 | days before a token's expiry that its install shows `degraded` (#579) |
| `KET_CLOUDFLARE_API_MAX_PAGES` | 20 | pages (of 50) read of one Cloudflare list (#579) |
| `KET_CLOUDFLARE_MAX_ACCOUNTS` | 20 | accounts per install (#579) |
| `KET_CLOUDFLARE_MAX_SERVICES` | 200 | workers in one destination's `service_map` (#580) |
| `KET_CLOUDFLARE_FLUSH_S` | 60 | how often delivery counters are written to the app DB (#580) |
| `KET_CLOUDFLARE_SILENCE_AFTER_S` | 1800 | seconds without a delivery after which a destination is silent unless it sets its own; 0 = never (#581) |
| `KET_CLOUDFLARE_FIRST_DELIVERY_H` | 24 | hours after which a destination that never got data shows the checklist (#581) |
| `KET_CLOUDFLARE_MAX_WORKERS` | 200 | tracked workers per install (#585) |
| `KET_CLOUDFLARE_METRICS_CATCHUP_H` | 24 | hours of metrics read after a pause (#585) |
| `KET_CLOUDFLARE_RETIRED_KEEP_DAYS` | 30 | days before a retired worker or zone monitor is deleted (#585) |
| `KET_CLOUDFLARE_SCRIPTS_EVERY_S` | 900 | seconds between two reads of an account's worker list (#585) |
| `KET_CLOUDFLARE_MAX_TRAFFIC_ZONES` | 50 | zones with traffic metrics per install (#585) |
| `KET_CLOUDFLARE_CRASHES` | true | uncaught worker exceptions become crash occurrences (#587) |
| `KET_CLOUDFLARE_EXCEPTION_WAIT_S` | 60 | seconds an exception known only by its outcome waits for a path that has its message and stack (#587) |
| `KET_CLOUDFLARE_CRON_GRACE_S` | 600 | seconds a cron run may take to reach Ket before it counts as missed (#587) |
| `KET_CLOUDFLARE_USAGE_EVERY_S` | 3600 | seconds between two reads of an account's usage (#587) |
| `KET_CLOUDFLARE_RESTRICT_IPS` | false | bound keys work only from Cloudflare's published addresses (#587) |
| `KET_LOGPUSH_MAX_BODY_MB` | 100 | largest decompressed Logpush request body accepted (§10.3) |
| `KET_LOGPUSH_MAX_LINES` | 500000 | most lines of one Logpush request (#582) |
| `KET_LOGPUSH_TIMEOUT_S` | 120 | how long one Logpush request may take (#582) |
| `KET_LOGPUSH_EDGE_ROWS_PER_S` | 500 | edge rows without a kept trace stored per second and env (#582) |
| `KET_LOGPUSH_MAX_JOBS` | 50 | Logpush jobs per env (#582) |
| `KET_LOGPUSH_MAX_RATIO` | 200 | decompressed to compressed size above which a body over 8 MiB is refused (#582) |
| `KET_LOGPUSH_MAX_ANNOTATIONS` | 50 | annotations per chunk of 2,000 lines (#582) |
| `KET_LOGPUSH_UPLOAD_INTERVAL_S` | 30 | `max_upload_interval_seconds` of the jobs Ket creates or updates (#582) |

## 23. Limits (defaults; env or instance settings)

| Area | Limit |
|---|---|
| Installs | ≤ 10 `cloudflare` installs per org; ≤ 20 accounts per install |
| Destinations | ≤ 50 per env; one key each; per destination ≤ 200 000 items per minute (excess answered 429 with `Retry-After`) |
| OTLP requests | the #235 limits (10 MiB decompressed, 10 000 items); dedupe window 15 min (§5.3) |
| Logpush | ≤ 50 jobs per env; request body ≤ `KET_LOGPUSH_MAX_BODY_MB` decompressed; ≤ 500 000 lines per request; line ≤ 1 MiB (longer lines rejected and counted) |
| Edge rows | `edge_http_logs` cache hits sampled at the job's `sample_rate`; the per-env cap of 27 §23 (`all` mode ≤ 500 rows/s, then sampled) applies to Cloudflare rows too |
| Metrics | ≤ 200 tracked workers per install; ≤ 50 traffic zones; GraphQL streams ≥ 5 min; backfill ≤ the dataset's retention |
| API mode | ≤ 1 Cloudflare write in flight per install; every write audited |

## 24. Test plan (fakes and fixtures only)

- **Fake Cloudflare API.** `Ket.Test.FakeCloudflare` (Bandit) serves the REST paths of §3.4 and §3.6 and `POST /graphql` from fixtures in `server/test/fixtures/cloudflare/`, checks the bearer token and per-token permission sets (missing permission → Cloudflare's `10000`-style error envelope **[verify the error codes]**), returns paging and rate-limit errors, records every call, and can run the Logpush validation upload and a delivery loop against Ket's endpoint (the fake Logpush sender).
- **Fixtures.** OTLP/JSON trace and log requests built from the documented shapes (§3.1–§3.2: common, root and fetch span attributes, missing `service.name` on some spans, invocation logs), in both lowerCamelCase and proto field-name forms, gzip and plain; replaced by captured requests when the owner provides one. Logpush NDJSON fixtures per mapped dataset built from Cloudflare's field lists, gzipped, including the `{"content":"tests"}` upload, a 1 GB streamed body (generated in the test, not committed) and bad lines.
- **OTLP destination:** a bound key posts traces and logs; the wrong signal is 403; an unbound or revoked key 401; empty preflight sets `verified_at`; attribute mapping goldens (service name fallbacks, ray id copy by invocation id, outcome to status); dedupe of a resent request; per-destination 429; sampling keeps errors; the decoder accepts both JSON field-name forms and string or number integers and still rejects malformed ids.
- **Keys:** binding enforcement on every edge path (a Cloudflare key cannot send `/i` events, call `/api/v1` or open MCP), rotation with grace and the API-mode header update against the fake, revoke propagation.
- **Connect:** token check per permission set; API mode creates destinations, patches script settings without dropping existing destinations, adopts a same-name destination, shows the wrangler diff, and "Remove from Cloudflare" undoes everything; a fake deployment that drops the observability block marks the worker "Export removed by a deploy".
- **Logpush:** validation upload, ownership file handling, dataset path mismatch 404, every mapper golden (workers trace events into logs and exceptions, http requests into `edge_http_logs` with the error/blocks rule, firewall events, audit logs into annotations, generic datasets), PII and `ip_mode`, dedupe of a retried body, WAL shed answers 503 before reading, streaming keeps memory bounded on the 1 GB body; job create, update, adopt and delete against the fake.
- **Correlation:** `cf-ray` trusted only from Cloudflare ranges (forged from other peers ignored), colo parsing, the transform-rule start header; worker spans join a kept trace by trace id, then by ray id within the window; `ParentRayID` links a worker subrequest; `ket-edge-ray` link; a fixture with propagated `traceparent` makes the worker span the root's parent; the Edge section data for Cloudflare in `request_traces.get`; `edge_http_logs` new columns on ClickHouse and DuckDB with Doris goldens; DSR erasure of Cloudflare edge rows; ch-row-policy and analytics-dialect green.
- **Metrics:** GraphQL query builder output validated against a checked-in trimmed schema snapshot (`server/priv/cloudflare/graphql_schema.json`, dated); mapping goldens; late-minute replacement; monitor lifecycle (track, degraded by error ratio, retired); budget stretching; backfill into 1 h and 1 d rollups on ClickHouse and DuckDB with Doris goldens.
- **Other ideas:** the Tail Worker package unit-tested with Vitest on recorded `TraceItem` fixtures (no workerd needed) and its OTLP output decoded by Ket's decoder in an Elixir test; exceptions to crash occurrences with cross-path dedupe; deploy annotations and hooks; Workers Logs federation and backfill against the fake telemetry query API; cron missed-run detection; ray id search.
- **Scripts and Ops:** `utils.cloudflare` with capability refusals (`admin` not in `"all"`), hook families firing from their call sites, plan-types and hooks-dts green after the types land, the parity check covering every new Op.
- **Dashboard:** Vitest with the mocked API for the connect dialog (both modes), destination and Logpush pages and the Edge section; Playwright screenshot reviews light and dark at 1280 and 1024 with `break-ui` worst-case data (long worker names, 200 workers, failing jobs).

## 25. Risks

- **Beta at Cloudflare.** Workers tracing, OTLP destinations and zone Traces are beta; attribute names and the destination API may change. Mitigation: mapping by documented names with fallbacks (§4.3), fixtures per shape, the destinations API used only in API mode (copy-paste mode needs nothing but Ket's receiver), and #590 re-reads the docs before release.
- **Undocumented delivery.** Compression, batch size and retries of OTLP export are not documented. Mitigation: the receiver already takes gzip and plain JSON, request-level dedupe (§5.3), and 429/503 with `Retry-After` only under real overload.
- **Logpush loses data** a failing job did not deliver. Mitigation: Ket refuses only when the WAL sheds, health reads `last_error` every 5 minutes and alerts on silence (§9).
- **Settings overwritten by deploys.** A `wrangler deploy` can remove the observability settings API mode wrote. Mitigation: the wrangler diff to commit, re-checks after each deploy, and the "Export removed by a deploy" state.
- **Cost on the customer's Cloudflare bill.** Export and persisted logs count toward Cloudflare's Observability allowance (§3.5). Mitigation: `persist: false` offered by default in the snippet, sampling explained in the flow, no cost figures stated as fact.
- **Volume.** `http_requests` on a busy zone is large. Mitigation: filters and `field_names` on jobs Ket creates, the edge-only errors rule, sampling, per-binding limits.
- **Plan gates.** `workers_trace_events` and Tail Workers need Workers Paid; some zone datasets may need Enterprise **[verify]**. Mitigation: the token check and job creation report Cloudflare's refusal in plain words; OTLP export (if available on the plan) and metrics still work.

## 26. Docs (markdown, R-4)

- `docs/guides/integrations/cloudflare.md`: what Cloudflare can send to Ket and what it costs on Cloudflare's side, the connect flow in both modes, the wrangler snippet, destinations and keys, Logpush datasets and their mapping, correlation (ray ids, `traceparent`, the transform rule for request start), worker metrics, the Tail Worker template, limits, and what is beta at Cloudflare.
- `docs/guides/requests.md` (13) gains Cloudflare in the Edge section; `docs/guides/krm/` gains "Platform monitors (Cloudflare Workers)"; `docs/guides/alerts.md` gains the Cloudflare metrics; `docs/guides/self-hosting/behind-a-proxy.md` (12 §3.6) gains `cf-ray`; script reference pages for `utils.cloudflare` and the hook families (generated with #121).

## 27. Open defaults

The owner should confirm these defaults (this plan implements them until told otherwise):

1. Ket's OTLP endpoints for Cloudflare are the existing `/otlp/v1/traces` and `/otlp/v1/logs`; no Cloudflare-specific path, and no new encoding (the #235 JSON decoder is only made lenient where Cloudflare's fixtures need it).
2. Each destination and Logpush job gets its own `ket_sk_` key bound to it (edge surface only, usable only on its own path); no new key kind.
3. Copy-paste mode works without a Cloudflare token; API mode needs a scoped Cloudflare API token in the vault (the global API key is refused).
4. The wrangler snippet sets `persist = false` (data kept in Ket only) and `head_sampling_rate = 1`; the admin can switch both in the flow.
5. Ket samples Cloudflare data again only when asked (`sample_ratio` 1.0); errors are always kept.
6. Request-level dedupe for 15 minutes; per-destination limit 200 000 items per minute.
7. API mode writes only what the admin picked, names everything `ket-…`, keeps the workers' other destinations, shows the wrangler diff, and can remove everything it created.
8. Logpush jobs Ket creates use NDJSON, `max_upload_interval_seconds` 30, `max_upload_bytes` 100 MB, and for `http_requests` drop successful cache hits and store edge-only rows only for errors and blocks.
9. Logpush datasets mapped in v1: Workers Trace Events, HTTP requests, firewall events, audit logs (as annotations), NEL reports and the generic set of §11.1; AI Gateway events as logs; Zaraz events off by default.
10. The `cloudflare` proxy preset also reads `cf-ray` and `cf-worker` from Cloudflare peers and fills the 27 §9.2 `edge_*` columns; no new request-trace columns.
11. Worker metrics: one platform monitor per tracked worker, polled every 5 minutes with a 10-minute overlap, ≤ 30 % of the GraphQL budget, 7 days of backfill on track.
12. Ket does not export to Cloudflare: Cloudflare has no inbound OTLP; re-checked before release.
13. Added beyond the ruling (features default yes): the Tail Worker template, worker exceptions as crashes, deploy annotations, AI Gateway events, Zaraz events (off), Workers Logs federation and backfill, zone trace context setup, usage and cost, cron and queue health, ray id lookup, key restriction to Cloudflare ranges (off until confirmed), Cloudflare Ops for the agent. Not included: other CDNs' log pushes.
14. All rows #579–#590 are v1 rows of Milestone H and join the release gate (#128 depends on them).
