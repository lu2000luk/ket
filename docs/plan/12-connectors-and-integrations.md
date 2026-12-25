# 12 — Connectors, integrations and running behind a proxy

Status: v1 plan · 2026-11-30. Owner ruling R-30 (10-decisions Part 2). Roadmap track **H** (09, #230–#248). This file is binding for integrations with other open-source tools (notification channels, external script sources, OpenTelemetry in and out, Grafana, analytics imports, Cap, ops tools, Sentry/GlitchTip pulls), the ops alert rules and the reverse-proxy/CDN configuration. Where it disagrees with 01 §10.4, 02 §3.4 / §6.5, 03 §6, 06 §2.10 or 08 §8, this file wins. Forges, form platforms and the data request form (R-32) are in 14, built on §2.

Every API fact below was checked against the vendor's docs or source on 2026-11-30; the sources are linked inline. Where a tool's API cannot do what the owner asked, the section says so.

## 1. Goals and non-goals

Goals

- **G1 One integrations concept.** An integration is a configured binding to another tool, installed at org, project or environment level, with credentials in the vault, a health check, Ops for everything (dashboard, REST, MCP and scripts through the one Op registry, R-3) and one settings page.
- **G2 Ket keeps working when it is not the collector.** A customer that already runs Plausible, Umami, Matomo, PostHog, Cap or Sentry/GlitchTip on its clients can point Ket at those tools: Ket receives their data continuously and uses it like its own wherever the source has enough detail (users, cohorts, `ctx.user` in scripts and in the AI router hooks, flag targeting, insights, crash views).
- **G3 External script sources.** A hook that does not change data may be handled by an n8n, Node-RED, Activepieces or Windmill workflow instead of JS/Elixir code, with the same deploy, versioning, logs and traces.
- **G4 Service notifications.** Threshold alert rules over Ket's own health (script runtime p95, AI error rate, ingest lag, queue backlog, disk, backend errors …) routed to Discord, Slack, Teams, PagerDuty, email, webhooks, ntfy, Gotify, Matrix, Mattermost, Telegram, Grafana IRM and Alertmanager, on the channel registry the crash alerts already use.
- **G5 OpenTelemetry both ways.** An OTLP receiver for customer traces, logs and metrics, stored on all three analytics backends; and OTLP export of script invocations, AI proxy spans and Ket's own telemetry.
- **G6 Grafana both ways.** Ket as a Grafana data source, Prometheus/Loki/Tempo as Ket data sources, alerts in and out, annotations out.
- **G7 Behind a proxy.** Trusted proxies with CDN presets, a correct client-IP algorithm for every header in use, geolocation from CDN headers before the GeoIP database, on every listener that needs a client IP, configured by env var at boot and by an admin Op with hot reload.

Non-goals

- No hosted connector marketplace and no third-party integration code loaded at runtime: kinds are compiled into Ket (trusted admins write scripts or Elixir hook modules for anything else, 03 §13).
- No new transform path for external workflows: n8n and the others never run inside a sync, data-changing hook (§5.2).
- No pretending: when a source exposes only aggregates (Plausible, Cap), Ket imports aggregates and the features that need raw events say "not available for this source" (§9.7).
- No Ket-side Grafana alert rules engine and no PromQL server: Ket's alert rules are its own (§4), Grafana reads Ket through its data source (§7.1). **Superseded in part by R-40 (21 §5.3):** Ket serves PromQL, TraceQL, LogQL and Elasticsearch `_search` subsets as query APIs; the alert rules engine stays Ket's own.
- No benchmarks run by agents (owner rule); budgets here are design targets.

## 2. The integrations framework (`Ket.Integrations`)

### 2.1 Decision: a new context next to `Ket.Connectors`, reusing its parts

Today `Ket.Connectors` (03 §12) is a request/response handle that scripts and `connectors.query` use to read a customer database or HTTP API: no schedule, no inbound traffic, no direction. The tools in this plan need more: inbound endpoints (Grafana alerts, Alertmanager, Uptime Kuma, PostHog destinations, Sentry webhooks), sync cursors and schedules (imports), notification delivery with resolve semantics, and health. Folding that into the connector model would turn every connector into a job runner.

So `Ket.Integrations` is a new Boundary context. It reuses, without copying:

| Need | Reused from |
|---|---|
| credentials (envelope, secret refs `https://ket-secret.invalid/<name>`, rotation retires clients, plaintext scrubbing) | `Ket.Vault` + the connector credential helpers (03 §12.4) |
| egress guard and pinned addresses | `Ket.Egress` (loopback, link-local and metadata refused; private ranges allowed, R-1 trusted admins) |
| circuit breaker, `failing` / `recovered` webhook events | the connector breaker (5 failures → open 30 s), events `integration.failing`, `integration.recovered` |
| inbound endpoints and signature checks | incoming webhooks (`Ket.Webhooks.Incoming`, `Ket.Webhooks.Verify`, `/i/v1/hooks/<whk_id>`, 03 §6.2) |
| outbound signed delivery and retries | `Ket.Webhooks.Deliver` (Standard Webhooks headers, 08 §3.3 schedule) and `Ket.Alerts.Channels` |
| data-source queries from scripts and insights | `Ket.Connectors`: an integration that provides `data_source` owns a connector (new driver kinds, §7.2) |

An integration that only reads a customer database is still a connector; the dashboard lists connectors under the same Integrations page (one place to look), but the two tables stay separate.

### 2.2 Model

```sql
CREATE TABLE integrations (
  id            uuid PRIMARY KEY,            -- int_
  org_id        uuid NOT NULL,
  project_id    uuid,                        -- NULL = org-level (usable by every project of the org, R-8 pattern)
  env_id        uuid,                        -- set only for env-only installs
  kind          text NOT NULL,               -- catalog key (§2.3), e.g. 'discord', 'posthog_import', 'grafana'
  name          text NOT NULL,               -- unique per scope; scripts and rules refer to it by name
  provides      jsonb NOT NULL,              -- subset of the kind's capabilities that this install turns on
  config        jsonb NOT NULL DEFAULT '{}', -- non-secret settings (URLs, ids, schedules, mapping)
  credentials_enc bytea,                     -- Ket.Vault envelope; write-only (never returned)
  whk_id        uuid,                        -- inbound endpoint, when the kind receives
  cnn_id        uuid,                        -- owned connector, when the kind provides data_source
  status        text NOT NULL DEFAULT 'unknown', -- unknown | ok | degraded | failing | disabled
  last_check_at timestamp(6), last_error text, -- short, secrets masked
  cursor        jsonb NOT NULL DEFAULT '{}', -- import/sync watermarks per stream (§9.4)
  enabled       boolean NOT NULL DEFAULT true,
  created_by    text NOT NULL, inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (org_id, project_id, env_id, name)
);
CREATE TABLE integration_env_overrides (    -- a project integration may differ per env (staging Grafana, prod Grafana)
  integration_id uuid NOT NULL, env_id uuid NOT NULL,
  config jsonb NOT NULL DEFAULT '{}', credentials_enc bytea, disabled boolean NOT NULL DEFAULT false,
  PRIMARY KEY (integration_id, env_id)
);
CREATE TABLE integration_runs (             -- one row per sync/import/health run
  id uuid PRIMARY KEY,                       -- isr_
  integration_id uuid NOT NULL, env_id uuid, kind text NOT NULL, -- 'health' | 'sync' | 'backfill' | 'test'
  status text NOT NULL,                      -- running | ok | partial | error | cancelled
  started_at timestamp(6) NOT NULL, finished_at timestamp(6),
  stats jsonb NOT NULL DEFAULT '{}',         -- rows read/written/deduped/skipped, pages, rate-limit waits
  error text
);
```

Resolution in an env: env-only install ?? project install (with its env override) ?? org install, matched by name; a project may disable an org integration for itself (same rule as AI providers, R-8). Adapter-neutral per 01 §5.3 (SQLite: `jsonb` → `text`, `bytea` → `blob`).

As built (#230): partial unique indexes replace `UNIQUE (org_id, project_id, env_id, name)` (one per level, live rows only, named by their columns so libSQL reports them), `integrations` gains `kid` (keyring id of `credentials_enc`) and `failures` (consecutive failed checks), `integration_env_overrides` gains `kid` and timestamps, `integration_runs` gains `params`, `job_id` and `created_by`. A project disabling an org install stores one `disabled` override row per environment of the project. Inbound endpoints are ordinary `webhook_incoming` rows named after the `int_` id; both incoming tables were rebuilt so `env_id` may be NULL (org and project installs) and endpoints gained `timestamp_header` (§2.4).

### 2.3 Kinds, directions and capabilities

Each kind is a module implementing `Ket.Integrations.Kind` (`config_schema/0`, `capabilities/0`, `test/2`, `health/2`, optional `deliver/3`, `receive/3`, `sync/3`, `query/3`). `provides` is a subset of:

| Capability | Direction | Meaning |
|---|---|---|
| `notification_channel` | out | target of alert rules, crash alerts, reports and `utils.notify` (§4) |
| `alert_sink` | out | receives firing **and resolved** alerts with a stable dedup key (PagerDuty, Alertmanager, Grafana IRM, webhook) |
| `alert_source` | in | its alerts become Ket incidents and can trigger scripts/journeys/workflows (§4.7) |
| `script_source` | out (+ reply) | handler of eligible hooks (§5) |
| `data_source` | in (query) | queried live from insights, dashboards and scripts through its connector (§7.2) |
| `event_source` | in | continuously imported events, persons or crashes (§8–§10) |
| `annotation_sink` | out | receives deploys, flag changes, releases as annotations (§7.4) |
| `telemetry_sink` | out | OTLP export target (§6.3) |
| `status_target` | out | receives Ket's health as a push heartbeat (§10.1) |
| `backup_target` | out | destination of Ket backups (13 §6, R-31) |
| `benchmark_source` | in | model and provider benchmark data synced on a schedule (interval, cron or manual) into persisted snapshots: kinds `artificial_analysis`, `openrouter_stats` (16 §13, R-35) |
| `release_source`, `artifact_source`, `git_source` | in (git: in + out) | forge releases, debug artifacts and the primary git repository (14 Part A, R-32) |
| `survey_source` | in | form platform definitions and responses as Ket surveys (14 Part B, R-32) |
| `ket_peer` | in | another Ket instance: its shared data and Ops (kind `ket`, 21 Part B, #411) |

Catalog (v1):

| Kind | Provides | Section |
|---|---|---|
| `discord`, `slack`, `msteams`, `email`, `ntfy`, `gotify`, `matrix`, `mattermost`, `telegram` | `notification_channel` | §4.3 |
| `webhook` (Standard Webhooks signed), `pagerduty`, `grafana_irm`, `alertmanager` | `notification_channel`, `alert_sink` | §4.3 |
| `n8n`, `node_red`, `activepieces`, `windmill`, `workflow` (any HTTPS URL) | `script_source`, `notification_channel` | §5 |
| `otlp` | `telemetry_sink` | §6.3 |
| `grafana` | `annotation_sink`, `annotation_source` (22 §21), `alert_source`, `notification_channel` (via its IRM URL) | §7 |
| `prometheus`, `loki`, `tempo` | `data_source` (+ `alert_source` for Prometheus via Alertmanager) | §7.2 |
| `alertmanager_receiver` | `alert_source` | §10.3 |
| `cap` | `event_source` (aggregates), `token_verification`, `alert_source` | §8 |
| `plausible`, `umami`, `matomo`, `posthog` | `event_source` | §9 |
| `uptime_kuma` | `alert_source`, `event_source` (heartbeats), `status_target` | §10.1 |
| `sentry`, `glitchtip` | `event_source` (crashes), issue-state write-back, `notification_channel` (forward) | §10.2 |

R-40 (21 §3) adds the capabilities `otel_pull`, `otel_backfill`, `otel_federated` and `ket_peer`, widens `telemetry_sink` (vendor encoders, forward rules, product metrics), extends `prometheus`, `loki` and `tempo` with pull, backfill and export, and adds the kinds `jaeger`, `zipkin`, `openobserve`, `signoz`, `uptrace`, `hyperdx`, `otel_clickhouse`, `elastic_apm`, `datadog`, `honeycomb`, `newrelic`, `axiom`, `grafana_cloud`, `dynatrace`, `betterstack` and `ket` (another Ket instance, 21 Part B), each with a capability matrix.
| `s3`, `r2`, `hf_bucket` | `backup_target` | 13 §6 |
| `imap`, `postmark_inbound`, `ses_inbound`, `mailgun_inbound`, `sendgrid_inbound`, `raw_mime` | `email_inbound` (R-44) | 25 §12.2 |
| `slack_app`, `msteams_bot`, `discord_bot`, `telegram_bot`, `whatsapp_cloud` | `support_channel` (R-44, two-way; the notification kinds above are unchanged) | 25 §12.3 |
| `mcp_proxy` | `mcp_source` (R-44) | 25 §18.2 |
| `github`, `gitlab`, `bitbucket`, `bitbucket_dc`, `gitea`, `forgejo` | `release_source`, `artifact_source`, `git_source` | 14 §4 |
| `google_forms`, `typeform`, `tally`, `jotform`, `surveymonkey`, `formbricks`, `limesurvey`, `fillout`, `form_webhook` | `survey_source` | 14 §10–§11 |

R-41 (22 §9.2, §15, §21) adds the capabilities `ad_spend` (kinds `google_ads`, `meta_ads`, `linkedin_ads`), `esign` (kinds `docusign`, `dropbox_sign`, `documenso`, `opensign`) and `annotation_source` (the `grafana` kind, two-way annotations), and static `vendor` metadata on every kind for the generated sub-processor list (22 §13.1).
R-42 (23 §9.1) adds the capabilities `event_destination` (real-time event destination templates, 23 §5.4) and `warehouse_source` (ELT sources as synced tables, 23 §6), the destination and source kinds listed there, and these capabilities on existing kinds (`webhook`, `slack`, `discord`, `msteams`, `posthog`, the forge kinds and the G CRM kinds). The pipelines catalog (23 §6.9) lists every install with its health.
R-46 (27 §5.1) adds the capabilities `platform_metrics`, `platform_edge`, `platform_scale` and `platform_events` (named for any hosting platform) and the kind `railway` (a Railway API token; as built in #563).

As built (#230): the six channels of `Ket.Alerts.Channels` are the first kinds (`discord`, `slack`, `msteams`, `email`, `webhook`, `pagerduty`; `webhook` and `pagerduty` also `alert_sink`), delivering through the existing channel code; the other catalog rows arrive with their roadmap rows. Kinds are compiled in (`Ket.Integrations.Kinds`), extendable through `config :ket, Ket.Integrations, kinds: %{...}` (how tests add a fake kind with every capability). Each kind's `meta/0` adds `category` (the dashboard grouping) and an optional `inbound` scheme. `Ket.Integrations.Schema` validates the JSON Schema subset (string/number/integer/boolean/array/object, enum, lengths, pattern, `uri`/`email`, `writeOnly` = credential); a credential sent in `config` is refused.

### 2.4 Ops, permissions and health

New permission resource `integrations` (`read`, `write`, `delete`, `admin`; registered in 01 §4.5). Org-level installs need `integrations:admin` at org scope; project/env installs `integrations:write` there.

| Op | Effect |
|---|---|
| `integrations.kinds` | the catalog with each kind's config JSON Schema and capabilities (drives the dashboard forms and the MCP tool schema) |
| `integrations.list`, `integrations.get` | installs visible from a scope, with status, last check, last run; credentials never returned |
| `integrations.create`, `integrations.update`, `integrations.delete` | CRUD; `credentials` write-only; `update` with `credentials: null` keeps them |
| `integrations.test` | runs the kind's `test/2` with unsaved or saved config (send a test notification, query `up`, list one page, verify a webhook round-trip); returns a structured result, writes an `isr_` row of kind `test` |
| `integrations.health` | last health per install; `integrations.check_now` runs it |
| `integrations.sync_now`, `integrations.backfill`, `integrations.cancel_run`, `integration_runs.list` | imports (§8–§10) |
| `integrations.query` | `data_source` query passthrough with limits (§7.2) |
| `integrations.rotate_inbound_secret` | new signing secret for the inbound endpoint, previous accepted for 24 h |

Health: `Ket.Integrations.Jobs.Health` (jobs role) checks every enabled install every 5 min (kinds declare a cheaper or no check; a notification channel is checked by a dry request where the API has one, e.g. Telegram `getMe`, Gotify `GET /health`, else by its last delivery result). Three consecutive failures → `failing` (webhook event `integration.failing`, and the alert metric `integration.failing`, §4.2); the next success → `ok` (`integration.recovered`). Imports that fall behind their freshness target are `degraded`.

As built (#230): all 15 Ops are org-scoped paths (`/api/v1/orgs/:org_id/integrations…`) that take `project_id`/`env_id` to target a project or env; writes to org installs check `integrations:admin` at org scope, and writing a secret ref needs `secrets:reveal` (models never pass one). `update` merges `credentials` (a key set to null removes it); under an env target a project install's `config`/`credentials`/`disabled` go to that env's override (`reset_override` drops it), under a project/env target an org install takes only `disabled`. A kind whose `health/2` returns `:skip` (notification channels: a check would post a message) keeps its status, only `last_check_at` moves. `integration.failing` / `integration.recovered` are org webhook events (object carries `project_id`/`env_id`). Inbound requests are verified by `Ket.Webhooks.Verify` with new schemes `bearer`, `grafana` (body HMAC, or `<ts>:<body>` with `timestamp_header`, ±5 min) and `cap` (`Cap-Signature: t=…,v1=…`, Stripe-style), then queued on the `integrations` Oban queue for the kind's `receive/3`. The health cron also prunes runs (health after 2 days, others after 30). Not built in #230: the connector-style circuit breaker and the `integration.failing` alert metric (§4.2 rows), and the `query` console (no `data_source` kind yet).

### 2.5 Scripts

- `data_source` integrations are connectors: `utils.app.db("<name>")` and the `connectors` capability, unchanged (new driver kinds in §7.2).
- Notification channels: `utils.notify("<integration name>", { title, text, severity?, url?, dedupKey? })` sends through any `notification_channel` install visible in the env. Capability `notify: ["<name>" | "*"]` (R-26 `capabilities("all")` includes it). Allowed in `.background` and durable hooks only (an outbound call does not belong on a request path); a sync request-path hook gets `forbidden_capability:notify`.
- Imported data needs no new API: it lands in Ket's own stores (§9.5) and reaches `ctx.user`, cohorts and flags like SDK data.
- Cap token checks: `utils.cap.verify("<integration name>", token)` (§8.3), allowed in every hook class (it is a short call to the customer's own Cap server, bounded by the hook deadline).

Types (in `packages/script-types/index.d.ts` and the 03 §7 block since #232 and #242; `verify` resolves to `CapResult`, §8):

```ts nocheck excerpt, the full types are in 03 §7
interface NotifyMessage { title: string; text: string; severity?: "critical" | "error" | "warning" | "info"; url?: string; dedupKey?: string }
interface Utils {
  notify(integration: string, msg: NotifyMessage): Promise<{ ok: true } | { ok: false; error: string }>;
  cap: { verify(integration: string, token: string): Promise<{ success: boolean }> };
}
interface Capabilities { notify?: ReadonlyArray<string> }
```

### 2.6 Dashboard

- `/:org/settings/integrations` (org installs) and `/settings/integrations` (project, env overrides as a per-env column) list installs by capability group (Notifications, Automation, Observability, Analytics sources, Crash sources, Status), each with a status dot, last check and last run. "Add integration" opens a catalog grid (search, capability filter); each kind's form is rendered from its JSON Schema with secret fields write-only and a "Send test" / "Test connection" button (`integrations.test`). The detail page has Config, Runs (`integration_runs.list`, live while running), Inbound (URL, signing secret rotate, last deliveries) and, for data sources, a query console.
- Connectors stay at `/connectors` and also appear in the Integrations list under "Databases" (link through).
- Built to `apps/web/DESIGN.md` with Playwright screenshot reviews (R-24); no page description copy.

As built (#230): the list groups installs by the kind's `category`; the project page shows org, project and current-env installs with a "Replaced" mark on shadowed names, and lists the project's connectors under "Databases" linking to `/connectors`. Env overrides are edited on the detail page opened from an environment ("Override in <env>", other envs' overrides listed below it) instead of a per-env column; an org install seen from a project shows only "Off in this project". Runs refresh after an action instead of streaming. Guide: `docs/guides/integrations/README.md`.

## 3. Reverse proxy and CDN configuration

### 3.1 What exists

`Ket.Ingest.client_ip/2` already takes the rightmost `X-Forwarded-For` hop that is not in `KET_INGEST_TRUSTED_PROXIES`, and only when the socket peer itself is trusted; `Ket.Ingest.Region` reads one configured country header (`KET_INGEST_REGION_HEADER`, e.g. `cf-ipcountry`) and an optional subdivision header from a trusted peer; `Ket.Ingest.Enrich` lets a header country win over the GeoIP country. Gaps: it covers the edge paths only (`/i`, `/c`, `/f`, crashes, feedback), not the dashboard, `/api/v1`, MCP, git or the AI proxy (API-key IP allowlists, R-19, and audit entries see the proxy address); no presets; no `CF-Connecting-IP`, `True-Client-IP`, `Fastly-Client-IP`, `CloudFront-Viewer-Address` or RFC 7239 `Forwarded`; city/region still come from the GeoIP file even when the CDN sends them.

### 3.2 One plug on the public listener

`KetWeb.Plugs.ClientIP` runs in `KetWeb.PathDispatch` before routing, so every path on the public listener gets the same answer. It sets `conn.remote_ip` to the client address (the original peer kept in `conn.private[:ket_peer_ip]`), `conn.scheme` from a trusted `X-Forwarded-Proto`, and `conn.assigns[:edge_geo]` (§3.4). `Ket.Ingest.client_ip/2` and `Ket.Ingest.Region` read these instead of parsing headers again. The admin listener (`KET_ADMIN_PORT`) never honours forwarding headers: its loopback checks use the socket peer.

Trust (`Ket.Proxy`): the peer is trusted when it is in the effective list = `KET_TRUSTED_PROXIES` CIDRs ∪ preset ranges ∪ the admin setting. When the peer is not trusted, every forwarding header is ignored and the peer is the client; nothing a client sends can change the answer.

Presets (`KET_TRUSTED_PROXIES` accepts names next to CIDRs):

| Preset | Ranges source (refreshed daily by `Ket.Proxy.Jobs.RefreshRanges`, last good list kept, bundled snapshot for air-gapped installs) | Client IP header | Geo headers |
|---|---|---|---|
| `cloudflare` | `GET https://api.cloudflare.com/client/v4/ips` → `result.ipv4_cidrs`, `ipv6_cidrs`, `etag` ([ref](https://developers.cloudflare.com/api/resources/ips/methods/list/)) | `CF-Connecting-IPv6` when present (Pseudo IPv4 "overwrite" mode), else `CF-Connecting-IP` | `cloudflare` |
| `fastly` | `GET https://api.fastly.com/public-ip-list` → `addresses`, `ipv6_addresses` ([ref](https://www.fastly.com/documentation/reference/api/utils/public-ip-list/)) | `Fastly-Client-IP` (the docs warn a client-sent value passes through unless VCL resets it; the guide ships that VCL line) | `fastly` (headers the customer's VCL sets, §3.4) |
| `cloudfront` | `https://ip-ranges.amazonaws.com/ip-ranges.json`, prefixes with `service == "CLOUDFRONT_ORIGIN_FACING"` ([ref](https://docs.aws.amazon.com/vpc/latest/userguide/aws-ip-syntax.html)) | `CloudFront-Viewer-Address` (`ip:port`, split on the last colon for IPv6) | `cloudfront` |
| `vercel` | none published: CIDRs must be listed (Vercel overwrites `X-Forwarded-For` and sets `x-real-ip`) | `x-vercel-forwarded-for`, else `x-real-ip` | `vercel` |
| `akamai` | none fetched: CIDRs must be listed | `True-Client-IP` (Akamai "Send True Client IP Header"; "Allow Clients To Set" must stay off) | — |
| `private` | RFC 1918, CGNAT `100.64.0.0/10`, ULA `fc00::/7`, loopback (a local nginx/Caddy/Traefik/ingress) | `X-Forwarded-For` | — |

### 3.3 Client IP algorithm

`KET_CLIENT_IP_HEADERS` (default `auto`: the dedicated headers of the active presets, then `forwarded`, then `x-forwarded-for`) is an ordered list; the first header that yields an address wins:

1. Dedicated single-value headers (`cf-connecting-ipv6`, `cf-connecting-ip`, `true-client-ip`, `fastly-client-ip`, `cloudfront-viewer-address`, `x-vercel-forwarded-for`, `x-real-ip`): used only when the peer is trusted **and** the peer is in the range set of the preset that owns the header (a request from a Fastly address cannot set `CF-Connecting-IP`). `True-Client-IP` from Cloudflare is the Enterprise managed transform; it is accepted under `cloudflare` too.
2. `forwarded` (RFC 7239, [spec](https://www.rfc-editor.org/rfc/rfc7239.html)): all header lines joined, elements split on `,`, pairs on `;`, names case-insensitive; `for=` values unquoted, `"[v6]:port"` and `v4:port` stripped to the address; `unknown` and obfuscated `_name` nodes end the walk (client unknown → the last trusted hop is used and a counter `ket_proxy_unknown_client_total` increments). `proto=` feeds the scheme.
3. `x-forwarded-for`: all header lines merged in order, walked **right to left**, skipping hops in the trusted set; the first untrusted hop is the client ([adam-p](https://adam-p.ca/blog/2022/03/x-forwarded-for/)). Entries left of it are client-supplied and never used. All trusted → the leftmost.

Every parsed address is validated with `:inet.parse_strict_address/1`; garbage is skipped like an untrusted hop. Implemented in Ket (the existing `in_cidr?` plus a parser, ~200 lines with property tests) rather than the `remote_ip` package: we need per-preset header ownership and the admin hot reload, and `remote_ip` reads its proxy list from options or an MFA and skips private ranges by default, which is wrong for a `private` preset install.

Scheme and host: `X-Forwarded-Proto` (or `Forwarded proto=`, or `CloudFront-Forwarded-Proto`) from a trusted peer sets `conn.scheme`, which decides `Secure` cookies and HSTS. Generated URLs (links, OAuth redirects, SDK snippets, email links, git clone URLs) always come from `KET_PUBLIC_URL`, never from `Host` or `X-Forwarded-Host`, so a forged host can never poison a link.

### 3.4 Geolocation from CDN headers

`KET_GEO_HEADERS` (default `auto` = the active preset's mapping; `off`; or one of `cloudflare`, `vercel`, `cloudfront`, `fastly`, `custom`). Read only from a trusted peer in that preset's ranges.

| Field (events columns + consent region) | `cloudflare` ([visitor location headers](https://developers.cloudflare.com/rules/transform/managed-transforms/reference/)) | `vercel` ([ref](https://vercel.com/docs/headers/request-headers)) | `cloudfront` ([ref](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/adding-cloudfront-headers.html)) | `fastly` (customer VCL, documented snippet) |
|---|---|---|---|---|
| `country_code` | `cf-ipcountry` (`XX` unknown, `T1` Tor → unknown) | `x-vercel-ip-country` | `cloudfront-viewer-country` | `fastly-geo-country` ← `client.geo.country_code` |
| region code (consent subdivision) | `cf-region-code` | `x-vercel-ip-country-region` | `cloudfront-viewer-country-region` | `fastly-geo-region` ← `client.geo.region` |
| `region` (name) | `cf-region` | — (GeoIP fills it when the country matches) | `cloudfront-viewer-country-region-name` | — |
| `city` | `cf-ipcity` | `x-vercel-ip-city` (percent-decoded) | `cloudfront-viewer-city` (percent-decoded) | `fastly-geo-city` ← `client.geo.city` |
| continent, lat/long, postal, timezone, metro | `cf-ipcontinent`, `cf-iplatitude`, `cf-iplongitude`, `cf-postal-code`, `cf-timezone`, `cf-metro-code` | `x-vercel-ip-continent`, `-latitude`, `-longitude`, `-postal-code`, `-timezone` | `-latitude`, `-longitude`, `-postal-code`, `-time-zone`, `-metro-code` | `client.geo.*` as the customer chooses |

Cloudflare: `cf-ipcountry` is on by default; the other nine need the "Add visitor location headers" managed transform. CloudFront: every header needs an origin request policy (the guide lists them). Vercel: only when requests reach Ket through Vercel (external rewrites); whether Vercel forwards `x-vercel-ip-*` to an external origin is undocumented, so the guide says to verify with `GET /_ket/whoami` (below). Fastly sends no geo headers by default; the guide's VCL sets the `fastly-geo-*` names above. `custom` maps each field to a header name in the admin setting (`KET_INGEST_REGION_HEADER` / `KET_INGEST_REGION_SUBDIVISION_HEADER` keep working as the `custom` country and subdivision mapping).

Precedence (`KET_GEO_SOURCE`, default `headers_then_geoip`; `geoip`; `headers`): per field, a header value wins; missing fields come from the GeoIP database **only if** the GeoIP country equals the header country (a VPN exit and a CDN country must not mix into a wrong city); `$geoip_disable` and the env's privacy `geo_precision` (06 §5.4.1) apply after, unchanged. Latitude, longitude, postal code, timezone and continent are dropped after enrichment: `events` keeps only `country_code`, `region` and `city` (privacy, 06 §5.4), so nothing new is stored.

Per listener and path: the plug is the same everywhere; what each path does with it differs. Edge ingest, crash, feedback, computed and the AI proxy use the client IP for rate limits and the geo for enrichment and consent region; the dashboard, `/api/v1`, MCP and git use the client IP for API-key IP allowlists (R-19), member session records, login throttling and audit entries, and ignore geo.

Debug: `GET /_ket/whoami` (public listener, any member session or API key) returns the peer, whether it was trusted and by which preset, the header used, the resolved client IP, scheme and the geo fields, so an operator can check a CDN setup without reading logs.

### 3.5 Configuration and hot reload

Env vars (01 §10.4) are read at boot; instance setting `proxy` (08 §5.3, precedence env > setting > default, env-locked fields shown read-only) holds the same fields. Op `proxy_settings.get` / `proxy_settings.update` (`instance:admin`), `proxy_settings.refresh_ranges`. A change is validated (CIDRs parse, presets known, header names lowercase), written, and broadcast over PubSub; every node swaps one `:persistent_term` snapshot (`Ket.Proxy.snapshot/0`, a CIDR trie per preset), so the per-request cost is a term read plus at most a few trie lookups (target ≤ 2 µs). `KET_INGEST_TRUSTED_PROXIES` stays accepted as an alias of `KET_TRUSTED_PROXIES` with a boot deprecation warning. Admin page `/admin/network` shows the effective list, range refresh status and the `whoami` result for the admin's own request.

As built (#231): `Ket.Proxy` (its own Boundary context) holds the parsers (`Ket.Proxy.Parse`), the CIDR sets (`Ket.Proxy.CIDR`: per address family a `MapSet` of prefixes per prefix length instead of a trie, one probe per distinct length), the presets (`Ket.Proxy.Presets`) and the ranges (`Ket.Proxy.Ranges`: bundled `priv/proxy/ranges.json`, refreshed lists stored in the `instance_settings` row `proxy_ranges` and put on every node). The snapshot is rebuilt lazily when the effective settings or the ranges version change, so `Ket.Config.Instance.update/1`'s existing multicast is the hot-reload path (no extra PubSub topic). Decisions the plan left open: (1) a dedicated header or a named geo mapping is honoured only from the ranges of an *active* preset that owns it; one that no active preset owns (an operator listing `cf-connecting-ip` for a Cloudflare Tunnel behind `127.0.0.1`) is honoured from any trusted peer; (2) `vercel` and `akamai` use the CIDRs listed next to them as their ranges; (3) a garbage `Forwarded`/`X-Forwarded-For` entry where the walk needs an address makes that header yield nothing (the next header, finally the peer, wins); `unknown` in `X-Forwarded-For` counts like an RFC 7239 unknown node; (4) `X-Forwarded-Proto` takes its first (client-facing) entry; (5) `/_ket/whoami` is also embedded as `request` in `proxy_settings.get` (OpsRouter hands the resolution to Ops), so the admin page needs no extra route; (6) `proxy_settings.update` stores the same keys as `instance_settings.update` (`trusted_proxies`, `client_ip_headers`, `geo_headers`, `geo_source`, `geo_custom_headers`, `proxy_ranges_auto_update` and the deprecated `ingest_*` forms) and `proxy_settings.refresh_ranges` is refused with `KET_PROXY_RANGES_AUTO_UPDATE=false`. Added: `KET_GEO_CUSTOM_HEADERS` (`field=header` pairs) for the `custom` mapping. `Ket.Ingest.client_ip/2` stays as the XFF-only form over `Ket.Proxy`.

### 3.6 Docs

`docs/guides/reverse-proxy.md` (exists in 08 §4.2) grows into "Running behind Cloudflare, nginx, Caddy, Traefik, CloudFront, Fastly and Vercel": per proxy the trusted-proxy setting, the headers it sends, the Cloudflare managed transforms to enable, the CloudFront origin request policy headers, the Fastly VCL (reset `Fastly-Client-IP`, set `fastly-geo-*`), nginx `real_ip` vs letting Ket do it, Caddy `trusted_proxies`, Traefik `forwardedHeaders.trustedIPs`, WebSocket and SSE buffering settings, and the `whoami` check.

## 4. Service notifications and alert rules (`Ket.Alerts`)

### 4.1 One system

`Ket.Alerts` already owns the channel senders (`Ket.Alerts.Channels`: Discord, Slack, email, Standard-Webhooks webhook, PagerDuty, Teams), used by crash alerts (06 §2.10), scheduled reports and scripts. 06 §2.10 notes that crash rule actions are inline because "no shared channel registry exists yet". This plan adds that registry and the second rule kind on top of the same senders; it does not build a second notification system:

- **Channel registry = integrations** with `notification_channel` (§2.3). A crash rule action, an insight alert, a report delivery and an ops alert route may name one: `{"integration": "<name or int_ id>"}`. Inline actions keep working unchanged (no migration of stored rules); the dashboard offers "save as integration" on an inline action.
- **Rule kinds.** `crash_alert_rules` stay as they are (per-occurrence conditions). New `alert_rules` hold ops rules (§4.2). Both produce **incidents** (`alert_incidents`, `inc_`), so one incident list, one ack/resolve flow and one routing/cooldown/quiet-hours implementation serve both; crash rules keep their 06 §2.10 throttle semantics by mapping `action_interval_s` to the route's `repeat_interval`.
- **Senders.** `Ket.Alerts.Channels.deliver/2` gains the new kinds (§4.3) and real resolve support; delivery runs in the existing `Ket.Crashes.Jobs.Notify` pattern, moved to `Ket.Alerts.Jobs.Notify` (queue `webhooks`, one action per job, unique per `(incident, route, transition)`).

### 4.2 Ops alert rules

```sql
CREATE TABLE alert_rules (
  id              uuid PRIMARY KEY,           -- alr_ (shared prefix with crash rules; separate table)
  org_id          uuid NOT NULL, project_id uuid, env_id uuid,  -- all NULL beyond org = instance rule (instance:admin)
  name            text NOT NULL,
  kind            text NOT NULL,              -- 'threshold' | 'event'
  metric          text NOT NULL,              -- catalog key (table below) or 'connector_query'
  filters         jsonb NOT NULL DEFAULT '{}',-- e.g. {"script":"billing-*","hook":"events.trigger*","provider":"openai"}
  aggregation     text,                       -- p50 | p95 | p99 | avg | max | min | sum | count | rate | ratio
  op              text, threshold double precision,
  window_s        integer NOT NULL DEFAULT 300,   -- 60 .. 86400, evaluated every 60 s
  for_s           integer NOT NULL DEFAULT 0,     -- condition must hold this long before firing (pending state)
  resolve_after   integer NOT NULL DEFAULT 2,     -- clean evaluations before resolved
  no_data         text NOT NULL DEFAULT 'keep',   -- keep | ok | alert
  group_by        jsonb NOT NULL DEFAULT '[]',    -- e.g. ["script","hook"]: one incident per group
  severity        text NOT NULL DEFAULT 'warning',-- critical | error | warning | info
  routes          jsonb NOT NULL DEFAULT '[]',    -- [{integration, min_severity?, notify_resolved?, quiet_hours?}]
  repeat_interval_s integer NOT NULL DEFAULT 14400, -- re-notify while firing; 0 = never
  muted_until     timestamp(6),
  enabled         boolean NOT NULL DEFAULT true,
  created_by text NOT NULL, inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL
);
CREATE TABLE alert_incidents (
  id uuid PRIMARY KEY,                          -- inc_
  rule_id uuid,                                 -- alr_ (ops or crash rule) or NULL for external sources
  source text NOT NULL,                         -- ket_rule | crash_rule | grafana | alertmanager | uptime_kuma | sentry ...
  integration_id uuid,                          -- the alert_source integration, when external
  scope_org uuid NOT NULL, scope_project uuid, scope_env uuid,
  dedup_key text NOT NULL,                      -- rule id + group values, or the source's fingerprint
  state text NOT NULL,                          -- pending | firing | resolved
  severity text NOT NULL, title text NOT NULL, summary text, labels jsonb NOT NULL DEFAULT '{}', value double precision,
  started_at timestamp(6) NOT NULL, resolved_at timestamp(6), last_notified_at timestamp(6),
  acked_by text, acked_at timestamp(6), flapping boolean NOT NULL DEFAULT false,
  UNIQUE (scope_org, dedup_key, started_at)
);
```

Metric catalog (`alert_rules.metrics` returns it with each metric's filters, aggregations and scope):

| Metric | Source | Scope | Filters / group_by | Example |
|---|---|---|---|---|
| `script.duration` | `script_invocations.wall_us` (analytics, any backend) | env | script, hook, hook_class, runtime | p95 > 800 ms over 10 min |
| `script.timeouts`, `script.errors`, `script.error_rate`, `script.circuit_open` | `script_invocations.status` | env | script, hook | error_rate > 5 % over 5 min |
| `ai.error_rate`, `ai.latency` (ttfb or total), `ai.spend` | `ai_requests` | env | provider, model, key, alias | spend sum > 50 USD per hour |
| `ingest.wal_fill`, `ingest.flush_lag`, `ingest.rejected` | node metrics (Peep) | instance | node | WAL fill > 0.6 for 5 min |
| `ingest.warnings` | ingestion warnings | env | warning kind | `unknown_registry_value` count > 100 / h |
| `jobs.backlog`, `jobs.oldest_age` | Oban (app DB) | instance | queue | oldest available job > 60 s |
| `disk.free_ratio`, `appdb.size`, `analytics.size` | node volumes (WAL, data dir), app DB, `system.disks` / DuckDB file / Doris `SHOW DATA` | instance | node, volume | free < 15 % |
| `health.unready` | `Ket.Health` readiness per role | instance | node, role | any role unready for 2 min |
| `analytics.errors` | insert/query error counters of the active backend (`clickhouse`, `duckdb`, `doris`) | instance | backend, op | insert errors > 0 for 5 min |
| `integration.failing`, `import.lag` | integration health and freshness (§2.4, §9.6) | org/project/env | kind, name | |
| `otel.rejected` | OTLP receiver (§6.2) | env | signal | |
| `connector_query` | a PromQL instant query on a `prometheus` data source (§7.2), one value per series | any | series labels | anything Prometheus already measures |
| `backup.age` | hours since the newest `ok` backup per plan (13 §7.5) | instance / scope | plan | > 26 h |
| event metrics (`kind = event`): `deploy.failed`, `deploy.rolled_back`, `backup.failed`, `backup.verify_failed` (13 §7.5), `dsr.partial`, `budget.exceeded` | the internal event bus (08 §3.3 event types) | env / instance | script, kind | fire once per event, resolve on the next success |

Evaluation: `Ket.Alerts.Jobs.Evaluate` (Oban cron, every minute, jobs role, one global job). It groups the enabled threshold rules by `(env, source table)` and runs **one** analytics query per group per minute (all of that table's rules as `countIf`/`quantileIf`-style columns in the active backend's dialect, through `Ket.Analytics`, so all three backends work), one Oban query, and reads node metrics from `Ket.Alerts.NodeMetrics` (every node publishes a ≤ 4 KiB snapshot of the alertable Peep series over PubSub every 15 s; the evaluator keeps the last 24 h per node in a ring buffer). States per (rule, group): `ok → pending` (condition true, waiting `for_s`) `→ firing → resolved` (false for `resolve_after` evaluations). No data follows `no_data`. Flapping: more than 4 transitions in an hour marks the incident flapping; it notifies once and then only when it has been stable for 30 min.

Defaults shipped (seeded per instance, enabled, with no route until the owner picks a channel, so they show on `/admin/alerts` but notify nobody): the 01/08 §8.3 Prometheus alert set mirrored as Ket rules (WAL filling, analytics insert failing, Oban backlog, workerd restarts, disk low, backup stale) plus `script.error_rate > 10 %`, `ai.error_rate > 5 %`, `integration.failing`. Operators with Prometheus keep `deploy/prometheus/ket-rules.yaml` (#125); both can run.

As built (#232): the rules engine is its own context `Ket.AlertRules` (rules `alr_`, incidents `inc_`, deliveries `ald_`, settings `als_`; `Ket.Alerts` keeps the senders) with `Ket.AlertRules.Jobs.Evaluate` (one global cron job) running **one analytics statement per rule** (ClickHouse SQL rewritten for DuckDB and Doris, goldens per dialect; `HAVING count() > 0` makes an empty window no data on every backend), not one per table and env. Catalog built: `script.{duration,errors,error_rate,timeouts,circuit_open}`, `ai.{error_rate,latency,spend}`, `ingest.warnings` (analytics); `ingest.{wal_fill,flush_lag}`, `disk.free_ratio`, `health.unready`, `analytics.errors`, `scripts.restarts`, `vm.memory` (node snapshots, `Ket.AlertRules.NodeMetrics`); `jobs.{backlog,oldest_age}`, `appdb.size`, `integration.failing`; event metrics from webhook events and telemetry (`export.failed`, `connector.failing`, `git_remote.failing`, `integration.failing`, `dsr.failed`, `script.quarantined`, `script.canary_rolled_back`, `flag.*`, `experiment.guardrail_breached`, `policy.halted`, `ai.budget.threshold`), resolved by their recovery event where one exists. Not built (their sources do not exist yet): `ingest.rejected`, `analytics.size`, `import.lag`, `otel.rejected`, `connector_query`, `backup.age`, `deploy.*`/`backup.*`/`budget.exceeded` events. Added (#241): `connector_query` (scope env, filters `connector` and `query` up to 4000 bytes, aggregation `last`): the PromQL instant query runs on the named `prometheus` connector in each environment the rule covers at the evaluation time; each series is a group labelled with its labels (plus `env` above an environment), NaN is no data, and an environment without the connector is skipped while another answers. Incidents use `org_id`/`project_id`/`env_id` (not `scope_*`), add `firing_at`, `last_eval_at`, `ok_count` and `transitions` (the flapping window) and are unique per open `(org_id, dedup_key)`. Defaults are seeded per org (not per instance) at the first evaluation.

### 4.3 Channels

Existing senders unchanged in behaviour; new senders follow the same contract (`:ok | {:error, short}`, never the URL or token in errors, `Ket.Egress` guard, 10 s timeout):

| Kind | Request (verified 2026-11-30) | Severity mapping | Resolve |
|---|---|---|---|
| `ntfy` | `POST <base>/<topic>`, body = message, headers `Title`, `Priority` (1–5), `Tags`, `Click` (incident URL), `Markdown: yes`; auth `Authorization: Bearer tk_…` or Basic ([docs](https://docs.ntfy.sh/publish/)) | critical 5, error 4, warning 3, info 2 | "Resolved: …" message, priority 2 |
| `gotify` | `POST <base>/message`, header `X-Gotify-Key: <app token>`, JSON `{title, message, priority}` ([docs](https://gotify.net/docs/pushmsg)) | critical 10, error 8, warning 5, info 2 | message |
| `matrix` | `PUT <hs>/_matrix/client/v3/rooms/{roomId}/send/m.room.message/{txnId}`, `Authorization: Bearer <access token>`, `{msgtype: "m.notice", body, format: "org.matrix.custom.html", formatted_body}`; `txnId` = the delivery id, so a retry is idempotent; 429 `M_LIMIT_EXCEEDED` honours `Retry-After` ([spec](https://spec.matrix.org/latest/client-server-api/)) | prefix in body | message |
| `mattermost` | `POST <server>/hooks/<id>`, JSON `{text (≤ 16383), username?, icon_url?, props?}`, reply `ok` ([docs](https://docs.mattermost.com/developers/integrate/webhooks/incoming)) | prefix | message |
| `telegram` | `POST https://api.telegram.org/bot<token>/sendMessage`, `{chat_id, text (≤ 4096), parse_mode: "HTML", message_thread_id?, disable_notification}`; `{ok:false}` is an error ([Bot API](https://core.telegram.org/bots/api#sendmessage)) | info sent silently | message |
| `email` | SMTP (`KET_SMTP_URL`, `Ket.Alerts.SMTP`), now with per-integration recipients | subject prefix | message |
| `grafana_irm` | `POST <host>/integrations/v1/formatted_webhook/<token>/`, `{alert_uid: dedup key, title, state: "alerting" \| "ok", message, link_to_upstream_details}`, optional `Authorization: Bearer glsa_…` ([docs](https://grafana.com/docs/grafana-cloud/alerting-and-irm/irm/integrations/custom-integrations/incoming-webhooks/oncall-webhooks/)) | in title | native: `state: "ok"` |
| `alertmanager` | `POST <am>/api/v2/alerts`, a JSON array of `{labels: {alertname, ket_rule, severity, scope…}, annotations: {summary, description, ket_url}, startsAt, endsAt, generatorURL}` ([openapi](https://github.com/prometheus/alertmanager/blob/main/api/v2/openapi.yaml)) | `severity` label | native: while firing, re-posted every evaluation with `endsAt` = now + 3 min (Alertmanager resolves alerts that stop arriving); on resolve `endsAt` = now |
| `webhook` | as today (Standard Webhooks), body gains `status: "firing" \| "resolved"`, `incident`, `rule`, `labels` | field | native |
| `pagerduty` | as today (Events API v2, `dedup_key`) | as today | native |
| `discord`, `slack`, `msteams` | as today; 429 honours `Retry-After` (Discord `X-RateLimit-*`, Slack 1 msg/s per channel) | as today | message |
| `n8n`, `node_red`, `activepieces`, `windmill`, `workflow` | the external-workflow delivery of §5.3 with an `alert` payload | field | native (`status`) |
| `script_job` | enqueues `jobs.run:<name>` in the rule's env with the incident as the job payload (a Ket script reacts to an alert without a new hook family) | field | native |

Grafana OnCall OSS was put in maintenance mode on 2025-03-11 and archived on 2026-03-24 ([blog](https://grafana.com/blog/grafana-oncall-maintenance-mode/)); its successor Grafana IRM is Grafana Cloud only. The `grafana_irm` kind targets Grafana Cloud IRM and still works against a last-release OnCall OSS (same formatted-webhook URL shape); the docs say so, and point self-hosters who want an open-source on-call tool to Alertmanager.

Per-integration rate limiting: one delivery at a time per integration (Oban partition by `integration_id`), backoff on 429 with `Retry-After`, the 08 §3.3 retry schedule capped at 1 h for alerts (an alert older than that is stale; the incident page shows the failed delivery).

As built (#232): ntfy publishes JSON to the server root (`{topic, title, message, priority, tags, click, markdown}`) instead of headers; `script_job` enqueues the env's `jobs.run:<job>` like the crash `script` action. Retry-After is read as seconds (Discord: `X-RateLimit-Reset-After`); the Notify job snoozes for it. Oban (not Pro) has no partitions, so deliveries to one integration may overlap instead of running one at a time. Crash rule actions accept `{integration}` (or `{type: "integration", integration}`) and crash notifications open and resolve `crash_rule` incidents.

### 4.4 Routing, cooldown, dedup, resolve, quiet hours

- **Routes.** A rule's `routes`, else the scope's default route list (`alert_settings` per org/project/env: `default_routes`, `quiet_hours`), else nothing (dashboard only). Each route: `integration`, `min_severity` (default `warning`), `notify_resolved` (default true for ops rules, false for crash rules, keeping 06 behaviour), optional `quiet_hours` override.
- **Dedup.** Incident key = rule id + `group_by` values (ops), `iss_` id (crash), the source fingerprint (Grafana `fingerprint`, Alertmanager `fingerprint`, Kuma monitor id, Sentry issue id). One open incident per key; transitions notify once per route (Oban uniqueness on `(incident, route, transition)`); alert sinks get the key as their native dedup id.
- **Cooldown.** `repeat_interval_s` re-notifies a still-firing incident (default 4 h; 0 never). A rule that resolves and fires again within 5 min reopens the same incident instead of creating a new one.
- **Quiet hours.** `{tz, days: ["mon"…], from: "22:00", to: "07:00", mode: "suppress" | "defer", except_severity: ["critical"]}`. `defer` sends one summary per route at the end of the window (incidents that fired and their current state); `suppress` drops notifications (the incident still records them as suppressed). Mute: `alert_rules.mute {until}` and per-incident ack (stops repeats, not resolve notices).

As built (#232): quiet hours are validated per route and per settings row (zone, days, HH:MM, `from ≠ to`); a `defer` route's summary goes out on the first evaluation after the window. `alert_rules.mute {minutes}` (0 unmutes) instead of `{until}`.

### 4.5 Ops

`alert_rules.{list,get,create,update,delete,enable,disable,mute,test,metrics}` (`alerts:read/write`; instance rules `instance:admin`); `alert_rules.test` evaluates a rule now without saving and returns the value per group and the would-be state; `alert_incidents.{list,get,ack,resolve,notify_test}`; `alert_settings.{get,update}` (default routes and quiet hours per scope). Crash rule Ops (06 §2.13) accept `{integration}` actions. All are generated into REST, MCP and the agent (R-3).

As built (#232): no `enable`/`disable` Ops (`update {enabled}` does it); `alert_settings.update` takes `clear_quiet_hours: true` to remove them. Every Op is org-scoped (`/api/v1/orgs/:org_id/alert-rules…`, `project_id`/`env_id` pick the level). The script bridge `utils.notify` (`notify.send`, capability `notify`) has the REST/MCP twin `integrations.notify`.

### 4.6 Dashboard

`/alerts` keeps insight alerts and gains tabs **Rules** (ops rules of the env and project, a metric picker with a live preview chart from `alert_rules.test`, routes editor with channel pickers from integrations), **Incidents** (all sources: Ket rules, crash rules, Grafana, Alertmanager, Uptime Kuma, Sentry; filters state/severity/source; ack/resolve) and **Settings** (default routes, quiet hours). Instance rules live at `/admin/alerts` with the same components.

As built (#232): `/alerts` is a new env page (no insight alerts there yet) in the reliability group, and `/admin/alerts` an admin page; both use `components/alerts/ops-alerts.tsx`. The preview runs on demand (12 windows). The crash rule editor gained an "Integration" action.

### 4.7 Incoming alerts (Grafana, Alertmanager, Uptime Kuma, Sentry)

An `alert_source` integration owns an incoming endpoint. Its payload is normalized into incidents (§4.2 `source` ≠ `ket_rule`), shown with Ket's own, routed through the same routes when the integration sets `forward: true`, and dispatched to handlers:

- Ket scripts: `webhooks.receive:<integration name>` (the existing always-durable hook, 03 §6.2) receives `{source, status, incidents: [...], raw}`.
- External workflows (§5): an integration route of kind `n8n`/`node_red`/`activepieces`/`windmill`/`workflow`.
- Journeys: a script handler may call any journey Op, and once R-28 journeys have a webhook entry node it can name the integration directly; this plan adds no journey trigger of its own (05 is not edited here).

As built (#242, #247, Milestone H): the shared half of every `alert_source` kind is `Ket.Integrations.AlertSource` (moved out of the `grafana` kind): `record/4` opens and resolves incidents, forwards them when `forward` is on, and queues the `webhooks.receive:<name>` handlers of an env install with `{source, status, incidents, raw}`. Test notifications reach only the handlers. `Ket.AlertRules.settle_external/2` closes the open incidents of one install that a test picks (a monitor the status page shows up again, an attack notice that ran out); `AlertSource.settle/2` forwards those resolves when `forward` is on. A monitor put under maintenance resolves through `close_external/3` and is not forwarded. An install of which only a part fails (one of several share links, the push but not the status page) is `degraded`, not `failing`: a failing install is not polled. Incident source `cap` is new. An install whose kind gained an inbound scheme later gets its endpoint at the next save.

## 5. External script sources (n8n, Node-RED, Activepieces, Windmill)

### 5.1 Model: a third script runtime

A script has `runtime` `js`, `elixir` or **`external`**. An external script's versions carry no bundle; the manifest names the target and the hooks it handles:

```json
{
  "hooks": [
    { "id": "crash.issueCreated.background" },
    { "id": "events.trigger.background:signup", "durable": true },
    { "id": "schedules.cron:nightly-sync", "cron": "0 3 * * *" }
  ],
  "external": {
    "integration": "n8n-prod",          // an integration with script_source (§2.3): base URL, auth, signing secret
    "path": "ket/crash-issue",          // appended per tool (§5.4); or "url" for kind workflow
    "mode": "async",                    // async | reply (reply only where §5.2 allows it)
    "timeout_ms": 10000,                // async: default 10 s, max 30 s; reply: max 30 s
    "pii": "masked"                     // masked | full (full needs pii:read at deploy, like a capability escalation)
  }
}
```

Credentials and the signing secret live on the integration, not the version, so rotating them is one place. Everything else is the normal script lifecycle: `script_versions.create` (validation instead of a build), `scripts.deploy` with approvals, canary weights and auto-rollback (03 §9), branch flags (R-15), the git repo (`scripts/<slug>/ket.external.json`, 03 §21), audit. `scripts.runtime` gains `'external'` (03 §9.1).

### 5.2 Eligible hooks

Owner rule: only hooks that do not manipulate data. Mechanically, a hook id is eligible when **no call site waits for its result or effects**:

| Eligible | Why |
|---|---|
| every `.background` variant (e.g. `crash.issueCreated.background`, `events.trigger.background:<name>`, `users.identified.background`, `ai.conversation.ended.background`, `feedback.submitted.background`) | never awaited (R-5); an external handler returns no effects |
| always-durable families without a result: `schedules.cron:<name>`, `jobs.run:<name>`, `webhooks.receive:<name>`, `users.deleted`, `cohorts.entered:<k>`, `cohorts.left:<k>` | they already run inside a job; nothing downstream reads a value |
| `journeys.node:<slug>` (a durable node) in `reply` mode | the journey custom node (R-28's n8n-style nodes, 05 §11.1.1): the JSON reply `{ "port": string, "data"?: object }` is the node's result, validated against its definition like a script's; anything else follows the node's error route |
| alert routes (§4.3) | delivery of a notification, not a hook |

Not eligible (deploy error `invalid_input:hook_not_external`): every sync variant of a request-path or result hook (`ai.onRequest.initialPickModel`, `ai.onRequest.beforeSend`, `ai.onRequest.onError`, `ai.onResponse`, `ai.conversation.newMessage`, `ai.provider.convertRequest:<slug>` and the other converters, `events.transform`, `crash.beforeGroup`, `crash.report`, `flags.evaluate:<key>`, `computed.compute:<key>`, `http.route:<M> <path>`, `messaging.beforeSend`, `insights.transform:<name>`, `policies.target:<policy>`, `policies.decide:<policy>`). The rule is computed from `hooks.json` (`request_path`, `always_durable`, `result_schema`, `effects_allowed`), so a new hook family is classified without editing this list; the dashboard hook picker for an external script shows only eligible ids.

### 5.3 Delivery contract

Request: `POST`, `Content-Type: application/json`, Standard Webhooks headers ([spec](https://github.com/standard-webhooks/standard-webhooks/blob/main/spec/standard-webhooks.md)) signed with the integration's `whsec_` secret: `webhook-id` = the `inv_` id (stable across retries), `webhook-timestamp`, `webhook-signature: v1,<base64 HMAC-SHA256 of id.timestamp.body>` (space-separated list during a secret rotation). Also `traceparent`, `ket-hook`, `ket-env`, and `ket-test: 1` on test runs. Per-tool auth is added on top (§5.4).

Body (`type`, `timestamp`, `data`, as the spec recommends):

```json
{
  "type": "ket.hook.invoke",
  "timestamp": "2026-11-30T10:00:00.000Z",
  "data": {
    "invocation_id": "inv_…", "attempt": 1, "hook": "crash.issueCreated.background",
    "org": "acme", "project": "shop", "env": "production",
    "script": { "slug": "crash-to-n8n", "version": 3 }, "trigger_id": "crs_…", "test": false,
    "ctx": { "…": "the hook's ctx snapshot, the same JSON as the 03 §14.3 ctx capture" },
    "ctx_truncated": false, "ctx_url": null
  }
}
```

- **PII.** With `pii: "masked"` (default) the snapshot passes through the env's PII policy: fields classified PII (06 §5.2: email, IP, names, PII-tagged properties) are replaced by `"‹pii›"`; user ids stay. `pii: "full"` sends them; deploying it needs `pii:read` and shows in the deploy diff like a capability escalation (R-26).
- **Size.** ≤ 256 KiB. Larger snapshots (long AI messages, big stack traces) are cut field by field with `ctx_truncated: true` and a `ctx_url`: a signed, single-use, 15 min URL on the public listener that returns the full captured snapshot.
- **Response.** `async`: any 2xx within the timeout is success, the body is ignored (a Windmill job id or an n8n execution id in the body or headers is kept as `external_ref`). `reply`: a 2xx JSON body within the timeout, validated as above; Activepieces' 204-after-30 s is a timeout. 3xx is a failure (redirects are not followed); 410 disables the route and raises `integration.failing`; 429 and 503 honour `Retry-After`.
- **Retries.** Non-durable `.background`: one attempt (R-5 at-most-once). `durable: true` and always-durable families: the 03 §10 durable retry policy (attempts with backoff, then dead letter). The integration's circuit breaker and the per-`(dpl, hook)` breaker (03 §6.2 rule 5) both apply.
- **Records.** One `script_invocations` row per attempt with `runtime = 'external'`, `status` (`ok`, `error`, `timeout`, `rejected`, `circuit_open`), `wall_us` = the HTTP round trip, `error_name` = `status_<code>` / `connect` / `tls` / `invalid_result`, `error_message` = the first 1 KiB of the response body (secrets scrubbed), `cpu_us` null, `bridge_calls` 0, and the new column `external_ref`; one synthetic `script_logs` line per attempt (method, URL path without query, status, duration). Tracing: a client span `ket.external_hook` (`http.request.method`, `server.address`, `http.response.status_code`) under the invocation span, with `traceparent` sent so a tool that reads it continues the trace. The invocation log page shows external invocations like any other, with the response excerpt.
- **Test runs.** `scripts.test` / the editor's "Send test" builds a ctx from a fixture or a captured invocation (03 §14.4 replay), sends it with `ket-test: 1` and shows status, latency, headers and the response (reply mode: the effects it would apply). For n8n the test can target the test URL (`/webhook-test/<path>`, live only while the editor listens, 120 s).

### 5.4 Per-tool targets (verified 2026-11-30)

| Kind | URL Ket calls | Auth Ket adds | Verifying Ket's signature in the tool | Reply mode |
|---|---|---|---|---|
| `n8n` | `<base>/webhook/<path>` (test: `/webhook-test/<path>`; custom `N8N_ENDPOINT_WEBHOOK` supported via the base) ([docs](https://docs.n8n.io/hosting/configuration/environment-variables/endpoints/)) | optional Header Auth (name + value) or Basic, as configured on the Webhook node | Webhook node "Raw Body" on, Crypto node Hmac SHA256 BASE64 over `id.timestamp.body`, compare in a Code node (constant time); the shipped Ket Trigger node does it for you (§5.5) | Respond to Webhook node; n8n Cloud cuts at 100 s, Ket's max is 30 s |
| `node_red` | `<base><httpNodeRoot>/<path>` (`http in` → `http response`) ([cookbook](https://cookbook.nodered.org/http/create-an-http-endpoint)) | Basic when `httpNodeAuth` is set | `http in` "skip body parsing", Function node with `crypto` exposed via `functionGlobalContext`; the docs ship an importable flow | the `http response` node |
| `activepieces` | the Catch Webhook URL copied from the flow (Ket takes the full URL; reply mode appends `/sync`) | none or a header the flow checks | Code step HMAC check; the shipped piece does it (§5.5) | `/sync` + Return Response; 204 after 30 s = timeout |
| `windmill` | async `POST <base>/api/w/<ws>/jobs/run/p/<path>` (flows `run/f/`), reply `…/jobs/run_wait_result/p/<path>`; or an HTTP route `<base>/api/r/<route>` ([webhooks](https://www.windmill.dev/docs/core_concepts/webhooks), [routes](https://www.windmill.dev/docs/triggers/http_routing)) | `Authorization: Bearer <webhook-specific token>` | `raw=true` + `include_header=webhook-id,webhook-timestamp,webhook-signature` and a 5-line check in the script; or a route with Signature Auth (generic HMAC) | `run_wait_result` / sync route (instance timeout setting) |
| `workflow` | any HTTPS URL | optional header or Basic | any Standard Webhooks library | JSON reply |

Licences, for the docs: n8n is under the Sustainable Use License (not OSI open source; internal business use is fine), Node-RED Apache-2.0, Activepieces MIT community edition, Windmill AGPLv3 core. Ket only calls them over HTTP and bundles none of them.

### 5.5 Shipped nodes (decision: yes for n8n and Activepieces, recipes for the others)

- **`packages/n8n-nodes-ket`** (npm `@ket/n8n-nodes-ket`, MIT, keyword `n8n-community-node-package`, built with `@n8n/node-cli`, no runtime dependencies so it can pass n8n's verified-node rules): credentials `KetApi` (Ket URL + `sk`/`sat` key); a declarative **Ket** node over the REST API (capture event, identify, get/set user properties, User Store get/set/incr, flag get/set state, trigger a job, ack/resolve an incident, deploy a script, run an insight) generated from the OpenAPI subset; a programmatic **Ket Trigger** node whose webhook lifecycle (`checkExists` / `create` / `delete`) creates, updates and deletes an external script bound to the n8n production URL for the eligible hooks the user picks, and verifies Ket's signature in the node. Publishing to npm (and the n8n creator portal, which requires GitHub Actions provenance) is a manually triggered workflow, like the binaries (R-25).
- **`packages/activepieces-piece-ket`** (npm `@ket/piece-ket`, MIT, `@activepieces/pieces-framework`): the same actions with `createAction`, and a `TriggerStrategy.WEBHOOK` trigger whose `onEnable` registers `context.webhookUrl` as an external script and `onDisable` removes it. Installed on self-hosted Activepieces from Settings → My Pieces → Install Piece by npm name.
- Node-RED and Windmill: importable flow / script templates in `docs/guides/integrations/` (signature check, calling Ket's REST API with the OpenAPI client). A Node-RED node package is a later row if asked (scoped name rule for new Node-RED modules noted).

As built (Milestone H, #234): both packages have the same 21 actions, written once in `scripts/automation-nodes/operations.mjs`; `generate.mjs` checks them against `server/priv/openapi/ket.json` and writes the n8n properties, the piece's actions and a copy of the shared external-script client into each package (`--check` in the `js` CI job). Deviations: the packages are outside the pnpm workspace with their own npm lockfiles, because n8n and Activepieces ship large SDKs with their own TypeScript pins; the credential also holds the organization, project and environment ids (an `sk` cannot ask `/me`) and the signing secret; the trigger creates the project's `n8n` / `activepieces` integration when it is missing (never with a loopback address); "trigger a job" is `script_schedules.run`, since `jobs.enqueue` has no public Op; `journeys.node` answers with the workflow's last node, because n8n's Respond to Webhook node refuses custom triggers; a test in the editor uses a second script that is never deployed and gets the latest matching event or a sample through `scripts.test`; an n8n with a custom `N8N_ENDPOINT_WEBHOOK` needs the Webhook node (the integration always calls `/webhook/`). The piece is published as one bundled file without dependencies, like the official pieces. CI job `automation-nodes`; `automation-nodes.yml` (`workflow_dispatch` only) publishes with npm provenance. Tests run the built packages against a fake that checks every request with the OpenAPI document; a server test runs the trigger's calls with a real `sk`. Both triggers add the signed `webhook-id` to their output as `delivery_id`, for dropping duplicates; the n8n trigger warns in the log when the existing integration has another address. n8n and Activepieces run `delete` / `onDisable` before they publish a change, so a republish replaces the script. Nothing was published and no live n8n or Activepieces was used. The Node-RED and Windmill templates are in `docs/admin/integrations/` (#233).

As built (Milestone H, #233): `Ket.Scripts.External` (manifest, delivery, tests), `Ket.Integrations.ScriptSource` (URLs, auth, signature) and the kinds in `Ket.Integrations.Kinds.ScriptSources` (category `automation`, also `notification_channel`: `alert_route` receives alerts and `utils.notify` as signed `ket.notification` requests). An external script is a normal script with runtime `external` whose one source file is `ket.external.json` (`{hooks, external}`), so versions, git, deploy requests, canaries and the CLI (`scripts/<slug>/ket.external.json`) needed no second path. Deviations: `external.target` (`script`, `flow`, `route`) picks the Windmill endpoint; a full `url` must be on the install's own origin; `mode` follows the hooks (`journeys.node` = `reply`, everything else `async`) and a script cannot mix both; a journey node must be `execution: durable`; the `webhook-id` of a durable delivery is derived from its idempotency key (the `inv_` id of each attempt is in the body); `org`, `project` and `env` in the body are ids; `ctx_url` carries a random token stored as its SHA-256 (`KET_EXTERNAL_HOOK_CTX_TTL_S`, single use, expired ones deleted hourly) instead of a signed URL and is null without `KET_PUBLIC_URL`; the size and timeout ceilings are `KET_EXTERNAL_HOOK_MAX_BYTES` and `KET_EXTERNAL_HOOK_MAX_TIMEOUT_MS`; `Retry-After` counts up to 1 h; 410 pauses the version's deployments in that environment and marks the integration `failing`; the per-integration breaker counts only an unreachable tool, timeouts and 5xx; Activepieces' newer 408 is a timeout like its 204; `pii: "full"` is the `pii` capability, granted at deploy like any other; a `scripts.test` of an external script needs a member's approval when a model asks for it, because the workflow really runs. `scripts.test_cases` refuses external scripts. Guides: `docs/scripts/external-scripts.md` and one page per tool in `docs/admin/integrations/`, with the Node-RED flow and the Windmill script. Tests use a local HTTP fake that verifies the signature; no live tool was called. #234 (the n8n and Activepieces packages) builds on `scripts.create`, `script_versions.create` and `script_deployments` as they are.

## 6. OpenTelemetry

### 6.1 Split with #125

| | #125 (exists, scope clarified) | #235–#238 (this plan) |
|---|---|---|
| What | Ket's **own** process: Prometheus `/metrics` on the admin port, Ket's internal traces through the global OTel SDK (`opentelemetry_exporter`, which exports traces; it has no metrics or logs exporter), JSON logs to stdout, shipped Grafana dashboards and `PrometheusRule` | **customer** data: an OTLP receiver per env, storage and views; and per-env export of script invocations, AI proxy requests and script logs to OTLP endpoints configured as integrations |
| Configured by | operator env vars (`KET_TELEMETRY_OTLP_ENDPOINT`, the standard `OTEL_EXPORTER_OTLP_*` vars the Erlang SDK reads) | integrations and env settings (Ops, dashboard) |
| Shares | — | the generated OTLP protobuf modules (§6.2) are used by both the receiver and the per-env exporter |

### 6.2 Receiver

- **Endpoints** on the public listener: `POST /otlp/v1/traces`, `/otlp/v1/logs`, `/otlp/v1/metrics`, so SDKs use `OTEL_EXPORTER_OTLP_ENDPOINT=https://<ket>/otlp` ([OTLP spec](https://opentelemetry.io/docs/specs/otlp/)). `application/x-protobuf` and `application/json` (hex trace/span ids, integer enums, lowerCamelCase), `Content-Encoding: gzip`; the response uses the request's content type; partial acceptance returns 200 with `partial_success.rejected_spans | rejected_log_records | rejected_data_points` and `error_message`; overload returns 429/503 with `Retry-After` (retryable per spec).
- **gRPC**: opt-in listener on `KET_OTLP_GRPC_PORT` (unset = off; 4317 is the convention). The Elixir gRPC server is now `grpc_server` 1.1.0, which runs on Cowboy 2.14 (not Bandit), so it is a separate Cowboy listener inside the `edge` role that only serves the three OTLP `Export` RPCs. Retryable gRPC codes per spec; `RESOURCE_EXHAUSTED` with `RetryInfo` on overload.
- **Protobuf**: Elixir modules generated with `protobuf` (protoc-gen-elixir) from a pinned `opentelemetry-proto` release, committed under `server/lib/ket/otel/proto/` (the Erlang exporter bundles generated modules, but they are internal to it).
- **Auth**: `Authorization: Bearer ket_sk_…` or `x-ket-key: <key>` (OTLP exporters set headers through `OTEL_EXPORTER_OTLP_HEADERS`). A `pk` is accepted for traces and logs from browsers (CORS from the key's allowed origins, 1 MiB per request, the ingest rate limiter); its data is marked unverified like pk events (01 §4.7).
- **Path**: decoded and normalized on the edge, appended to the edge WAL as their own record kinds and written by dedicated batchers, so OTLP gets the same durability, backpressure (shed above the WAL threshold with 503) and CH-outage behaviour as events.
- **Limits** (env settings `otel`, defaults): per request ≤ 10 MiB decompressed, ≤ 10 000 spans / log records / data points; per item ≤ 128 attributes, attribute values ≤ 4 KiB, log body ≤ 64 KiB, span events ≤ 128, links ≤ 128; metrics ≤ 10 000 series per metric name per env (new series beyond it are rejected with an ingestion warning `otel_series_limit`). Over-limit items are truncated or rejected and counted in `partial_success`.
- **Linking**: the user is taken from (first found, span then resource attributes) `ket.distinct_id`, `user.id` ([semconv](https://opentelemetry.io/docs/specs/semconv/registry/attributes/user/)), `enduser.id` (deprecated, still common) → `distinct_id` → `user_id` by 02 §8.1 derivation; `session.id` maps to a Ket session when it is a Ket session id (`@ket/js` exposes it for the browser OTel resource). Crashes link by trace id (Sentry `contexts.trace.trace_id`, stored on the occurrence); AI proxy requests record the inbound `traceparent` (`ai_requests.trace_id`, `span_id`) so a customer's trace shows the AI call, and, with export on (§6.3), Ket's AI and script spans join the same trace. Script invocations already propagate `traceparent` (03 §14.2).
- **Privacy**: span/log attributes and log bodies go through the env's PII policy (06 §5.4) like event properties; the DSR store registry includes the three tables by `user_id`; retention per env (`otel.retention_days`, default 14 for spans and logs, 90 for metrics).

As built (Milestone F, #235):

- **Protobuf**: the receiver reuses the gpb modules `opentelemetry_exporter` 1.11 ships (`:opentelemetry_exporter_{trace,logs,metrics}_service_pb`, opentelemetry-proto with `entity_ref` and `event_name`) instead of committing `protobuf`-generated modules: the same messages with no new dependency or codegen step. #236 and #238 use them too (`Ket.Otel.Decode`).
- **Ids** are stored as lowercase hex `String` (trace 32, span 16 characters; `''` when absent), not 16 / 8 bytes, so they join `ai_requests.trace_id` and `crash_occurrences.trace_id` (both text) without conversion. Span events and links are JSON text (like `attrs`), not arrays. `ts` / `end_ts` are millisecond `DateTime64(3)`, with `start_ns` / `duration_ns` (spans) and `time_ns` (logs) keeping nanoseconds.
- **Retention** is two retention-policy kinds (`Ket.Compliance.Retention`): `otel` (spans, traces, logs; 14 days) and `otel_metrics` (90 days), set with `retention_policies.*` like every other kind, not an `otel.retention_days` setting. Per-row `retention_days` drives the ClickHouse TTL and the DuckDB/Doris janitor.
- **Settings** (`otel_settings.get` with `analytics:read`, `otel_settings.update` with `events:write`: no `analytics:write` permission exists): `enabled`, `accept_publishable_keys` and the limits above, each in a range; stored under `environments.settings.otel`.
- `otel_traces` has one row per (env, day, trace, user): Doris AGGREGATE tables delete and expire only by key columns, so `user_id` (DSR) and `day` (TTL) are in the key; readers merge a trace's rows by `trace_id`. The root is the earliest span without a parent (`argMinIf`).
- `sql_exposed: false` on all four tables until #237 adds their SQL-editor views; no DuckDB ART index (trace reads are time-bounded and use zonemaps).
- The per-metric series cap is counted per edge node over the last hour (`Ket.Otel.Series`, ETS), not cluster-wide. Exemplars are not stored. Errors are problem+json (OTLP clients only read the status and `Retry-After`).
- `ai_requests.span_id` is new; `trace_id` comes from `ket-trace-id`, else the inbound `traceparent`. `crash_occurrences.trace_id` is new (Sentry `contexts.trace.trace_id`).

As built (#236): `KetWeb.Edge.OtlpGrpc` is a `grpc_server` 1.1.0 endpoint (Cowboy 2.22, h2c, `num_acceptors` 10) started by `Ket.Application` only on `edge` nodes with `KET_OTLP_GRPC_PORT` set (no child otherwise). It serves `opentelemetry.proto.collector.{trace,logs,metrics}.v1.*Service/Export` with a pass-through codec and a gzip "compressor" that hands the compressed bytes on, so each request goes through the same `Ket.Otel.authenticate/3`, `Ket.Ingest.Inflight` and `Ket.Otel.export/1` as HTTP (one decoder, one 10 MiB decompression bound, the same keys, limits and WAL). The message cap is 10 MiB plus framing. Errors map to gRPC codes: overload and rate limits answer `RESOURCE_EXHAUSTED` with a `google.rpc.RetryInfo` detail (`grpc-status-details-bin`) carrying the HTTP path's retry delay, a full inflight table `UNAVAILABLE`, bad keys `UNAUTHENTICATED`, a publishable key on metrics `PERMISSION_DENIED`, undecodable bodies `INVALID_ARGUMENT`. The test drives the listener with an HTTP/2 gRPC client (Mint) sending the exporter's wire format (gzip framing, `te: trailers`) for all three signals; no Collector binary runs in CI. The listener serves plaintext only (TLS stays at the proxy, as for HTTP).

Storage (all three backends, 11 §4 mapping rules; each migration declares `ket:sql_exposed` and `ket:dsr` headers):

| Table | Columns (abridged) | Sort / engine |
|---|---|---|
| `otel_spans` | env_id, ts (start), end_ts, duration_ns, trace_id (16 B), span_id (8 B), parent_span_id, trace_state, name, kind, status_code, status_message, service_name, scope_name, resource_attrs JSON, attrs JSON, events (arrays: ts, name, attrs), links (arrays), user_id, distinct_id, session_id, retention_days | CH `MergeTree` ORDER BY (env_id, service_name, ts) with `bloom_filter` on trace_id and user_id; DuckDB table + ART index on (env_id, trace_id); Doris Duplicate Key on (env_id, service_name, ts) with bloom filter on trace_id |
| `otel_traces` | env_id, trace_id, start, end, root_service, root_name, span_count, error_count, user_id | CH `AggregatingMergeTree` fed by a materialized view; DuckDB and Doris: writer-run rollup at flush (11 §7.3 pattern) |
| `otel_logs` | env_id, ts, observed_ts, severity_number, severity_text, body, service_name, trace_id, span_id, resource_attrs, attrs, user_id, retention_days | CH `tokenbf_v1` on body; DuckDB FTS-free `ILIKE` with a time bound; Doris inverted index on body |
| `otel_metrics` | env_id, ts, service_name, name, kind (gauge, sum, histogram, exp_histogram, summary), unit, temporality, monotonic, attrs Map, series_hash, value, count, sum, bucket_bounds, bucket_counts, quantiles | ORDER BY (env_id, name, series_hash, ts) |

### 6.3 Export (per env, through integrations)

`otlp` integrations (`telemetry_sink`): endpoint base URL, protocol `http/protobuf` (default) or `http/json`, headers (credentials in the vault; Grafana Cloud uses Basic instance-id:token on `https://otlp-gateway-<region>.grafana.net/otlp`), signal selection, sampling ratio (errors always kept). What is exported:

- **Script invocations** as spans `ket.script <slug> <hook>` (attributes: hook, hook class, script, version, deployment, runtime, status, cold, bridge calls, effects, user id when present), with child spans per bridge op when the env's capture level is `full`.
- **AI proxy requests** as spans following the GenAI semantic conventions (`gen_ai.operation.name`, `gen_ai.provider.name`, `gen_ai.request.model`, `gen_ai.response.model`, `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`; the semconv version is pinned at build since these are still in development), plus Ket attributes (alias, routing rule, cache hit, cost). Prompt and completion content only when the request's log level includes bodies (04 log levels).
- **Script logs** as OTLP log records correlated to the invocation span; crash occurrences optionally as log records with `exception.*` attributes.

Ket encodes with the §6.2 modules and posts with Finch (the global Erlang SDK serves #125 and cannot route per env): a per-integration buffer flushed at 1 s or 512 items, retries on 429/502/503/504 honouring `Retry-After` up to 3 attempts, then drop with `ket_otlp_export_dropped_total` (telemetry is lossy by design; the source rows stay in Ket).

R-40 (21 §4–§5.2, §6): OTel rows gain `source` and `integration_id` (pulled, backfilled, peer and SDK-traced data); received OTLP can be forwarded per destination with dashboard rules (`forward_rules`, WAL consumers, `otel.store: forward_only`); the SDKs trace with an env switch and one-call server inits.
As built (Milestone F, #238):

- Kind `otlp` (`Ket.Integrations.Kinds.Otlp`, category observability, `telemetry_sink`): settings `endpoint`, `protocol`, `compression` (`gzip` default, or `none`), `headers` (credential), `signals` (`script_spans`, `ai_spans`, `script_logs` by default; `crash_logs` opt-in), `sample_ratio`, `bridge_spans`, `ai_content`, `service_name`. `test/2` sends one span `ket.integration.test`; `health/2` posts an empty trace request. Requests go through `Ket.Egress` (the SSRF guard every integration uses, private ranges allowed) instead of Finch.
- `Ket.Otel.Export` is one process per node (scripts, the AI proxy and the crash pipeline report on any role); an env's installs are cached 30 s in ETS, buffers are per install and env, one flush in flight per buffer, 10 000 items at most. Sampling is by trace id (`Ket.Otel.Export.Build.sampled?/2`), so an invocation's spans and logs share the decision; failed invocations, failed AI requests, `error` log lines and crashes are always kept. Without a `Retry-After` the retry backoff is 1 s then 2 s; a `Retry-After` is capped at 30 s. Metrics `ket_otlp_export_dropped_total{signal,reason}` and `ket_otlp_export_sent_total{signal}`.
- No env "capture level" exists: bridge child spans follow the install's `bridge_spans` (default on, at most 256 per invocation as `Ket.Scripts.Observe` keeps them). A script span joins the ambient OTel trace of the dispatching process (03 §14.2) when there is one, else its trace id is derived from the invocation id (late logs land on the same trace); an AI span is the child of the inbound `traceparent` (`ai_requests.trace_id`, `span_id`).
- AI spans are exported by `Ket.AI.Observe.Writer` after the opt-out check and redaction, so `ai_content` sends only what Ket stores (inline bodies, 16 KiB per side, as `gen_ai.input.messages` / `gen_ai.output.messages`); requests logged at `none` export nothing. GenAI attributes follow semconv schema 1.37.0.

### 6.4 Views and Ops

`/traces` (list from `otel_traces`: service, root name, duration, errors, user; duration histogram; filters in the URL), `/traces/$traceId` (waterfall from `otel_spans` with Ket's own spans for linked AI requests and script invocations, crash and AI request chips, span detail drawer), `/logs` (search: time range, severity, service, body text, attribute filters, trace link; 5 s live mode), metrics as an insight source `otel_metric` in the builder (metric name, aggregation, attribute breakdown), a Traces tab on the user page. Ops: `otel.traces.list`, `otel.traces.get`, `otel.logs.search`, `otel.metrics.names`, `otel.metrics.query` (also used by insights), `otel_settings.get` / `otel_settings.update`; permission `analytics:read` for reads, `analytics:write` for settings.

As built (Milestone F, #237):

- **Op names** are `otel_traces.list`, `otel_traces.get`, `otel_logs.search`, `otel_metrics.names` and `otel_metrics.query`: Op names have two segments (`Ket.Op` checks `area.action`), so `otel.traces.list` cannot register. All five need `analytics:read`, sit in the `events` MCP toolset and are risk `read`; REST under `/api/v1/environments/:env_id/otel/…`.
- **`otel_metric` insights** store `{kind, name, aggregation, group_by, filters, interval, range, viz}`. insights.create / update check the spec with `Ket.Otel.Metrics.check/1` (the Op layer: `Ket.Otel` depends on `Ket.Compliance`, which reaches `Ket.Insights`, so `Ket.Insights` cannot call it); insights.run, dashboard tiles (`dashboards.run`, the dashboard page) and report tiles run them through `otel_metrics.query`. The result is the trends shape (at most 10 series, by absolute sum), so the existing charts draw it. Aggregations: avg, sum, min, max, count, last, p50/p90/p99 (quantiles of gauge and sum points; histograms use sum / count), increase (cumulative sums: per-series max − min in the window). An interval too fine for the window is coarsened (≤ 1500 buckets). Shared views (`/s/$token`) and exports of a metric insight are not wired.
- **Trace page**: AI request and crash links come from `ai_requests.trace_id` and `crash_occurrences.trace_id` (filtered by `ai:read` / `crashes:read`; crash messages masked without `pii:read`); the AI request's span gets a chip in the waterfall. Ket's own script-invocation spans are not merged in: `script_invocations` has no trace id. At most 5000 spans per trace (`truncated`).
- The duration histogram is power-of-two buckets over the filtered traces (first page only). `crashes.get` occurrences now carry `trace_id`, linked from the crash page; the AI request page links its trace id.
- `sql_exposed` stays `false` on the four tables: SQL-editor views need the ClickHouse row policies, the DuckDB and Doris editors and their goldens (a later item).

## 7. Grafana

### 7.1 Ket as a Grafana data source

Decision: **both** a zero-install path and a plugin.

- **Infinity path (works on day one).** Grafana's Infinity data source (`yesoreyeram-infinity-datasource` 4.1.8, maintained and signed by Grafana Labs, needs Grafana ≥ 11.6, [catalog](https://grafana.com/api/plugins/yesoreyeram-infinity-datasource)) calls a new Op `insights.frame` (`POST /api/v1/insights/frame`, R-3): input an insight id, an InsightSpec or a KetQL query, plus `from`, `to`, `interval_ms` and variables (Grafana's `${__from}`, `${__to}`, `${__interval_ms}`); output a flat table `{fields: [{name, type}], rows: [[…]]}` that Infinity's backend parser reads, so Grafana alerting works on Ket data. Auth: a read-only `sat` key with an IP allowlist (R-19). Ket ships `deploy/grafana/provisioning/ket-infinity.yaml` and example dashboards.
- **Ket plugin.** `packages/grafana-datasource` (plugin id `ket-ket-datasource`, created with `@grafana/create-plugin`): a query editor with an insight picker, KetQL editor with variable support and an annotation query (deploys, flag changes, releases, incidents) and a **Go backend** (Grafana requires a backend for alerting and query caching). Go is pinned in `mise.toml` as an opt-in tool for this package only (owner rule: SDK toolchains opt-in). It ships unsigned: installed with `GF_PLUGINS_ALLOW_LOADING_UNSIGNED_PLUGINS=ket-ket-datasource` (or `allow_loading_unsigned_plugins` in `grafana.ini`), or privately signed by the operator with `npm run sign -- --rootUrls <grafana url>` (free, own instance only). Community signing requires a public catalog listing and review: an owner decision after v1 (§14).

As built (#239): `insights.frame` is env-scoped like the other insight Ops (`POST /api/v1/environments/:env_id/insights/frame`), takes exactly one of `insight_id`, `ast`, `ketql` (shorthand for `sql` with dialect `ketql`) or `sql`, and reuses `insights.export`'s source, masking and table shaping (wide or long, 100 000 rows). `from`/`to` take epoch ms or ISO 8601 and become `date_from`/`date_to`; `interval_ms` becomes the largest of minute..month that fits; explicit `variables` win. Output `{fields: [{name, type: time|number|string}], rows, records?, meta}` with times in epoch ms; `records: true` adds row objects for Infinity's root selector. Shipped in `deploy/grafana-examples/` (outside the monitoring overlay's mounted `deploy/grafana`): `ket-infinity.yaml`, `ket-dashboards.yaml` and the example `ket-product.json`; guide `docs/guides/integrations/grafana.md`. The Ket plugin is #240 (not built here); it can call `insights.frame` unchanged.

As built (Milestone H, #240): `packages/grafana-datasource`, plugin id `ket-ket-datasource`, Grafana ≥ 11.6.

- **Backend** (`pkg/`, `grafana-plugin-sdk-go` 0.303.3, Go 1.27.4 pinned in the package's own `mise.toml`, not the root's): insight and KetQL queries through `insights.frame`, annotation queries through `annotations.list` (time, timeEnd, title, text, tags; paged up to the query's limit), the picker through `insights.list` and completion through `sql.schema` as resource calls. No Op changed. *Time series* (default) sorts by time and turns text columns into labels, so alert rules get one instance per series; *Table* and *Long table* keep rows. Errors are downstream errors that name the fix.
- **Settings**: URL, key, `envId` (empty: `current`, for an env-bound key), `projectId` (else looked up with `environments.get`), `timeout`, `maxResponseMB`, `maxConcurrentQueries`, private CA, skip TLS verification.
- **Variables**: `{name:Type}` in KetQL binds the dashboard variable of the same name through `params` (lists for `Array(…)`); `$name` is replaced in the text with quotes escaped, multi-value ones as a quoted list. Query variables use the same editor.
- **Not `@grafana/create-plugin`**: its scaffold (webpack, jest, `@grafana/*` packages) would add several hundred packages to the workspace. `scripts/build.mjs` bundles with the workspace's esbuild into the AMD module Grafana loads, `src/grafana.d.ts` types the used part of Grafana's packages (checked against 11.6.16 and 13.4.0), and the Go build runs for linux and macOS (amd64, arm64) and windows amd64.
- **Signing**: unsigned by default. `pnpm run sign --rootUrls …` runs `@grafana/sign-plugin` 4.0.0; Grafana signs only ids that start with the operator's Grafana Cloud org slug, so `--id <org>-ket-datasource` builds the plugin under another id.
- **Distribution**: manual workflow `.github/workflows/grafana-datasource.yml` (R-25) releases the zip as `grafana-datasource-v<version>`; CI job `grafana-datasource` runs both test suites and builds the zip. Example provisioning: `deploy/grafana-examples/ket-datasource.yaml`.
- The smoke check ran on Grafana OSS 11.6.16 and 13.4.0 with a fake Ket: unsigned loading, health, panels, a query variable, annotations and a firing alert rule. Raw backend SQL (`sql.dialect`) is not offered in the editor; a saved SQL insight covers it.

### 7.2 Prometheus, Loki and Tempo as data sources

New connector driver kinds (03 §12) owned by `prometheus` / `loki` / `tempo` integrations: base URL, auth (Basic, Bearer, Grafana Cloud instance id + access-policy token), optional tenant header `X-Scope-OrgID` (Loki, Tempo, Mimir). Kind ops:

| Kind | Ops (API) | Ket limits on top of the server's |
|---|---|---|
| `prometheus` | `query` (`/api/v1/query`), `query_range` (`/api/v1/query_range`; the server caps 11 000 points per series), `series`, `labels`, `label_values` ([API](https://prometheus.io/docs/prometheus/latest/querying/api/)) | ≤ 500 series and ≤ 200 000 points per call; `timeout` = min(caller, connector) |
| `loki` | `query`, `query_range` (`/loki/api/v1/query_range`, `limit`, `direction`), `labels`, `label_values` ([API](https://grafana.com/docs/loki/latest/reference/loki-http-api/)) | `limit` ≤ 5000 lines (Loki's default `max_entries_limit_per_query`) |
| `tempo` | `trace` (`/api/v2/traces/<id>`), `search` (`/api/search`, TraceQL `q`, `limit`, `start`, `end`), `tags` ([API](https://grafana.com/docs/tempo/latest/api_docs/)) | `limit` ≤ 100 traces |

Every call goes through `Ket.Connectors.query/5` (reply cap 4 MiB, cache TTL, breaker, node pool), so the same limits, caching and secret handling apply. Uses:

- **Insights and dashboards**: a dashboard tile source "External query" (connector + query + visualisation), results normalised to series `{ts, value, labels}` or a table and drawn by the existing chart components; dashboard variables interpolate; a Tempo trace opens in the §6.4 waterfall component.
- **Scripts**: `utils.app.db("<name>")` returns a typed client (`query`, `queryRange`, `logs`, `trace`, `search`); `ConnectorKind` gains `"prometheus" | "loki" | "tempo"` (types land with #241).
- **Alert rules**: metric `connector_query` (§4.2) evaluates a PromQL instant query each minute.
- **R-40 (21 §3.3, §4.4–§4.5):** these kinds also pull, backfill and export, and are federation sources for trace detail, `/traces`, `/logs` and dashboard tiles.

As built (#241): the drivers are `Ket.Connectors.Prometheus`, `.Loki` and `.Tempo` on a shared GET helper over the `http` kind (`Ket.Connectors.Observability`: `tenant` setting → `X-Scope-OrgID`, bearer or basic credentials, `?tenant=` in a connection URL); a reply over 4 MiB is an error rather than a cut result. Ops also take the script spellings (`queryRange`, `labelValues`, `tagValues`) and `sql.query` (a script's `query(expr, opts)`); Prometheus adds `series`, `labels`, `label_values`, Loki `logs` (= `query_range`) and `label_values`, Tempo `tag_values`; a range over 11 000 steps is refused before the call. Results are normalised: series `{labels, points: [[unix_seconds, value]]}` (NaN → null), Loki streams `{labels, entries: [[unix_seconds, line]]}`, a Tempo trace in the shape of `otel.trace` (falling back to `api/traces/<id>` on older Tempo). The integration kinds `prometheus`, `loki` and `tempo` (`data_source`, Observability group) run the same drivers for `integrations.query`, test and health; they do not create an owned connector (`cnn_id` stays empty): dashboards, alert rules and scripts name a connector. The dashboard tile is type `external` with `config {connector, op: query_range | query | logs | search | trace, query, step?, limit?}` and `viz.mode` (`line`, `area`, `bar`, `stacked`, `table`); the dashboard runs it through `connectors.query` (viewers need `connectors:read`) and interpolates `$__interval`, `$__range` and `${param}`. A Tempo trace tile opens the waterfall. `alert_rules` metric `connector_query` (§4.2 note). Guide: `docs/guides/integrations/prometheus-loki-tempo.md`. Not built here (R-40 rows of a later run): pull, backfill, export and federation for these kinds, and the Alertmanager `alert_source` of the Prometheus kind (#247).

### 7.3 Alerts both ways

- **Grafana → Ket**: the `grafana` kind with `alert_source` gives a webhook contact point URL (Grafana Alerting "Webhook" integration). Ket verifies Grafana's HMAC: header `X-Grafana-Alerting-Signature`, hex HMAC-SHA256 of the body, or of `timestamp:body` when the timestamp header is configured ([docs](https://grafana.com/docs/grafana/latest/alerting/configure-notifications/manage-contact-points/integrations/webhook-notifier/)); new `Ket.Webhooks.Verify` scheme `grafana` (the existing `hmac` scheme plus the optional timestamp, ±5 min). Each element of `alerts[]` becomes an incident keyed by its `fingerprint`, `status` firing/resolved, labels and annotations kept, `generatorURL`/`dashboardURL` linked; handlers per §4.7.
- **Ket → Grafana**: the `grafana_irm` channel (§4.3), or the `alertmanager` channel pointed at the Alertmanager Grafana uses.

As built (#239): kind `grafana` (`Ket.Integrations.Kinds.Grafana`, provides `alert_source`, `annotation_sink`, `notification_channel` through an optional `irm_url` as the `grafana_irm` kind sends it). Its config `signature_header`/`timestamp_header` are copied to the inbound endpoint on create and update (a cleared one returns to the default). Incidents are keyed `grafana:<install id>:<fingerprint>` (a hash of the labels without one), labels keep annotations as `annotation.<key>` and links as `url.generator|dashboard|panel|silence`; `severity` maps critical/error/warning/info (page/high/fatal → critical, warn/medium → warning, low/none → info, else error). A repeat of a firing alert counts up the open incident. `forward: true` sends new and resolved incidents through the scope's default routes (`Ket.AlertRules.forward_external/2`; `close_external/3` returns what `resolve_external/3` resolved). Script handlers (`webhooks.receive:<install name>`) run only for env installs, best effort (incidents are recorded first).

### 7.4 Annotations

The `grafana` kind with `annotation_sink`: base URL, a service account token with Editor role (`annotations:create`), optional `dashboardUID` (else organization-wide annotations), and the event kinds to send: script deploys and rollbacks, flag state and rollout changes, crash releases and release deploys, experiment start/stop, AI routing changes, incidents. Ket subscribes to its own outbound-webhook event bus (08 §3.3, the same events, no new producer) and posts `POST /api/annotations {time, tags: ["ket", <env>, <kind>], text, dashboardUID?}` ([API](https://grafana.com/docs/grafana/latest/developers/http_api/annotations/)); a resolved incident posts one region annotation (`time` … `timeEnd`). Failures retry on the webhook schedule and never block the change.

R-41 (22 §21) makes this two-way: the `grafana` kind also pulls annotations (`annotation_source`, a 60 s poll with loop prevention by `ket:id:` tags), Ket annotations of every kind (manual ones included) are pushed, updated and deleted, and the Ket data source plugin (#240) answers annotation queries.

As built (#239): `Ket.Integrations.Annotations` maps bus events (`script.canary_*`, `script.quarantined` → `deploys`; `flags.rules_changed`, `flag.rollout_halted`, `flag.scheduled_change_failed` → `flags`; `experiment.started|stopped|concluded` → `experiments`) and takes direct `Ket.Integrations.annotate/3` calls where the bus has no event: script deploys and rollbacks (`Ket.Scripts.Deployments`, after commit), release deploys (`Ket.Crashes.Releases.deploy/4`) and incident transitions (`Ket.AlertRules`: a point on firing, a region on resolve, every source). Config `events` picks kinds (`deploys flags releases experiments incidents`, default all), `tags` adds tags; tags are `ket`, the env slug, the kind, then details (`script:<slug>`, `release:<version>`, the bus type, the incident source and severity). One Oban job per install (queue `integrations`, 8 attempts, exponential backoff); kinds implement the new optional `annotate/3` callback. Not built: AI routing changes (no event exists yet) and release creation (only deploys); the two-way pull, update and delete of R-41 (`annotation_source`) and manual annotations stay with their row and plug in at `Annotations`.

As built (#432): two-way, see 22 §21; the `events` setting and the bus mapping above are replaced by `annotation_kinds` over the rows of `Ket.Annotations`.

## 8. Cap (proof-of-work CAPTCHA)

Cap ([repo](https://github.com/tiagozip/cap), docs at trycap.dev) is self-hosted as **capd** (v4.0.23). The `cap` integration (`event_source`, token verification):

- **Credentials**, either:
  - a **share link** per site key (`GET <capd>/share/<token>?chartDuration=…`, public, read-only, 30 requests / 10 s, returns the same stats as the admin API, plus `/share/<token>/geo-stats`) — the owner's "from share link" path, no admin credential in Ket; or
  - an **API key** (`Authorization: Bot <key>`, created read-only and limited to chosen site keys in capd's "API and MCP" settings): `GET /server/keys` lists site keys, `GET /server/keys/<siteKey>?chartDuration=today|yesterday|last7days|last28days|last91days|alltime` returns `{stats: {challenges, verified, failed, avgLatency, rateLimited}, chartData: {bucketSize, data: [{bucket, challenges, verified, failed, rateLimited}]}}`, plus `geo-stats` ([server.js](https://github.com/tiagozip/cap/blob/main/capd/src/server.js), [share.js](https://github.com/tiagozip/cap/blob/main/capd/src/share.js)).
- **What is imported**: aggregates only, per site key and bucket (Cap's own bucket size: hourly for `today`/`yesterday`, coarser for long ranges): challenges, verified (solves), failed, rate-limited, average latency, and per-country counts from `geo-stats`. Stored in `imported_aggregates` (§9.3). Cap has no per-solve event stream with user identity, so Cap data never reaches users, cohorts or `ctx.user`.
- **Schedule**: every 5 min `chartDuration=today` (one request per site key; a re-polled bucket replaces its previous value), `yesterday` once after midnight in the project timezone; at install a backfill with `last91days` (or `alltime`) at Cap's coarser buckets.
- **Push (optional)**: capd's signed webhooks (`cap-signature: t=<unix>,v1=<hex HMAC-SHA256 of "<t>.<body>">`, `cap-webhook-id`, body `type` ∈ `cap.event`, `cap.digest`, `cap.test`, `cap.update`, `cap.security`, `cap.instance`, [webhooks.md](https://github.com/tiagozip/cap/blob/main/docs/guide/capd/webhooks.md)) are received as incidents/notifications (`cap.security`) and as a trigger for an immediate poll; the signature is the `stripe`-style scheme on a different header, added as Verify scheme `cap`. Whether `cap.event` carries a per-verification record is not documented; #242 checks the capd source and, if it does, counts it live.
- **Token verification**: `utils.cap.verify(<integration>, token)` and Op `cap.verify` call `POST <capd>/<siteKey>/siteverify {secret, response}` (reCAPTCHA-shaped; `{success: true}` or `{success: false, error}`; tokens are single-use) with the site key's secret from the integration credentials ([siteverify.js](https://github.com/tiagozip/cap/blob/main/capd/src/siteverify.js)). Example: an `http.route` or `ai.onRequest.beforeSend` handler that blocks unauthenticated AI calls without a valid Cap token. The verification result is not stored beyond the invocation log.
- **Uses**: Cap tiles on dashboards (solve rate, failure rate, challenges by country), alert rules on `import.cap.failed_ratio`, and the web analytics page shows bot-challenge stats next to traffic when both exist for a host.

As built (#242, Milestone H; read against capd 4.1.5, `main` at 8d4da058): kind `cap` (`Ket.Integrations.Kinds.Cap`), numbers through `Ket.Integrations.Imports.Aggregates` (`imported_aggregates`, replace on re-read).

- **`cap.event`** does carry one challenge per record, but it is not counted live: capd sends only the events matching each webhook's conditions and drops some above its queue limit, so a sum would disagree with capd's own statistics. `cap.event` and `cap.digest` start an early poll, at most one a minute. `cap.security` opens an incident per advisory; the attack types of 4.1 (`cap.account_attack`, `cap.account_sms_fraud`, `cap.account_send_held`) open a warning that ends 30 minutes after the last notice, without account or IP in the labels.
- **Schedule**: capd's days and hours are UTC (not the project timezone), so `yesterday` is read once more after 00:10 UTC. A gap longer than a day is filled from the daily series; backfilled days already held by the hour are left alone.
- **Countries**: with an API key `geo-stats` is all-time, so the import stores each country's growth since the day's first poll; a share link's `geo-stats` follows its duration.
- **Share links** do not reveal the site key: the dimension is `share:<hash12>` with the key's name kept in the cursor. Several links or keys fit one install.
- **Tokens**: `utils.cap.verify` and `cap.verify` resolve to `{success, error, unavailable, action, riskFlags, behavior}`; an unreachable capd is `unavailable: true` instead of an exception, so the script picks fail open or closed.
- **Reading**: Op `imported_metrics.query` (new; also read by the widgets `cap.overview`, `cap.countries` and `uptime.monitors`), alert metrics `import.cap.failed_ratio` and `import.value` (any imported metric). The web view (version 2) has a Cap tile, shown only where a `cap` install exists; it is per environment, as capd reports no host.
- Not built: `import.lag` (belongs to the event imports, #244/#245) and rows per `cap.event`. Guide: `docs/admin/integrations/cap.md`.

## 9. Analytics imports and "Ket as a non-collector"

### 9.1 The setup mode

A customer may keep Plausible, Umami, Matomo or PostHog as the collector on its clients and not install a Ket SDK at all. Ket then receives that tool's data **continuously** (not only a one-time history import) as a secondary sink and uses it wherever the source's detail allows: user resolution, the user store and profiles, cohorts, `ctx.user` in scripts (including the AI router hooks such as `ai.onRequest.initialPickModel` and `ai.conversation.newMessage`), flag targeting, insights. Ket's server-side features (AI proxy, flags evaluated server-side, scripts, crashes via Sentry SDKs or the Sentry import, feedback) work without the Ket browser SDK. The docs make this a first-class setup path (`docs/get-started/ket-as-non-collector.md`, §13).

### 9.2 What each tool exposes (verified 2026-11-30)

| Tool | Raw events | Person / visitor id | Most real-time path | Freshness target | History import |
|---|---|---|---|---|---|
| **PostHog** (Cloud, self-hosted) | yes | `distinct_id`, person id and properties | **push**: a CDP "HTTP Webhook" destination POSTs one templated JSON per event to Ket's inbound endpoint, retried up to 3 times by PostHog ([docs](https://posthog.com/docs/cdp/destinations/webhook)) | seconds (PostHog says "immediately", no SLA) | **batch export** to an S3-compatible bucket (events and persons models, any date range; backfills may duplicate rows, Ket dedupes by uuid) which Ket reads ([docs](https://posthog.com/docs/cdp/batch-exports)); small projects: HogQL `POST /api/projects/:id/query/` with keyset pages on `timestamp` (≤ 50 000 rows per page; 240/min, 2400/h, 10 s per query; PostHog says `/query` is not for exports, so it is the fallback) |
| **Umami** (v2/v3, Cloud) | yes | `distinctId` (from `umami.identify` / `data-distinct-id`), `sessionId` | **poll** `GET /api/websites/{id}/events?startAt&endAt&page&pageSize` every 60 s (newest first; read until the cursor, re-read a 5 min overlap); sessions from `/api/websites/{id}/sessions` (device, browser, OS, country, city) cached by id ([events](https://docs.umami.is/docs/api-reference/get-website-events.md), [sessions](https://docs.umami.is/docs/api-reference/get-website-sessions.md)). No webhooks exist. | ~1–2 min | same endpoints by day windows. Cloud limit 50 calls / 15 s per key; Ket stays ≤ 1 req/s per integration |
| **Matomo** (On-Premise, Cloud) | yes, unless the Visits Log is turned off | `visitorId` (hex), `userId` | **poll** `Live.getLastVisitsDetails` (POST, `token_auth` in the body) with `minTimestamp` = cursor − 10 min, `period=day&date=today`, `filter_limit=1000`, every 60 s ([API.php](https://raw.githubusercontent.com/matomo-org/matomo/5.x-dev/plugins/Live/API.php)). A visit grows while it lasts: each action has a stable derived uuid, so re-reading a visit adds only new actions. No webhooks exist. | ~1–2 min | one call per day, `filter_limit=10000` pages by `filter_offset` (smaller pages adaptively on PHP timeouts) ([FAQ](https://matomo.org/faq/how-to/faq_24536/)) |
| **Plausible** (Cloud Business, CE) | **no** (raw export is Cloud Enterprise only, daily, 30 days back) | **no** (no stable visitor id, by design) | **poll** Stats API v2 `POST /api/v2/query` every 15 min (`time:hour` plus breakdowns), 600 requests/h per team key ([docs](https://plausible.io/docs/stats-api)) | 15–20 min, aggregates only | Stats API by day over `all` |

Matomo with the Visits Log disabled answers "Visits log is deactivated"; the integration then shows `degraded` with that reason and falls back to hourly aggregates from the Reporting API (Plausible-level features only).

### 9.3 Pipeline

```
source → adapter (Ket.Integrations.Imports.<Kind>) → normalized Ket events (02 §2.1) → edge WAL (import record) → batchers → events / users / sessions
                                                    → aggregates → imported_aggregates (aggregate-only sources, Cap)
```

- **Ids and dedupe.** Event `uuid` = UUIDv8 name-based of (integration id, source event id) (PostHog `uuid`, Umami event `id`, Matomo `idVisit` + action index + timestamp), so redeliveries, overlapping polls and repeated backfills collapse on the existing uuid dedupe (02 §6.7) on every backend.
- **Marking.** New `events.source` column (`LowCardinality(String)`, default `sdk`; imports write `import:posthog`, `import:umami`, `import:matomo`; 02 §7.2) and properties `$import_integration` (`int_` id) and `$import_id` (source id). `lib`/`lib_version` keep the source's library when known. Ingest stats, the usage pages and data-quality views split counts by `source`, so "what Ket collected" and "what Ket was sent" never blur.
- **Event names.** PostHog names are kept (`$pageview`, `$autocapture`, `$identify`, custom); Umami `eventType` 1 → `$pageview`, 2 → its `eventName`; Matomo actions → `$pageview`, events → `{category}/{action}` (template configurable) with `category`, `action`, `name`, `value` properties, goals → `$goal` with `goal`, ecommerce orders → `$purchase` with revenue (feeds revenue analytics, 02 §7.8), downloads → `$download`, outlinks → `$outlink`. Each integration has an optional rename map and an include/exclude list.
- **Identity.** Known-user ids become `app_user_id` (PostHog `distinct_id` when it is not an anonymous id, Umami `distinctId`, Matomo `userId`); anonymous ids become `anonymous_id` with a per-integration prefix (`umami:<sessionId>`, `matomo:<visitorId>`, PostHog anonymous `distinct_id` as is) so they cannot collide with Ket SDK ids. PostHog `$identify` with `$anon_distinct_id` merges like the PostHog compat endpoint already does (02 §5.1); PostHog person properties and Matomo visit custom dimensions (mapping) become `$set`. If the customer identifies users with the same id in the source and in its backend, imported users are the same Ket users the server SDK and the AI proxy see.
- **Context.** Country/region/city, device, browser, OS, referrer and UTM come from the source (no GeoIP lookup, no IP stored); sessions are rebuilt from the source's session/visit id (UUIDv8 mapped).
- **Hooks.** Live imports fire event hooks like SDK events (`events.trigger:<name>` and its `.background` variant at the user's shard owner), so a script can react to a Matomo goal or a PostHog event; backfills do not (they use the `/i/v1/import` semantics: no skew correction, no hooks).
- **Consent and PII.** Per integration `consent_basis`: `source_collected` (default: the customer attests that its collector obtained consent; events are stored with the analytics consent bit) or `anonymize` (identifiers dropped, events kept for aggregates only). The env's PII policy (06 §5.4: detectors, hashing, drops) runs on imported properties exactly as on SDK properties; DSR erase/export covers imported events (same tables) and, where the source has an API for it (PostHog persons delete, Matomo GDPR tools), the DSR page links to the source instead of calling it (Ket never deletes data in another tool).

`imported_aggregates` (all three backends): `env_id, integration_id, source, metric, bucket_start, bucket_seconds, dims Map(String,String), value Float64, version` — CH `ReplacingMergeTree(version)` ORDER BY (env_id, integration_id, metric, dims, bucket_start), so a re-polled bucket replaces the earlier value; DuckDB `INSERT OR REPLACE` on the same key; Doris Unique Key model. Written by Plausible, Cap, Matomo-without-Live and Uptime Kuma ping series.

### 9.4 Dedupe when Ket's SDK and an import both run

Per integration `overlap`:

- `separate` (default): both are kept. The env setting **primary analytics source** (`sdk` default, or an import integration, or `all`) decides what insights, web analytics and cohorts count by default; every insight has a Source filter. Numbers never double silently.
- `prefer_sdk`: the live importer drops an imported event when a Ket SDK event with the same mapped user, the same mapped name and |Δts| ≤ 2 s exists (one bounded lookup per import batch over its users and time span; deduped rows counted in the run stats). Use when both collectors run on the same pages during a migration.

User properties from both sources merge by timestamp (last write wins, 02 §9.2), so profile state does not double.

### 9.5 Where imported data shows up

| Feature | PostHog / Umami / Matomo (raw) | Plausible / Cap / Matomo without Live (aggregates) |
|---|---|---|
| Users, profiles, user store, identity merge | yes | no |
| `ctx.user` (props, `counts` via `prefetch.eventCounts`, cohorts) in scripts, incl. AI router hooks | yes, as fresh as the source (§9.2) | no |
| Flag targeting on user props and cohorts | yes | no |
| Trends, funnels, retention, paths, stickiness, lifecycle | yes | trends of the imported metrics only |
| Web analytics page | yes | yes (visitors, pageviews, bounce, duration, top pages/sources/countries/devices) |
| Sessions | rebuilt from source sessions/visits | no |
| Experiments (exposure join) | only with Ket flags evaluated for the same user ids | no |
| Alert rules, dashboards, scheduled reports | yes | yes |
| Autocapture details, heatmaps, Ket consent bitmask | PostHog autocapture properties only; no heatmaps; consent per `consent_basis` | no |

Where a feature is unavailable the UI says "not available for aggregate-only sources" next to the source picker; it never shows an empty chart as if there were no data.

### 9.6 Runs, cursors, limits

Each integration keeps a cursor per stream (`integrations.cursor`). A live sync run (`isr_`, kind `sync`) reads from the cursor minus the overlap window, writes, and advances the cursor only after the WAL ack. Backfills run as separate `backfill` runs, newest day first, resumable, cancellable, with progress (rows, days, rate-limit waits). Rate limits: one request at a time per integration, documented limits respected with headroom (Plausible 600/h shared per team key, Umami Cloud 50/15 s, PostHog 240/min analytics), `429`/`Retry-After` and Sentry-style `X-*-RateLimit-*` headers honoured. Freshness: an integration whose newest imported event is older than 3 × its target is `degraded` and feeds the `import.lag` alert metric.

As built (#243, track I run): the framework is `Ket.Integrations.Imports` (ids, marking, rules, consent, `prefer_sdk`
through `Ket.Integrations.Imports.Dedupe`, one bounded read per batch that keeps every event when it fails) on
`Ket.Ingest.ingest_internal/3` with `source: "import:<kind>"` (WAL column `event_source`, so `consent_records.source`
is untouched); kind `posthog` (`Ket.Integrations.Kinds.PostHog`): bearer inbound endpoint for the destination,
backfills from an S3 batch export (JSON Lines, gzip or plain, events and persons models; newest key first, the cursor
`backfill.below` saved after every file, so the same window resumes; Parquet/Brotli files skipped) or HogQL (keyset on
`(timestamp, toString(uuid))`, `page_size` ≤ 50 000, 50 pages per run, one 429 waited out), and `integrations.sync_now`
as the HogQL catch-up (no cron: the push is the live path). `events.source` is a `$source` event property (filters,
breakdowns, KetQL, the editor views); `$source` without the `$` stays a JSON property. The primary analytics source is
the `primary_source` ingest setting (`ingest.update_settings`: `sdk`, `all`, `import:<kind>`, `int_...`); insights and
web analytics take `source` per query, and an env with no enabled event import counts every event (no filter), so it
keeps its rollups. `imported_aggregates.dims` is canonical JSON text, not a Map: a Map cannot be part of a ClickHouse
sort key or a DuckDB/Doris primary key. The 0243 migration also adds `source` to `events_dist` (cluster only).
Seams left for later rows: Umami and Matomo adapters (#244) and Plausible (#245) add their kinds to
`Imports.event_kinds/0` (raw) or write `imported_aggregates` (no writer ships yet: #242, #244's fallback, #245, #247
bring theirs), the aggregate-only notice (#245), the `import.lag` alert metric and freshness `degraded`, ingest stats
and usage split by `source`, cohorts counting the primary source, and the DSR page's link to the source's own delete.

As built (Milestone H, #244, #245): kinds `umami`, `matomo` and `plausible` (`Ket.Integrations.Kinds.*`) poll on
`poll_ms/1` through the existing sync cron; `Imports.Client` paces requests, waits short 429s and turns a long one into
`{:more, stats, cursor, seconds}`, which snoozes the run. A live poll and a backfill write different keys of one cursor
(`Integrations.merge_cursor/2`). Overlapping reads are removed before the write by `Imports.unseen/2` (one bounded
lookup of stored uuids per batch, `Dedupe.stored/3`), because the uuid dedupe of the store only collapses inside its own
window. When that read fails, or the node's analytics writes are a whole poll behind, the poll fails with its cursor
unmoved. Requests are paced per credential and node, not per run. `integrations.create` refuses an analytics import
without an environment (`Imports.placed/3`). Session ids are name-based but UUIDv7-shaped, so session pruning by time works.

- **Umami**: windows are halved above `window_events` or when Umami caps the count; event data is one request per event,
  at most `max_detail_requests` per window. When one fails, the events before it are written and the window is read again.
- **Matomo**: action id = idVisit, time, type, content hash and an occurrence number (not the action index, which moves
  when Matomo reorders). Visits Log off: cursor `mode: aggregates`, `degraded`, Reporting API totals every
  `aggregate_interval_s`; every poll asks for the log first and returns to visits by itself.
- **Plausible**: `imported_aggregates` metrics `visitors, visits, pageviews, bounces, duration_s, events` by hour and,
  with the suffix `_day`, by day (visitors cannot be added up over hours); dims have one key (region and city also
  `within`, the country). Budget: 540 requests per UTC hour and API key over every install, backfills stop at 80 %. A
  live poll starts the day before the last day every breakdown was read on, at most `catch_up_days` back.
- **Reading** (§9.5): `Ket.Insights.Aggregates` answers `insights.query` trends and `insights.web` for a source with
  `aggregate_only`; everything else is `invalid_input` with `details.reason: "aggregate_only"`, which the dashboard shows
  as the notice. New Op `insights.sources` lists the sources for the pickers. Disabled installs stay readable, deleted
  ones until another install of the kind exists. Visitors of several days are the sum of the
  days.
- **Freshness** (§9.6): lag is the time since the last complete poll, not the age of the newest event (a quiet site is
  not degraded); above 3 × the interval (from its creation before the first poll), or after a failed poll (cursor
  `error`), the install is `degraded`. `import.lag` is in the alert catalog. Scheduled runs
  are pruned after 2 days.
- **Consent** (§9.3): `consent_basis` has a third value, `source_collected_marketing` (analytics and marketing bits), because
  the analytics bit alone drops every campaign tag at ingest.
- Left for later: cohorts by primary source, ingest stats and usage split by `source`, the DSR page's link to the source
  tool, a `$other` bucket for aggregate breakdowns, and attribution, journeys and release adoption by source.

R-42: ELT sources (23 Part D) reuse this section's runs, cursors, overlap windows and insert tokens for synced tables, and the pipelines catalog (23 §6.9) shows every import next to sources and destinations.

## 10. Ops tools

### 10.1 Uptime Kuma

Uptime Kuma 2.x has no REST admin API (admin is socket.io only; a small REST API exists only in the 3.0 betas), so Ket does not manage monitors ([api-router.js](https://github.com/louislam/uptime-kuma/blob/master/server/routers/api-router.js)).

- **In**: a Kuma "Webhook" notification pointed at the integration's inbound URL (Kuma can add headers, so the endpoint uses Basic auth). Payload `{heartbeat: {monitorID, status (0 down, 1 up, 2 pending, 3 maintenance), time, msg, ping, duration, …}, monitor, msg}` → incidents keyed by monitor id (down fires, up resolves, maintenance silences) and handlers per §4.7. Optionally a public status page (`GET /api/status-page/heartbeat/<slug>`, no auth) is polled every minute for ping history into `imported_aggregates` (`uptime.ping`, `uptime.up` per monitor) for dashboards.
- **Out** (`status_target`): Ket pushes its own health to a Kuma **Push** monitor: `GET <kuma>/api/push/<token>?status=up|down&msg=<text>&ping=<ms>` every 60 s (match the monitor's heartbeat interval) from the jobs role; `down` with the failing roles in `msg` when `Ket.Health` reports a role unready; `ping` = the readiness probe's app-DB + analytics round trip. If Ket is down entirely, the missing push is what Kuma alerts on.

As built (#247, Milestone H; read against Uptime Kuma 2.5.13, `master` at 40e3957c): kind `uptime_kuma` (`Ket.Integrations.Kinds.UptimeKuma`), inbound scheme `basic`. Kuma sends no notification on the way into maintenance and never repeats a lost one, so with a status page set the poll also resolves an incident whose monitor is up there. The page keeps 100 heartbeats per monitor; pending and maintenance beats do not count in `uptime.up`. The push is an optional kind callback (`heartbeat/2`) run by the cron job `Ket.Integrations.Jobs.Heartbeat` every minute from the jobs role, at the install's `push_interval_s` (60 s or more); it asks every node for its readiness checks, not only its own. Kuma answers a refused push with HTTP 200 or 404 and `ok: false`, which counts as a failed health check. Guide: `docs/admin/integrations/uptime-kuma.md`.

### 10.2 Sentry and GlitchTip (pull crashes)

Ket already accepts the Sentry ingest protocol (SDKs pointed at a Ket DSN, 06 §2.2). This integration covers the other case: the customer keeps sentry.io, self-hosted Sentry or GlitchTip and wants those crashes in Ket.

- **Auth**: Sentry internal-integration token (no expiry; scopes event:read, project:read, plus event:write for state write-back) or a user token; GlitchTip auth token (Profile → Auth Tokens). Both `Authorization: Bearer <token>`.
- **History**: `GET /api/0/organizations/{org}/issues/?query=&project=<id>&start&end&limit=100` (an empty `query` includes resolved issues; cursor pagination from the `Link` header), then per issue `GET /api/0/organizations/{org}/issues/{id}/events/?full=true` (10 per page) up to `events_per_issue` (default the newest 100, plus the issue's counts; `all` allowed) ([issues](https://docs.sentry.io/api/events/list-an-organizations-issues/), [events](https://docs.sentry.io/api/events/list-an-issues-events/)). GlitchTip implements the same routes but has no `full` parameter, so each event body comes from `…/events/{event_id}/json/` ([source](https://gitlab.com/glitchtip/glitchtip-backend/-/raw/master/apps/issue_events/api/events.py)); one GlitchTip code path may build a malformed `Link` header, so the adapter falls back to time-window paging when the cursor does not parse.
- **Continuous (Sentry)**: the internal integration's webhooks ([docs](https://docs.sentry.io/organization/integrations/integration-platform/webhooks/)) to the inbound endpoint, verified with `Sentry-Hook-Signature` (hex HMAC-SHA256 of the body with the client secret: the existing `hmac` Verify scheme with that header). `issue` (created, resolved, assigned, archived, unresolved) drives state; per-event push uses `error.created` where the plan has it (Business/Enterprise on sentry.io; unknown on self-hosted, detected by `integrations.test`) or, on every plan, `event_alert.triggered` from a Sentry alert rule ("a new event is seen", action = this integration), which carries the full event. Sentry wants a reply within 1 s: the endpoint stores and returns 202, processing is async. Fallback, and always for GlitchTip: poll every 2 min for issues with `lastSeen` after the cursor and fetch their new events. GlitchTip's alert webhooks carry only the issue title and link (no event, no user), so they are used as a "poll now" trigger. Rate limits: Sentry publishes no numbers; the adapter reads `X-Sentry-Rate-Limit-Remaining` / `-Reset` and waits ([docs](https://docs.sentry.io/api/ratelimits/)).
- **Mapping**: the API event (`entries` of type `exception`, `threads`, `breadcrumbs`, `request`, `message`, plus `contexts`, `tags`, `user`, `release`, `sdk`, `fingerprints`) is converted back to the ingest event shape and fed to the existing pipeline (`Ket.Crashes.Normalize` → occurrence, `$crash` slim event, alert rules, `crash.report` hooks). Stack frames are already symbolicated by Sentry, so Ket skips symbolication for them. Grouping keeps Sentry's: the fingerprint is `["$import", <integration>, <sentry issue id>]`, so one Sentry issue is one Ket issue, which stores `external_ref` (id + permalink). `user.id` becomes the occurrence's app user id (email/username go through the PII policy; the IP is dropped unless `store_ip` allows it), `release` becomes a Ket release.
- **Dedupe**: occurrences are keyed by Sentry's client-generated `event_id`; an event that also reached Ket through a Ket DSN (an SDK sending to both) is skipped (bounded lookup per batch).
- **State sync**: Sentry/GlitchTip → Ket from `issue` webhooks or polled `status`; Ket → source with `PUT /api/0/organizations/{org}/issues/{id}/ {"status": "resolved" | "ignored" | "unresolved"}` when the integration has `write_back: true` and the token has event:write ([docs](https://docs.sentry.io/api/events/update-an-issue/)). Echoes are ignored (an activity written by the integration does not sync back), conflicts resolve by the latest timestamp.
- **Out**: a crash rule action or route `{integration: "<sentry>"}` can also forward Ket occurrences to a Sentry or GlitchTip project as envelopes on its DSN (for teams moving one way or the other).
- **What it enables**: imported crashes show in `/crashes` and issue pages with a source badge, link to users (`$crash` events give `ctx.user.counts["$crash"]` with `prefetch.eventCounts`, cohorts "users who crashed in 7 days", flag targeting and AI routing on crash-prone users), and feed release health.
- **Freshness**: webhook paths seconds; polling 2 min.

As built (#246): kinds `sentry` and `glitchtip` (`Ket.Crashes.Imports.{Sentry,GlitchTip}` over `Ket.Crashes.Imports`, registered in `Ket.Integrations.Kinds`; category `crashes`, capabilities `event_source` and `notification_channel`). Settings `base_url`, `organization`, `projects`, `events_per_issue` (0 = all), `history_days` (first sync window, default 7), `poll`, `write_back`; credentials `token` and `dsn`. History is `integrations.backfill` (`from`/`to`), continuous sync the install cursor (`since`), run by `sync_now` and the `ImportPoll` cron (every 2 min, every enabled env install with `poll` on); a malformed `Link` on a full page pages by time (the next window ends at the page's oldest `lastSeen`). Each API event is turned back into an ingest event (camelCase frames, `entries`, tags as pairs, release objects) and enters `Ket.Crashes.Ingest` as a server-key crash envelope on an edge node (`:erpc`), so consent, PII, dedupe by `event_id`, grouping, users and `$crash` events are the SDK path's; already stored occurrences are skipped before the call. Import records carry an `import` marker (set only by that entry point) that skips the crash rate bucket and the new-issue storm guard for `$import` fingerprints. `external_ref` is an entry of the issue's existing `links` (`provider`, `external_id`, `integration_id`, `url`), so no column was added. State: source → Ket through `ImportState` jobs (snoozed until the pipeline wrote the issue), as actor `{"integration", id}`, skipped when the status was changed in Ket (a non-integration `status` activity) after the source change; Ket → source through `ImportWriteBack` jobs after the commit of any `Issues.update` status change by another actor, so the webhook echo writes nothing. Sentry webhooks use the `hmac` scheme on `Sentry-Hook-Signature` with the inbound secret set to the client secret (`integrations.rotate_inbound_secret`); `issue` (archived = ignored), `error` and `event_alert` are handled, other resources are acknowledged and ignored. GlitchTip webhooks (scheme `none`) start a sync run. Rate limits: a 429 or `X-Sentry-Rate-Limit-Remaining: 0` waits up to 60 s. Out: `deliver` posts an envelope to the DSN (a crash alert forwards the stored occurrence payload, else a message event); resolves send nothing. Not built: a source badge in the crash UI (the issue page lists the link), release-health feeds beyond the release string, and the `integrations.test` probe for `error.created`. Tests use `Ket.Test.FakeSentry` (Bandit) with recorded API responses and webhook bodies under `server/test/fixtures/sentry_api/`. Guide: `docs/guides/integrations/crash-imports.md`.

### 10.3 Prometheus Alertmanager

- **In** (`alertmanager_receiver`): a `webhook_config` receiver URL with `http_config` Bearer credentials (new Verify scheme `bearer`: constant-time compare of `Authorization: Bearer <secret>`). Payload `version: "4"`, `groupKey`, `status`, `alerts[{status, labels, annotations, startsAt, endsAt, generatorURL, fingerprint}]` ([config](https://github.com/prometheus/alertmanager/blob/main/docs/configuration.md#webhook_config)) → incidents keyed by `fingerprint`; handlers per §4.7.
- **Out**: the `alertmanager` channel (§4.3), so Ket alerts join an existing Alertmanager routing tree (and Grafana's, which can use an external Alertmanager).

As built (#247, Milestone H): kind `alertmanager_receiver` (`Ket.Integrations.Kinds.AlertmanagerReceiver`); `prometheus` delegates its `receive/3` to it and is an `alert_source` too. One incident per `alerts[]` element under `alertmanager:<install id>:<fingerprint>`: the notices of clustered replicas (one install) share it, two separate Alertmanagers with equal labels do not. A payload of another version is refused with an error naming version 4. Guide: `docs/admin/integrations/alertmanager.md`.

## 11. Storage summary (every new analytics table on ClickHouse, DuckDB and Doris)

| Change | Backends | Section |
|---|---|---|
| `otel_spans`, `otel_traces`, `otel_logs`, `otel_metrics` | all three, with retention TTL / Janitor (11 §4.4), DSR headers, `sql_exposed: true`; Ket's kept request traces also write spans here (`service_name = 'ket'`, 13 §17) | §6.2 |
| `imported_aggregates` | all three | §9.3 |
| `events.source` column (default `sdk`) | all three; KetQL and insights get a `source` filter | §9.3 |
| `script_invocations.runtime` value `external` = 3, column `external_ref` | all three | §5.3 |
| `ai_requests.trace_id`, `span_id` (when not already present) | all three | §6.2 |
| crash occurrences: `event_id` dedupe key indexed; issues: `external_ref` | all three | §10.2 |
| app DB: `integrations`, `integration_env_overrides`, `integration_runs`, `alert_rules`, `alert_incidents`, `alert_settings` | Postgres and SQLite/libSQL | §2.2, §4.2 |

Each row's migrations land with the row that needs them and are covered by the shared suite and goldens of track I (11 §8).

As built (Milestone H, #233): `script_invocations.external_ref` is a string column (empty = none) on ClickHouse, DuckDB and Doris; the app DB gained the table of `ctx_url` links.

## 12. Configuration (registered in 01 §10.4)

| Var | Default | Meaning |
|---|---|---|
| `KET_TRUSTED_PROXIES` | — | CIDRs and preset names (`cloudflare`, `fastly`, `cloudfront`, `vercel`, `akamai`, `private`); applies to the whole public listener; `KET_INGEST_TRUSTED_PROXIES` is its deprecated alias (§3.2) |
| `KET_CLIENT_IP_HEADERS` | `auto` | ordered header list for the client IP (§3.3) |
| `KET_GEO_HEADERS` | `auto` | CDN geo header mapping: `auto`, `off`, `cloudflare`, `vercel`, `cloudfront`, `fastly`, `custom` (§3.4) |
| `KET_GEO_SOURCE` | `headers_then_geoip` | `headers_then_geoip`, `geoip`, `headers` (§3.4) |
| `KET_PROXY_RANGES_AUTO_UPDATE` | `true` | daily refresh of preset IP ranges; `false` uses the bundled snapshot (air-gapped) |
| `KET_OTLP_GRPC_PORT` | — (off) | OTLP gRPC listener (§6.2) |

Everything else is per org/project/env settings or integration config, through Ops (01 §10.4 rule: no per-tenant env vars).

## 13. Docs (markdown, R-4)

- `docs/get-started/ket-as-non-collector.md`: choosing between Ket's SDK and keeping Plausible/Umami/Matomo/PostHog (+ Sentry/GlitchTip for crashes), the feature table of §9.5, freshness, setup per tool, server SDK for identity, overlap settings.
- `docs/guides/reverse-proxy.md`: §3.6.
- `docs/guides/integrations/`: one page per kind (notification channels, n8n, Node-RED, Activepieces, Windmill, Grafana, Prometheus/Loki/Tempo, OTLP, Cap, PostHog, Umami, Matomo, Plausible, Sentry, GlitchTip, Uptime Kuma, Alertmanager) with the exact setup on the other tool's side, signature checks and limits.
- `docs/guides/alerts.md`: rules, metrics catalog, routing, quiet hours, incidents.
- `docs/guides/opentelemetry.md`: sending OTLP to Ket (SDK env vars, collector `otlphttp` exporter config), limits, linking users, exporting to Grafana Cloud/Tempo/Jaeger.
- `docs/self-hosting/observability.md` (exists) points to the above for the per-env parts.

## 14. Risks, open questions (defaults chosen)

Risks
- External tools change their APIs (Umami's share-token schema is undocumented, Activepieces' webhook URL format is only on the forum, GlitchTip's `Link` header). Mitigation: adapters are tested against recorded fixtures, every kind has `integrations.test`, failures surface as `degraded`/`failing` with the upstream message.
- PostHog's `/query` endpoint is explicitly not for exports; large histories need batch exports, which are off by default on self-hosted hobby and a paid add-on on Cloud. The docs say so; HogQL paging is the slow fallback.
- An OTLP firehose can dwarf event volume. Mitigation: per-env limits, series caps, the shared WAL backpressure and short default retention.
- Trusting a preset without restricting the origin firewall still lets anyone reach the origin directly; the guide says to firewall the origin to the CDN ranges as well.

Open questions (owner), with the defaults this plan implements
1. Grafana plugin community signing (public catalog listing) after v1? Default: no; ship unsigned + private-signing docs.
2. Node-RED node package? Default: no package in v1, importable flow in the docs.
3. Imported events and Ket SDK events in the same env: default `overlap: separate` with primary source `sdk`.
4. `utils.notify` in sync request-path hooks? Default: refused (background and durable hooks only).
5. Quiet hours let `critical` through by default? Default: yes (`except_severity: ["critical"]`).
