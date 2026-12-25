# 01 — Architecture (foundation)

Status: draft v1 · 2026-11-20 · owner answers of 10 Part 2 (R-1..R-6, OD-01..OD-88) applied · owner of this file: principal engineer
Scope: the shared foundation every other plan file builds on. Subsystem deep designs (ingest wire format, query language, flags, AI proxy, scripting runtime, crash, messaging, agent/MCP, UI, docs, compliance) live in their own plan files and **must** follow the conventions in §15 and §16.

Product frame (binding, 10 R-1/R-2/R-6): Ket is **self-hosted only** and mainly an in-house tool. Every install has one owner; every script author and dashboard member is a trusted admin. There is no hosted multi-tenant service, no billing and no per-tenant quotas. What stays: resource limits so a buggy script or query cannot take the server down, staging-vs-production separation, RBAC between members, audit logs, and every protection against **end users** of the customer's app (public keys, verified identity, rate limits, ingest validation), who remain untrusted. Tiers are only **v1** and **later**; v1 is one release built on parallel tracks, no date (OD-88). License: **AGPL-3.0** (OD-01).

Normative words: MUST / SHOULD / MAY as in RFC 2119. Anything marked **[verify]** is a fact that must be re-checked at kickoff before code depends on it. Anything marked **[spike]** is a time-boxed experiment that gates a decision; each spike lists its fallback.

---

## 0. Decisions at a glance

| # | Decision | Choice |
|---|---|---|
| D1 | Elixir code layout | **One Mix project, one OTP app `:ket`, one release**, contexts enforced at compile time with [`boundary`](https://github.com/sasa1977/boundary). No umbrella. |
| D2 | Node specialization | Same release everywhere; `KET_ROLES` picks which supervision subtrees start (`edge,api,query,ai,scripts,jobs,state`; default `all`). Every node has **one public HTTP listener**; ingest, flags, computed reads and the AI proxy share one hostname and are routed **by path** (OD-86, §2.3). |
| D3 | IDs | UUIDv7 stored as 16 bytes; public form is TypeID-style `prefix_<26 Crockford base32>`. |
| D4 | App DB | Two dialect families behind one `Ket.Repo` facade: `postgres` (AlloyDB / any PG ≥ 15, `postgrex`) and `sqlite` (Turso / libSQL / local file, `ecto_libsql`). Chosen at boot by `KET_APP_DB_URL` scheme. |
| D5 | Analytics DB | ClickHouse via [`ch`](https://ch.hexdocs.pm/readme.html) (HTTP, RowBinary). `ecto_ch` only for low-volume schema-mapped tables. R-25: ClickHouse stays the default of a selectable backend (`KET_ANALYTICS_DB` = `clickhouse`, `duckdb` embedded, `doris`; `questdb` in Later, R-48, 29) behind `Ket.Analytics` (11 §3). |
| D6 | Hot-path reads | Never synchronously hit the app DB on ingest / flag-eval / AI-proxy paths. Config lives in per-node ETS snapshots, invalidated over PubSub, versioned per environment. |
| D7 | Messaging | Distributed Erlang + `libcluster` + `Phoenix.PubSub` (PG adapter). No LISTEN/NOTIFY, no Redis required. |
| D8 | Durable jobs | Oban OSS: `Basic` engine on Postgres, `Lite` engine on SQLite family; notifier `Oban.Notifiers.PG` on both. |
| D9 | User-keyed state | Owner-routed shards (consistent hash of `(env_id, user_id)` → node/partition) for user KV, per-user counters, profile cache. |
| D10 | Ingest durability | Ack after local WAL fsync (group commit), not after ClickHouse insert. Replay is idempotent via `insert_deduplication_token`. |
| D11 | Script runtime | workerd OS processes supervised by Elixir (MuonTrap + cgroup v2), **default 1 process per scripts node, configurable** (OD-74); script code loaded via workerd's `workerLoader` binding; all side effects through an Elixir bridge on a Unix socket. Script authors are trusted (R-1); the process boundary exists for resource limits and the watchdog, not tenant isolation. |
| D12 | Dashboard delivery | TanStack Start built in **SPA/static mode**, served by Phoenix. No Node process in production. Desktop only (OD-16). |
| D13 | Single API surface | Every action is a registered **Op** (`Ket.Ops`). The app REST API (`/api/v1`, secret key or member token), MCP tools, dashboard-agent tools, and the script bridge are generated from or backed by the same registry → parity by construction. **Every feature scripts or the dashboard can use is available through the secret-key app API** (R-3, §9.3). |
| D14 | Object storage | `Ket.Storage` with two backends: local filesystem (default single-node) and S3-compatible. |
| D15 | End-user identity verification | One mechanism, **v1**, on by default for new envs (OD-19): a short-lived HS256 **Ket user token** minted by the customer backend (§4.7). Every public-key endpoint accepts it; every committed event/evaluation carries `identity_verified`. Server-locality flags, offers, public KV/computed reads over `pk` require it. |
| D16 | Durable event hooks | Durable `.background` event hooks (R-5) are driven by a hook WAL consumer **on the edge node** (own checkpoint and retention budget, spill to Oban), not an Oban row per event (03 R11). Oban carries retries, spills, `jobs.enqueue`, cron, incoming webhooks. |
| D17 | MCP server + OAuth AS | **In-house** JSON-RPC MCP server and in-house OAuth 2.1 authorization server (`Ket.MCP`, `Ket.OAuth`; 07 §4.2, §4.10). `anubis_mcp` and `boruta` are not adopted. |
| D18 | Outbound signing | Every Ket-originated signed HTTP request (management webhooks, crash alerts, pipeline destinations, `utils.webhook({sign})`) uses **Standard Webhooks** (`webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<base64 HMAC-SHA256>`) ([spec](https://www.standardwebhooks.com/)). One verifier per server SDK. |
| D19 | User-state ownership | `Ket.Shard` ring runs over role **`state`** (default: nodes with `edge` or `scripts`), not over `scripts` only (§7.3). |
| D20 | Single script-API source | 03 §7 `@ket/script-types` is the only `.d.ts`; other plans list requested additions. CI type-checks every `ts` block in `docs/**/*.md` against it (§3.4 `plan-types`). |
| D21 | Trust and tenancy | Self-host only, one owner per install, all members and script authors trusted (R-1). Org → project → environment stays (OD-87); no workspace level. Environment remains the data isolation unit (staging vs production). |
| D22 | Hook execution | Every hook path is **sync** (awaited by its caller within the hook deadline, may pull data). `<hook path>.background` registers the async variant that never blocks the request (R-5, §8.3). |
| D23 | Packed-format decoder | **Rust NIF** (`ket_wire`, via `rustler`) from the start (OD-34). It parses untrusted end-user bytes, so it is fuzzed in CI and never panics across the NIF boundary (§13). |
| D24 | Distribution | **Docker only** (OD-85), image `ghcr.io/<org>/ket` (OD-83). Compose for single node, Helm for clusters. R-25 adds single-file Burrito binaries (Linux x64/arm64, macOS arm64) and the `ket-setup` CLI (11 §11–§12); the image stays the main distribution. |
| D25 | Docs | **Markdown in the repo is the source**, rendered by a docs site (R-50, reverses R-4's "no site"): `apps/docs`, React Router 8 framework mode, deployable to Cloudflare Pages, Vercel and Netlify or run as the `ghcr.io/<org>/ket-docs` container behind Ket's `/docs/` (30). Generated references (script API, REST/OpenAPI, MCP, hooks, webhook events, env vars, `bill.toml`) stay committed markdown plus data files; try-it panels run against an in-browser mock only. The site keeps a version per release line; each image still bundles the docs of its own commit (07 §7). Ket itself still has no domain (OD-75). |
| D26 | Key management | Env-var keyring default, KMS/Vault option, both v1 (OD-25, §13). |

---

## 1. Subsystem inventory and tiers

Owner-listed features are unmarked; features added for competitive parity are marked **[added]**. Tier = when the architecture must support it: **v1** (the single release, built on parallel tracks, OD-88) or **later** (R-2). Each row names the context module that owns it (§3.2). Every feature in this table is reachable through the secret-key app REST API as well as the dashboard, MCP and, where it applies, scripts (R-3, §9.3); no row is script-only or dashboard-only.

| Area | Feature | Tier | Owner module | Competitive reference |
|---|---|---|---|---|
| Analytics | Events (capture, identify, alias, group) | v1 | `Ket.Ingest`, `Ket.Events` | PostHog, Mixpanel |
| | Packed binary ingest format (Rust NIF decoder, OD-34) | v1 | `Ket.Wire` | — |
| | Identity resolution (anon → identified merge) **[added]** | v1 | `Ket.Users` | PostHog persons, Amplitude |
| | User data store (profiles, devices, OSes, behavior) | v1 | `Ket.Users` | Mixpanel profiles |
| | Insights: trends, funnels, retention, paths, stickiness, lifecycle **[added]**; User Store values usable in insights (OD-37) | v1 | `Ket.Query`, `Ket.Insights` | Amplitude, Mixpanel |
| | Dashboards, saved insights, annotations, public links and embeds (OD-15) **[added]** | v1 | `Ket.Insights` | all |
| | Cohorts (static + dynamic) **[added]** | v1 | `Ket.Cohorts` | all |
| | Group / account analytics (B2B) **[added]** | v1 | `Ket.Users` | PostHog groups, Amplitude accounts |
| | SQL editor over own data, with HogQL-style sugar (OD-42) **[added]** | v1 | `Ket.Query` | PostHog HogQL |
| | Prompt → insight: the agent writes an InsightSpec or KetQL plus an optional capability-free transform script; SQL insights, view tiles, dashboard variables and scheduled reports (R-20, 02 §10.9) | v1 | `Ket.Insights`, `Ket.Agent` | PostHog AI, Hex |
| | Web analytics dashboard (pages, referrers, UTM, vitals) **[added]** | v1 | `Ket.Query` | PostHog web, Plausible |
| | Event schema registry / data governance (allow/deny, PII tags) **[added]** | v1 | `Ket.Events` | Amplitude Govern, Mixpanel Lexicon |
| | Session replay, web and mobile (OD-10; moved to Milestone M by R-43, 24) **[added]** | v1 (M) | `Ket.Replay` | PostHog, LogRocket |
| | Autocapture: pageviews/screens, clicks/forms, rage/dead clicks (OD-13) **[added]** | v1 | `Ket.Ingest` | PostHog |
| | Heatmaps (OD-13) **[added]** | v1 | `Ket.Ingest` | PostHog, Hotjar |
| | Revenue analytics: Stripe / App Store / Play subscription import, MRR, churn, LTV, revenue per cohort **[added]** | v1 | `Ket.Revenue` (Stripe and app-store webhooks via `webhooks.incoming` presets, CH `revenue_events`) | PostHog, Amplitude, Mixpanel, RevenueCat |
| | Funnel correlation / drivers analysis **[added]** | v1 | `Ket.Query` (CH sufficient statistics, same engine as experiments) | Amplitude Compass, PostHog correlation |
| | Notebooks / analysis canvas **[added]** | later | `Ket.Insights` | PostHog, Amplitude |
| | Warehouse sources (join Stripe / app-DB tables in insights) **[added]** | L (R-42) | `Ket.Warehouse`: synced per-env tables in the analytics backend (23 Part D) | PostHog data warehouse |
| | Drop-in compatible ingest (PostHog/Segment API shapes) **[added]** | v1 | `Ket.Ingest` | — |
| | Importers (PostHog, Mixpanel, Amplitude exports) **[added]** | later | `Ket.Pipelines` | — |
| Reliability | Crash reporting | v1 | `Ket.Crashes` | Sentry |
| | Issue grouping (fingerprints), releases, regressions, assignment **[added]** | v1 | `Ket.Crashes` | Sentry |
| | Source maps / dSYM / ProGuard symbolication **[added]** | v1 | `Ket.Crashes` | Sentry |
| | Breadcrumbs, attachments, minidumps **[added]** | v1 | `Ket.Crashes` | Sentry |
| | Performance traces / web vitals **[added]** | v1 | `Ket.Query` | Sentry perf |
| | Native mobile crash via **Sentry-envelope compatibility** (Sentry iOS/Android/RN/Flutter SDKs point at Ket) **[added]** | v1 | `Ket.Crashes` | Sentry |
| | First-party native mobile SDKs: `ket-android` (Kotlin) first, then `ket-ios` (OD-11) **[added]** | v1 | SDKs | all |
| | Logs **[added]** | later | `Ket.Logs` | PostHog logs, Sentry logs |
| | Uptime / cron monitors **[added]** | later | `Ket.Monitors` | Sentry crons |
| | Resource monitor agent KRM (host, process, container, GPU and language-runtime metrics, health checks, log tailing; R-45) and live boards with generated Grafana dashboards | v1 | `Ket.Krm`, `packages/krm` | Datadog Agent, Netdata, node_exporter |
| | Railway integration: detection and connect flow, Railway service and replica metrics as KRM metrics, edge data on request traces, auto clustering, region roles, scaling and autoscaling from Ket (R-46) | v1 | `Ket.Railway`, `Ket.Cluster.Railway` | Railway dashboard |
| | Cloudflare observability: Ket as an OTLP destination for Workers traces and logs, the Connect Cloudflare flow (copy-paste and API modes), Logpush to Ket, ray-id and trace correlation with request traces, worker metrics as KRM metrics, Tail Worker template (R-47) | v1 | `Ket.Cloudflare`, `KetWeb.Logpush`, `packages/cloudflare-tail` | Cloudflare Workers Observability, Logpush destinations |
| Feedback | Feedback capture (widget + API) | v1 | `Ket.Feedback` | — |
| | Surveys (NPS/CSAT/custom, targeted) **[added]** | v1 | `Ket.Feedback` | PostHog surveys |
| | Satisfaction estimation from AI interactions: `$ai_interaction` capture in `@ket/js`, heuristic estimator writing `source=estimated` feedback, prefilled `<AIFeedback>` widget, learned model, opt-in LLM judge (secret key only, OD-60) — all v1 (OD-12) | v1 | `Ket.AI.Satisfaction` | — |
| Flags | Feature flags (%, incremental %, expression rules, script toggles) | v1 | `Ket.Flags` | LaunchDarkly, GrowthBook |
| | User-targeted flags (behavior-driven via scripts) | v1 | `Ket.Flags`, `Ket.Scripts` | Statsig |
| | Per-user behavior policies: behavior vectors, per-flag delta vectors, a `policy` rule that serves each user the variants that move them closest to weighted targets (R-16, 05 §8.6) | v1 | `Ket.Behavior`, `Ket.Policies` | uplift modelling, contextual bandits |
| | Multivariate + JSON payload flags **[added]** | v1 | `Ket.Flags` | all |
| | Local evaluation in server SDKs + edge-evaluated bootstrap **[added]** | v1 | `Ket.Flags` | LaunchDarkly |
| | Experiments / A-B with stats: frequentist + sequential + CUPED, Bayesian available (OD-48) **[added]** | v1 | `Ket.Experiments` | Statsig, GrowthBook |
| | Scheduled flag changes, approvals, flag lifecycle/stale detection **[added]** | v1 | `Ket.Flags` | LaunchDarkly |
| | Remote config (= JSON flag) **[added]** | v1 | `Ket.Flags` | Firebase RC |
| AI | AI proxy: provider registry (org-level or project-level; `baseUrl`, `apiKey`, `apiType` ∈ openrouter/anthropic/google/openai/custom, R-8) over chat, embeddings, rerank, image, video, TTS, STT and decision models (R-9); Bedrock Mantle as a preset, Converse later (OD-62) | v1 | `Ket.AI.Proxy` | Helicone, Portkey, OpenRouter |
| | Smart routing via hooks / decision model | v1 | `Ket.AI.Router` | OpenRouter auto, Portkey |
| | Prompt caching semantics identical to OpenRouter (cache_control passthrough, sticky provider routing) | v1 | `Ket.AI.Proxy` | [OpenRouter caching](https://openrouter.ai/docs/guides/features/prompt-caching) |
| | LLM observability: traces, cost, latency, token usage **[added]** | v1 | `Ket.AI.Observe` | Helicone, Langfuse |
| | Fallbacks, retries, load balancing, timeouts **[added]** | v1 | `Ket.AI.Router` | Portkey |
| | Virtual keys, budgets (enforced in v1, OD-56), per-user rate limits **[added]** | v1 | `Ket.AI.Budgets` | Portkey, LiteLLM |
| | Prompt management / versioning, playground (OD-14) **[added]** | v1 | `Ket.AI.Prompts` | Langfuse, Helicone |
| | Guardrails (PII redaction, moderation hooks) **[added]** | v1 | `Ket.AI.Guardrails` | Portkey |
| | Evals (LLM-as-judge on sampled traffic) **[added]** | later | `Ket.AI.Evals` | Langfuse |
| | Exact-match response cache **[added]** | v1 | `Ket.AI.Cache` | Helicone |
| Automation | Scripts (JS on workerd; Elixir hooks loaded dynamically by admins, OD-08) with versions, activation, rollback | v1 | `Ket.Scripts` | — |
| | Durable background jobs + cron schedules for scripts | v1 | `Ket.Scripts`, Oban | — |
| | Computed data (scripts compute & store; apps read; updates via SSE, WebSocket, ETag polling and outbound webhooks, OD-43) | v1 | `Ket.Computed` | Statsig ID lists |
| | User Store (code name `UserKV`, OD-18) | v1 | `Ket.UserKV` | — |
| | App DB connectors (Postgres, MySQL, Redis, MongoDB, HTTP) | v1 | `Ket.Connectors` | — |
| | Git-backed scripts: one repo per project over smart HTTP, environments as protected `env/<env>` branches, free branches routed by `branch` flags, linked GitHub/Gitea/GitLab remotes (R-15, R-18, 03 §21) | v1 | `Ket.Git` | Vercel/Netlify git deploys |
| | Outbound webhooks (project and org level, OD-84) + event destinations **[added]** | v1 | `Ket.Pipelines` | PostHog CDP |
| | Warehouse export (S3/Parquet, BigQuery, Snowflake) **[added]** | v1 | `Ket.Pipelines` | Amplitude, PostHog |
| | Actions, transformations, real-time destinations, warehouse exports to Snowflake/Redshift/Databricks/Postgres/ClickHouse, endpoints **[added, R-42]** | L | `Ket.Actions`, `Ket.Ingest.Transform`, `Ket.Pipelines`, `Ket.Endpoints` (23) | PostHog, Segment, Tinybird |
| | Alerts & subscriptions (threshold on insight, digest emails) **[added]** | v1 | `Ket.Alerts` | Mixpanel, Amplitude |
| Marketing | Messaging channels: email (Swoosh: SES, Postmark, Resend, SendGrid, Mailgun, SMTP), in-app, webhook, Slack/Discord (OD-09, R-28) **[added]** | v1 | `Ket.Messaging` | Customer.io, Braze |
| | Email providers registered by Elixir or JS scripts (hooks `messaging.provider.*`, R-28) **[added]** | v1 | `Ket.Messaging` | — |
| | Transactional send Op `messages.send` (sk, scripts, MCP/agent with confirmation; R-28) **[added]** | v1 | `Ket.Messaging` | Customer.io transactional API |
| | Mobile push (APNs/FCM, device token registration), web push, SMS (R-28) **[added]** | later | `Ket.Messaging` | Braze |
| | CRM / reverse-ETL sync of cohort membership and person properties (signed webhook, HubSpot, Salesforce, Intercom, Twenty; R-28) **[added]** | v1 | `Ket.Messaging.Sync` (same engine as ad audiences) | Hightouch, Census, Segment |
| | Product tours and onboarding checklists **[added]** | later | `Ket.Messaging` (in-app renderer) | Pendo, Appcues |
| | Journeys / campaigns (trigger → wait → branch → send) with a free-canvas builder and script-registered custom nodes (R-28) **[added]** | v1 | `Ket.Messaging` | Customer.io, n8n |
| | Templates (stored or in the project git repo, script-ctx variables; R-28), subscription preferences (Ket-hosted preference center, OD-51), frequency capping **[added]** | v1 | `Ket.Messaging` | Braze |
| | UTM / attribution, referral tracking **[added]** | v1 | `Ket.Query` | Amplitude |
| | Offers (validated per-user grants) **[added]** | v1 | `Ket.Offers` | Braze promo codes |
| | Ad audience sync (Meta, Google) and ROAS (OD-52) **[added]** | later | `Ket.Messaging.Sync` | Braze, Amplitude |
| AI-native | MCP server exposing every Op (built in parallel with the agent, OD-17) | v1 | `Ket.MCP` | PostHog MCP |
| | Dashboard agent (can do anything the member can, incl. scripts; read-only for viewers, OD-73) | v1 | `Ket.Agent` | — |
| | Docs MCP serving the markdown docs (OD-71); the docs site's own MCP and the agent's choice of docs source (bundled, refreshed bundle, remote docs MCP; R-50, 30 §14) | v1 | `Ket.MCP` (`docs-only` profile), `Ket.Docs` | Mintlify MCP |
| Compliance | Legal compliance (consent auto by region, EEA auto opt-in, OD-20/OD-21; DSR delete/export; retention) | v1 | `Ket.Compliance` | all |
| | Audit log **[added]** | v1 | `Ket.Audit` | LaunchDarkly |
| | SSO (OIDC/SAML), SCIM, 2FA/passkeys **[added]** | v1 (OIDC, 2FA, passkeys) / later (SAML, SCIM) | `Ket.Accounts` | all enterprise |
| Platform | Markdown docs + generated markdown references (script API, REST, MCP), `llms.txt` (R-4) | v1 | `docs/`, `mix ket.docs.gen` | — |
| | Docs site: tabs for scripts, hosting, admin, guides and the API reference, search, try-it against an in-browser mock, docs MCP, `llms.txt` and markdown twins, copy and open in AI, versions per release, edit links; Cloudflare Pages, Vercel, Netlify or Docker, hidden `[docs]` in `bill.toml` (R-50) | v1 | `apps/docs`, `KetWeb.Docs` | Mintlify |
| | First-party ingest domain / reverse-proxy guide **[added]** | v1 | docs + `Ket.Ingest` | PostHog |
| | Fine-grained API keys: grants (permission or role × projects/envs × name pattern), optional expiry, IP allowlist, surfaces (REST, MCP, git), rotation with grace (R-19, §4.3) | v1 | `Ket.Keys`, `Ket.Authz` | GitHub fine-grained PATs |
| | Native offload: Rust only for measured-hot pure functions and new numeric kernels, in the `ket_native` crate (R-17, §11.4) | v1 | `Ket.Native` | — |

Rationale for the competitive additions (2026-11 review, re-tiered by 10 Part 2):
- **Revenue analytics (v1)**: every analytics competitor ships MRR/LTV; without it the experiment revenue metrics have no baseline. Cheap: it reuses incoming-webhook presets and one CH table.
- **Funnel correlation (v1)**: the experiments engine already computes per-variant sufficient statistics in CH; drivers analysis is the same computation keyed by property instead of variant.
- **CRM sync (v1, R-28)**: the audience-sync engine (cohort diff → batched upserts) serves CRMs now (signed webhook, HubSpot, Salesforce, Intercom, Twenty; tested against a mock CRM only) and ad audiences later (OD-52).
- **Mobile push (later, R-28)**: moved out of v1 with web push and SMS (roadmap Later #133); `pigeon` (APNs/FCM) stays the chosen library for when it ships.
- **Heatmaps (v1, OD-13)**: reuse the click autocapture stream; one CH aggregate keyed by `(url, selector, viewport bucket)`.
- **Notebooks, product tours, warehouse sources (later)**: each is a product in itself; they wait until the core insight, in-app and query surfaces are stable. Warehouse sources need a per-env CH database and credential handling that the SQL editor spike (S3) must prove first. **R-42:** warehouse sources moved to milestone L (23 Part D); notebooks stay later.
- **Session replay (later, OD-10)**: the most storage-heavy feature (object storage + CH index); deferring it keeps v1 capacity planning to events, crashes and AI logs. R-43 builds it in Milestone M (24), after K and L, with sampling, triggers and per-day quotas bounding storage.
- **Sentry-envelope compatibility (v1)**: about two weeks of work (06 §2.2.3) and it gives crash reporting on every mobile platform without a native Ket SDK. The native SDKs follow: Android (Kotlin) first, then iOS (OD-11).
- **Satisfaction estimation (v1, OD-12)**: owner-listed; capture, heuristic, prefilled widget, learned model and the opt-in LLM judge all ship in v1.

Open questions — none. Answered: marketing messaging is v1 (OD-09); session replay is later for web and mobile (OD-10).

Risks
- Scope: the inventory is a full PostHog+Sentry+Statsig+Portkey+Customer.io union, and v1 is one release (OD-88). The "later" rows are the mitigation; nothing moves from later into v1 without an owner decision recorded in 10.

---

## 2. System diagram

### 2.1 Component view

```mermaid
flowchart LR
  subgraph Clients
    SDKw[Web / React SDK]
    SDKm[Mobile SDKs]
    SDKs[Server SDKs]
    APPAI[App AI calls]
    DASH[Dashboard SPA]
    MCPc[MCP clients]
  end

  subgraph KET ["Elixir cluster: one release, roles, one public hostname routed by path"]
    EDGE[edge: KetWeb.Edge.Router<br/>/i /f /c /ofrep: ingest / flag eval / computed read]
    API[api: KetWeb.Endpoint<br/>REST /api/v1, Channels, /mcp, SPA, /llms.txt, /docs → raw markdown or the ket-docs container]
    AIP[ai: KetWeb.AI.Router + Ket.AI.Proxy<br/>/ai/v1]
    Q[query: Ket.Query]
    SC[scripts: Ket.Scripts control plane<br/>+ Ket.Scripts.Runtime + Bridge]
    J[jobs: Oban queues]
    AG[Ket.Agent / Ket.MCP]
    SH[Ket.Shard owners<br/>user KV, counters, profile cache]
  end

  subgraph Runtime ["workerd, per scripts node (default 1 proc)"]
    W1[workerd proc 1<br/>host worker + dynamic script workers]
    W2[workerd proc N, optional]
  end

  CH[(ClickHouse)]
  ADB[(App DB<br/>AlloyDB/Postgres or Turso/libSQL)]
  OBJ[(Object storage<br/>FS or S3)]
  VK[(Valkey - optional)]
  EXT[(Customer app DBs<br/>PG/MySQL/Redis/Mongo)]
  PROV[(LLM providers)]

  SDKw & SDKm & SDKs --> EDGE
  APPAI --> AIP
  DASH --> API
  MCPc --> API
  EDGE -->|WAL then batch RowBinary| CH
  EDGE -->|hooks: sync + .background| SC
  EDGE --> SH
  API --> Q --> CH
  API --> ADB
  AIP --> PROV
  AIP -->|hooks: sync + .background| SC
  AIP -->|logs| CH
  SC <-->|UDS HTTP invoke / bridge| W1 & W2
  SC --> SH
  SC --> EXT
  SH --> ADB
  J --> ADB
  J --> CH
  J --> OBJ
  AG --> API
  EDGE & API & AIP -.-> VK
  API --> OBJ
```

### 2.2 ASCII (for terminals / docs that do not render mermaid)

```
 SDKs (web/mobile/server)        App backend AI calls      Dashboard SPA / MCP clients / app backends (sk)
          |  packed KPK / JSON            | OpenAI/Anthropic shape        | REST + WS + MCP
          v                               v                               v
 =========== one public hostname, :8080, KetWeb.PathDispatch routes by path prefix ===========
          | /i /f /c /ofrep               | /ai                           | everything else
          v                               v                               v
 +------------------+         +-------------------+          +-----------------------+
 | edge role        |         | ai role           |          | api role              |
 | KetWeb.Edge      |         | KetWeb.AI.Router  |          | KetWeb.Endpoint       |
 | auth(ETS) decode |         | route/hook/stream |          | Ops registry -> REST, |
 | enrich -> WAL    |         | log -> batcher    |          | MCP, Agent tools      |
 +---+-------+------+         +----+---------+----+          +----+---------+--------+
     |       | hooks               | hooks (deadline)             |         |
     |       +-----------+  +------+                              |         |
     |                   v  v                                     |         |
     |          +--------------------+   UDS HTTP   +-----------------------+
     |          | scripts role       |<------------>| workerd x1 (default),  |
     |          | control plane,     |   invoke /   | MuonTrap, cgroup v2,   |
     |          | bridge, dispatch   |   bridge     | no direct network      |
     |          |                    |              +-----------------------+
     |          +----+----------+----+
     |               |          +--> customer app DBs (Ket.Connectors)
     v               v
 +---------+   +------------+   +---------------------+   +-----------------+
 |ClickHouse|<--| query role |   | App DB (PG | libSQL)|   | Object storage  |
 | events,  |   | Ket.Query  |   | config, KV, Oban,   |   | dumps, maps,    |
 | users... |   +------------+   | audit, scripts      |   | exports, bundles|
 +---------+                     +---------------------+   +-----------------+
        ^ jobs role (Oban): rollups, symbolication, exports, messaging, retention
 All nodes: libcluster mesh, Phoenix.PubSub, ETS config snapshots, Ket.Shard ring.
```

### 2.3 Request paths (normative summaries; deep designs elsewhere)

**Public routing** (OD-86): every node serves one public listener (`KET_HTTP_PORT`, default 8080) behind one hostname (`KET_PUBLIC_URL`). The first plug, `KetWeb.PathDispatch`, matches the path prefix before any Phoenix session/CSRF/parsers run: `/i/`, `/f/`, `/c/`, `/ofrep/` → `KetWeb.Edge.Router`; `/ai/` → `KetWeb.AI.Router`; `/<org>/<project>.git/` → `KetWeb.Git` (git smart HTTP, R-18, 03 §21; project slugs may not end in `.git`); `/docs` and `/docs/` → `KetWeb.Docs` on the `api` role (raw bundled markdown, or a stream to the docs container when `KET_DOCS_UPSTREAM` is set, R-50, 30 §13); everything else → the `KetWeb.Endpoint` pipeline. A prefix whose role is not running on this node returns `421 misdirected_request` (a load balancer misconfiguration). In Helm the Ingress routes the same prefixes to the `ket-edge` and `ket-api` Services (§10.2). SDKs take an explicit host; there is no default Ket domain (OD-75).

**Ingest** (`POST /i/v1/batch`): Bandit → `KetWeb.PathDispatch` → `KetWeb.Edge.Router` (plain `Plug.Router`, no Phoenix session/CSRF) → `Ket.Keys.authenticate_public/1` (ETS lookup by key hash, ≤ 5 µs) → `Ket.Ingest.RateLimit` (ETS token bucket) → `Ket.Wire.decode/1` (codec from the KPK frame: deflate-raw from browsers, zstd from server SDKs, gzip accepted; then packed rows decoded by the `ket_wire` Rust NIF, OD-34; 02 §4.3) → `Ket.Ingest.Enrich` (GeoIP, UA parse, server timestamp, clock-skew correction) → `Ket.Ingest.WAL.append/2` (group-commit fsync) → sync event hooks, if any (R-5: `Ket.Shard.dispatch_events/4` per-user uuid dedupe → counter increment → awaited hook invocation within the hook deadline, fail-open; 03 §6.3) → **HTTP 200 `{accepted: n}`** → in-memory handoff to `Ket.Ingest.Batcher` (per CH table), `.background` event hooks (same dispatch, not awaited), `Ket.Shard.record_activity/2` (last-seen), and the edge-local hook WAL consumer for durable `.background` hooks (03 §10.1). Batcher → `Ket.CH.insert_rowbinary/3` → WAL checkpoint. Batches whose events have no sync hook skip the hook step entirely; P1/P2 (§11) are measured that way.

**Flag evaluation** (`POST /f/v1/evaluate`): edge → key auth → env snapshot from ETS (compiled rules) → user context: request body props + `Ket.Shard.user_profile(env, user)` (cached; CH on miss, async-fill, fall back to request props if > 5 ms) → evaluate → optional sync hooks (`flags.evaluate`) with deadline → response; exposure event appended to WAL.

**AI proxy** (`POST /ai/v1/chat/completions`, `/ai/v1/messages`): `KetWeb.PathDispatch` → `KetWeb.AI.Router` on an `ai` node → secret or virtual key auth → budget check (ETS counters) → `ai.onRequest.initialPickModel` sync hook (deadline 50 ms default, 400 ms when the script declares `ai:["decide"]`; fail-open to requested model) → provider adapter → stream chunks to client as they arrive (Finch/Mint, no buffering) → usage parsed incrementally → `$ai_request` row to batcher. `ai.conversation.newMessage` is **sync** (awaited, may pull data; OD-05); `ai.conversation.newMessage.background` is the non-blocking variant. Placement of the awaited call in the request is owned by 04.

**Script invoke**: caller → `Ket.Scripts.invoke(hook_ref, ctx, opts)` → pick workerd process (least-loaded among healthy; with the default single process, that process) → HTTP over UDS `POST /invoke` → host worker → `LOADER.get(version_key, loadFn)` → script handler → bridge calls back to Elixir (`POST /bridge/v1/<op>` over UDS) → result → Elixir applies returned effects.

**Mutation via dashboard / API / MCP / agent**: request → `Ket.Ops.run(op, actor, input)` → authz → context function in an app-DB transaction (+ `Ket.Audit.record`, + `environments.config_version += 1` when config changes) → commit → `Phoenix.PubSub.broadcast("cfg:" <> env_id, {:cfg_changed, kind, version})` → every node reloads that env snapshot.

Open questions — none. Answered: ingest and the AI proxy share one hostname, routed by path (OD-86).

Risks
- Long-lived AI streams and short ingest requests share a listener on single-node installs. Mitigation: the AI router keeps its own concurrent-stream cap (04) and ingest its own in-flight bound (`KET_INGEST_MAX_INFLIGHT`), so neither can starve the other; in Helm the Ingress sends the two prefixes to different pods.
- One release with many roles means a bug in a rarely used subtree can still affect boot of all nodes. Mitigation: each role subtree is its own `Supervisor` with `max_restarts` isolation and a boot smoke test per role in CI.

---

## 3. Repository layout, build, CI

### 3.1 Monorepo layout

```
ket/
├─ README.md
├─ LICENSE                      # AGPL-3.0 (OD-01)
├─ llms.txt                     # index of docs/ for LLMs (R-4); also served at /llms.txt
├─ mise.toml                    # pins erlang, elixir, node, pnpm, rust, workerd, clickhouse (dev)
├─ justfile                     # task entrypoints: just dev | test | bench | lint | release
├─ pnpm-workspace.yaml
├─ turbo.json
├─ assets/icon.png
├─ server/                      # THE Elixir app (:ket). mix project root.
│  ├─ mix.exs
│  ├─ config/{config,dev,test,prod,runtime}.exs
│  ├─ lib/ket/                  # domain contexts (Ket.*), see §3.2
│  ├─ lib/ket_web/              # transport: endpoints, routers, controllers, channels, plugs
│  ├─ priv/repo/migrations/     # app DB, adapter-neutral (§5.3)
│  ├─ priv/ch/migrations/       # ClickHouse SQL migrations (§6.4)
│  ├─ priv/runtime/             # workerd host bundle + capnp templates (copied from runtime/ at build)
│  ├─ priv/docs/                # copy of docs/ (except docs/plan) baked into the image for /docs, /llms.txt, docs MCP
│  ├─ native/ket_wire/          # Rust NIF (rustler): KPK row decoder (OD-34), cargo-fuzz targets
│  ├─ native/ket_native/        # Rust NIF (rustler): numeric kernels and measured-hot offloads (R-17, §11.4)
│  ├─ test/                     # ExUnit; test/support/{fixtures,ch_case,repo_case}.ex
│  └─ bench/                    # Benchee scripts, one per hot path (§11.3)
├─ runtime/                     # workerd side (TypeScript)
│  ├─ host/                     # trusted host worker: invoke router, LOADER usage, bridge client
│  ├─ script-api/               # implementation of the script globals (ai, events, crash, utils, ...)
│  ├─ capnp/                    # workerd config templates (EEx-rendered by Elixir)
│  └─ test/                     # vitest + real workerd binary
├─ apps/
│  ├─ web/                      # TanStack Start dashboard (SPA mode, desktop only), coss ui
│  └─ docs/                     # @ket/docs: the docs site, React Router 8 framework mode; renders docs/ (R-50, 30 §4)
├─ packages/
│  ├─ wire/                     # packed format spec + golden test vectors (language-neutral JSON/bin)
│  ├─ sdk-js/                   # TypeScript; @ket/js (browser + node + workers entrypoints)
│  ├─ sdk-react/                # TypeScript; @ket/react (hooks, flag provider, feedback widget)
│  ├─ sdk-python/               # later
│  ├─ sdk-go/                   # v1
│  ├─ sdk-kotlin/               # v1 (mobile; crash + events + flags); Android/Kotlin first (OD-11)
│  ├─ sdk-swift/                # later
│  ├─ sdk-flutter/ sdk-rn/      # later (R-7)
│  ├─ script-types/             # @ket/script-types: .d.ts for the script API (source of truth for hooks)
│  ├─ api-client/               # @ket/api: TS client generated from OpenAPI
│  ├─ ui/                       # shared coss-based components (web dashboard, embeds, feedback widgets)
│  ├─ cli/                      # @ket/cli: login, scripts push/test/deploy, sourcemap upload
│  ├─ grafana-datasource/       # Grafana data source plugin `ket-ket-datasource`: React editors, Go backend with its own Go pin (12 §7.1)
│  ├─ krm/                      # KetResourceMonitor agent: Rust crate `krm` (Cargo, no package.json), proto/krm.proto shared with ket_wire (R-45, 26 §3)
│  └─ cloudflare-tail/          # Cloudflare Tail Worker template forwarding TraceItems to Ket as OTLP/JSON logs (R-47, 28 §19)
├─ deploy/
│  ├─ docker/                   # Dockerfile (multi-stage, builds the Rust NIF), entrypoint; image ghcr.io/<org>/ket; docs.Dockerfile → ghcr.io/<org>/ket-docs (30 §12.3)
│  ├─ compose/                  # docker-compose.yml (single node) + .env.example
│  └─ helm/ket/                 # Helm chart
├─ bench/
│  ├─ k6/                       # load scenarios (ingest, flags, ai-proxy, query)
│  └─ fixtures/                 # pre-encoded KPK payloads, datasets for query benchmarks
└─ docs/                        # ALL docs as markdown, the source the docs site renders (R-4, R-50); versions are release lines on the site (30 §11)
   ├─ README.md                 # home: the six tabs (30 §6.1)
   ├─ get-started/ scripts/ hosting/ admin/ guides/   # hand-written, one folder per site tab (30 §6.2)
   ├─ reference/                # GENERATED markdown: api/<tag>/<op>.md (from OpenAPI), mcp/, scripts/, hooks, webhook events, env vars, errors; data/*.json for the site
   ├─ performance.md            # budget table with measured values per release (§11.3)
   └─ plan/                     # these plan files (not baked into the image)
```

Why one Mix app (D1) instead of an umbrella: an umbrella buys separate compile units and dependency isolation, but every subsystem here shares the tenancy, repo, cache, and Ops layers, so umbrella apps would all depend on a `core` app anyway and in-umbrella deps become a maintenance tax (config split, cyclic-dep workarounds). We need *deployment* specialization (handled by `KET_ROLES`) and *boundary* enforcement (handled by the `boundary` compiler, which fails the build on forbidden cross-context calls). One app, one release, one Docker image (`ghcr.io/<org>/ket`, OD-83; Docker is the only distribution, OD-85).

Why SPA mode (D12): owner requirement is "server fully made in Elixir". TanStack Start supports SPA/static output; Phoenix serves `apps/web/dist` from `priv/static/app` with immutable hashed assets and the SPA shell `_shell.html` as the fallback for client routes (08 U1). TanStack Start 1.0 is stable as of 2026-10-13 ([blog](https://tanstack.com/blog/tanstack-start-1-0)). Server functions are not used; all data comes from `/api/v1` via `@ket/api` + TanStack Query.

coss ui: installed with the shadcn CLI from the `@coss` registry (`pnpm dlx shadcn@latest init @coss/style`), Base UI primitives, Tailwind v4 ([get started](https://coss.com/ui/docs/get-started)). coss ui has **no chart component** ([components list](https://coss.com/ui)); charts are a dependency decision for the UI plan (candidates: ECharts or uPlot for large series; must render 100k points at 60 fps).

Docs (R-4, R-50, D25): markdown files in `docs/`, read on GitHub, in an editor, in the dashboard help sheet and on the docs site `apps/docs` (30), which renders them and adds search, try-it panels against an in-browser mock, versions and its own docs MCP; there is still no docs domain of Ket's own (OD-75). `mix ket.docs.gen` writes the generated references as markdown into `docs/reference/`: REST from the OpenAPI document (§9.4), the script API from `packages/script-types`, MCP tools from the Ops registry, error codes from `Ket.Error`, config from `Ket.Config`. CI fails when the committed files differ from a fresh generation. The image bakes `docs/` (without `docs/plan`) into `priv/docs`; every install serves it raw at `/docs/<path>.md` and `/llms.txt`, and the docs MCP (`ket://docs/<path>`, OD-71) reads the same files. The docs in an image match that image; the site keeps one version per release line (R-50 supersedes OD-78 for the site), and an instance can refresh its docs to the latest of its own line (30 §14.3).

### 3.2 Elixir namespaces (contexts)

Boundary-enforced top-level contexts. A context exposes only its top module plus explicitly exported modules; everything else is private.

| Module | Responsibility |
|---|---|
| `Ket.Config` | Boot config parse/validate (`NimbleOptions`), role set, redacted dump |
| `Ket.Repo` | App DB facade (§5) |
| `Ket.CH` | ClickHouse pools, insert, query, migrator (§6) |
| `Ket.Storage` | Object storage facade (§7.5) |
| `Ket.Cache` | ETS snapshot tables, invalidation, `Cachex` LRUs |
| `Ket.Cluster` | libcluster topology, role registry (`:pg` groups), `call/4` helper; the Railway strategy `Ket.Cluster.Railway` (27 §12) |
| `Ket.Shard` | Hash ring, owner processes for user-keyed state |
| `Ket.ID` | ID generation/encoding (§4.2) |
| `Ket.Tenancy` | Orgs, projects, environments, clients |
| `Ket.Accounts` | Members, sessions, auth methods, invitations |
| `Ket.Keys` | API keys / tokens, hashing, lookup |
| `Ket.Vault` | Envelope encryption, keyring + KMS/Vault backends (§13) |
| `Ket.Authz` | Roles, permissions, `can?/3` |
| `Ket.Audit` | Audit entries |
| `Ket.Ops` | Operation registry (§9) |
| `Ket.Wire` | Packed format codec; row decoding in the `ket_wire` Rust NIF (OD-34), framing/decompression in Elixir |
| `Ket.Ingest` | Edge pipeline: rate limit, enrich, WAL, batchers |
| `Ket.Events` | Event definitions, property schema registry |
| `Ket.Users` | End-user profiles, identity graph, devices, groups |
| `Ket.UserKV` | User Store (OD-18): script- and API-writable per-user KV |
| `Ket.Computed` | Computed values store + read API |
| `Ket.Query` | Query language compiler + executor |
| `Ket.Insights` / `Ket.Cohorts` | Saved insights, dashboards, cohorts |
| `Ket.Crashes` | Crash ingest, grouping, symbolication, releases |
| `Ket.Feedback` | Feedback, surveys |
| `Ket.Flags` / `Ket.Experiments` | Flags, rules compiler, evaluation; experiments, stats |
| `Ket.AI` | `Ket.AI.Proxy`, `.Router`, `.Providers.*`, `.Observe`, `.Budgets`, `.Prompts`, `.Satisfaction`, `.Cache`, `.Guardrails` |
| `Ket.Scripts` | Control plane (scripts, versions, deployments), `Ket.Scripts.Runtime` (workerd supervision), `Ket.Scripts.Bridge`, `Ket.Scripts.Dispatch` |
| `Ket.Connectors` | Customer app DB connections |
| `Ket.Pipelines` | Webhooks, destinations, exports, imports |
| `Ket.Messaging` | Channels, templates, journeys |
| `Ket.Alerts` | Insight alerts, subscriptions; channel senders, ops alert rules and incidents (12 §4, R-30) |
| `Ket.Integrations` | Integrations with other tools: kinds catalog, installs, inbound endpoints, imports, health (12 §2, R-30) |
| `Ket.Actions` | Actions: definitions, structural and SQL matchers, ingest tagging, coverage and backfill (23 Part A, R-42) |
| `Ket.Warehouse` | ELT: synced warehouse, database, file and SaaS tables, schedules, drift, the pipelines catalog (23 Part D, R-42) |
| `Ket.Endpoints` | Named SQL/KetQL endpoints: versions, calls under `/ep/v1`, cache, rate limits, materialization, monitoring (23 Part E, R-42) |
| `Ket.Proxy` | Trusted proxies, CDN presets and range refresh, client IP and CDN geo resolution for the public listener (12 §3, R-30) |
| `Ket.Otel` | OTLP receiver, storage and per-env OTLP export (12 §6, R-30) |
| `Ket.Krm` | KRM monitors, profiles, config versions and live push, monitor tokens and enrollment, agent API, ingest and rollups, the self-monitor (`Ket.Krm.Local`, `Ket.Krm.SelfReport`), downloads (26, R-45) |
| `Ket.Live` | Live metric subscriptions and cluster fan-out for streaming boards and the SSE stream (26 §16) |
| `Ket.Railway` | Railway detection (`Ket.Railway.Env`), the `railway` integration kind, GraphQL client and budget, the metrics poller and replica monitors, edge enrichment (`edge_http_logs`, edge spans), region roles, scale changes and autoscaling (27, R-46) |
| `Ket.Cloudflare` | Cloudflare API client and token checks, the `cloudflare` integration kind, OTLP destination bindings and their attribute mapping (`Ket.Cloudflare.Otel`), API-mode writes (destinations, worker settings, Logpush jobs), Logpush dataset mappers, ray-id correlation, the GraphQL metrics poller and worker monitors (28, R-47) |
| `Ket.Forges` | REST clients, auth (GitHub App tokens, forge tokens), webhook verification and rate limits for GitHub, GitLab, Bitbucket, Gitea and Forgejo; used by integrations, git and crashes (14 §4, R-32) |
| `Ket.Compliance` | Consent, DSR (delete/export), retention policies |
| `Ket.Agent` | Dashboard agent runs |
| `Ket.Behavior` | Behavior spaces and user behavior vectors (02 §9.6) |
| `Ket.Policies` | Behavior policies: deltas, scorers, assignment, `policy` rule data (05 §8.6) |
| `Ket.Git` | Git object store, refs, smart-HTTP protocol, ref-update pipeline, linked remotes (03 §21) |
| `Ket.Native` | `ket_native` NIF wrappers; called only from owning contexts (§11.4) |
| `Ket.MCP` | MCP server (transport + tool mapping to Ops; docs-only profile) |
| `Ket.Docs` | Bundled docs (BM25 search, read, sections, `llms.txt`), the active local tree (`Ket.Docs.Store`: bundled or a refreshed `docs_bundles` row), the remote docs MCP client (`Ket.Docs.Remote`), refresh jobs (07 §7, 30 §14) |
| `KetWeb.PathDispatch` | First plug on the public listener: routes by path prefix to edge, AI or endpoint (§2.3) |
| `KetWeb.Edge` | Edge router (ingest, flags, computed, OFREP) |
| `KetWeb.AI` | AI proxy router (`/ai/v1`, `/ai/v1beta`) |
| `KetWeb.Endpoint` | Dashboard, `/api/v1`, `/mcp`, `/socket`, `/oauth`, `/docs`, `/llms.txt` |
| `KetWeb.Bridge` | UDS listener for workerd → Elixir calls |
| `KetWeb.Docs` | `/docs` and `/docs/*`: raw markdown and `llms.txt` from the active local tree, or a stream to the docs container (`KET_DOCS_UPSTREAM`, 30 §13) |
| `KetWeb.Git` | Git smart HTTP (`/<org>/<project>.git/…`), routed by `KetWeb.PathDispatch` (03 §21.5) |
| `KetWeb.Krm` | KRM agent API `/krm/v1/*` (hello, config long poll, ingest, status, downloads), routed by `KetWeb.PathDispatch` on the `api` role and also served on the local UDS listener `KET_KRM_SOCKET` (26 §9.3, §10.1) |
| `KetWeb.Logpush` | Cloudflare Logpush HTTP destination `/logpush/v1/<dataset>` (validation upload, gzip NDJSON streamed into the WAL), routed by `KetWeb.PathDispatch` on the `edge` role (28 §10) |
| `KetWeb.Admin` | `/metrics`, `/_health/*` on admin port |

Oban workers live inside their owning context: `Ket.Crashes.Jobs.Symbolicate`, `Ket.Pipelines.Jobs.DeliverWebhook`.

### 3.3 Toolchain (pin exact versions in `mise.toml` at kickoff)

- Erlang/OTP 29, Elixir 1.20.x (1.20 requires OTP 27+, supports 29; [release](https://elixir-lang.org/blog/2026/06/03/elixir-v1-20-0-released)). Build with `ERL_FLAGS="+JPperf true"` available for perf profiling.
- Phoenix 1.8.x, Bandit (HTTP server), Finch (HTTP client pools), Oban 2.24.x ([docs](https://oban.hexdocs.pm/Oban.Engines.Lite.html)), `ch` 0.9.x, `ecto_libsql` 0.9.x, `postgrex`, `libcluster`, `cachex`, `muontrap`, `open_api_spex`, `boundary`, `nimble_options`, `telemetry` + `opentelemetry_*`, `logger_json`, `argon2_elixir`.
- Node 24 LTS, pnpm 10, Turborepo, Vite (via TanStack Start), Vitest, Playwright, Biome (lint+format for TS).
- workerd: npm `workerd` package, version is a date ([README](https://github.com/cloudflare/workerd)); pinned and vendored into the Docker image.
- Compression: OTP 28+ ships a `zstd` module in stdlib ([docs](https://www.erlang.org/doc/apps/stdlib/zstd.html)); use it for frame decompression. Note: no dictionary *creation* API in OTP — dictionaries for the packed format are trained offline with the `zstd` CLI.
- Rust stable (pinned in `mise.toml`) + `rustler` for `ket_wire` (OD-34) and `ket_native` (§11.4). The NIF is compiled in the Docker build stage; no precompiled-binary download path is needed because Docker is the only distribution (OD-85). Batches whose decode can exceed 1 ms run on a dirty CPU scheduler.

### 3.4 CI (GitHub Actions)

| Job | Trigger | Content | Gate |
|---|---|---|---|
| `elixir-lint` | PR | `mix format --check-formatted`, `mix compile --warnings-as-errors` (incl. boundary), `credo --strict`, `sobelow`, `mix deps.audit` | fail on any |
| `elixir-test` | PR | matrix `{app_db: postgres17, libsql_local, turso_remote*}` on ClickHouse LTS only (owner, 2026-11-21); `*` turso_remote nightly only | fail on any |
| `js` | PR | `turbo run lint typecheck test build` (affected only) | fail on any |
| `runtime` | PR touching `runtime/**` or `Ket.Scripts.*` | vitest with real workerd, bridge contract tests against a booted Elixir node | fail |
| `native` | PR touching `server/native/**` | per crate (`ket_wire`, `ket_native`): `cargo fmt --check`, `clippy -D warnings`, `cargo test`, `cargo audit`, `cargo deny` (licenses), `cargo-fuzz` 5 min per target (nightly: 1 h); `ket_native` kernels also run the differential tests against their Elixir oracles (§11.4) | fail on any; any fuzz crash fails |
| `git-interop` | PR touching `Ket.Git.*`, `KetWeb.Git` | real `git` (≥ 2.26, CI-only dependency) clones, fetches and pushes against a booted node: protocol v2 fetch, receive-pack with `report-status`, `side-band-64k`, `atomic`, `push-options`; pack fuzz target 5 min (03 §21) | fail |
| `wire-conformance` | PR touching `packages/wire`, `server/native/**` or any SDK | every SDK encodes/decodes golden vectors; the NIF decoder round-trips them | fail |
| `openapi` | PR | regenerate OpenAPI, `oasdiff breaking` vs `main` | fail on breaking unless label `api-break-approved` |
| `docs` | PR | `mix ket.docs.gen` + `git diff --exit-code docs/reference` (generated markdown is current), relative-link check over `docs/**/*.md` and `llms.txt` | fail |
| `docs-site` | PR touching `docs/**`, `apps/docs/**`, `packages/script-types/**`, `packages/setup-cli/src/**`, `server/priv/openapi/**`, `runtime/script-api/**` | `apps/docs` typecheck, lint, tests, build; links, snippets, mock coverage over every Op, reference coverage, size budgets, MCP conformance; target outputs only when adapters change (30 §16) | fail |
| `plan-types` | PR touching `docs/**`, `packages/script-types/**` | extract every ```` ```ts ```` block from `docs/**/*.md` (except ```` ```ts nocheck ````), `tsc --strict --noEmit` against `@ket/script-types` + fixture `env.d.ts` (03 §7) | fail |
| `plan-registry` | PR touching `docs/plan/**` | id prefixes and `KET_*` env vars used in plans must be registered in 01 §4.2 / §10.4; hook ids must exist in `hooks.json` | fail |
| `ch-row-policy` | PR touching `priv/ch/migrations/**` | every `ket.*` table has a `ket_sql_env` row policy or `-- ket:sql_exposed: false`; every table has a `-- ket:dsr` header (06 §5.6.2) | fail |
| `owner-examples` | PR touching `runtime/**`, `Ket.Scripts.*`, `Ket.AI.*`, `packages/script-types/**` | the four owner examples (03 §8) run in real workerd against mocks and must produce the documented routing/KV/HTTP results | fail |
| `e2e` | PR (label) + nightly | compose stack, Playwright dashboard flows, SDK→query round trip | fail |
| `bench-micro` | PR touching hot paths (CODEOWNERS label `perf`) + nightly | Benchee on dedicated runner, compare to `main` baseline | > 10 % median regression fails |
| `bench-load` | nightly + release | k6 against compose on the reference runner (4 vCPU / 8 GB / NVMe, OD-39) | §11 budget table thresholds |
| `image` | main + tags | multi-arch Docker build, Trivy scan, SBOM, push to `ghcr.io/<org>/ket` (OD-83) | critical CVE fails |
| `parity` | PR | every Op has `:rest` exposure; every dashboard API call and every bridge op maps to an Op (R-3, §9.3) | fail |
| `helm` | PR touching `deploy/helm` | `helm lint`, kind cluster install + smoke | fail |

Owner ruling (2026-11-21): every workflow runs on manual dispatch only (`gh workflow run <name>` or the Actions tab); the Trigger column above describes intent, not automatic runs. A manual run on the default branch or a `v*` tag pushes the image.

Benchmark runners MUST be dedicated (self-hosted, fixed instance type, no noisy neighbors); shared GitHub runners are too noisy for 10 % gates.

Open questions — none. Answered: Android (Kotlin) native SDK first, then iOS (OD-11); license AGPL-3.0 (OD-01). AGPL accepts every dependency license in use (MIT, Apache-2.0, BSD, LGPL, MPL).

Risks
- `boundary` last released 0.10.4 (2024) ([hex](https://hex.pm/packages/boundary)); if it breaks on Elixir 1.20 the fallback is a custom `mix ket.xref_check` built on `mix xref graph --format json`.

---

## 4. Tenancy, IDs, keys, auth, RBAC

### 4.1 Tenancy model

```
Install (one owner, self-hosted; not an entity)
 └─ Org (members, SSO)                                          org_
     └─ Project (one product; shared definitions)               prj_
         ├─ Client (named app surface: web, ios, server, ...)   cli_
         └─ Environment (production | staging | development | custom)  env_
              └─ all data: events, users, crashes, flags state, scripts deployments, KV, computed, AI logs
```

Rules:
- **One install, one owner, trusted members** (R-1). Orgs organize projects and members inside one self-hosted install; they are not billing or isolation boundaries between mutually untrusted customers. There is no level above org (OD-87); a member may belong to many orgs.
- **Environment is the data isolation unit.** Every analytics row, user, KV entry, deployment, and AI log carries `env_id`. This is what keeps staging and production apart and what RBAC grants are checked against. No query crosses environments except explicit "compare environments" admin ops and the identity link below.
- **Identity link (opt-in, OD-31).** An environment MAY be linked **read-only** to another environment of the same project (`environments.identity_link_env_id`), e.g. staging reading production users. The linked env's flag eval, scripts (`ctx.user`) and insights can read the source env's user profiles, User Store values and identity graph; every write (identify, KV set, overrides) stays in the linking env. Off by default; setting it requires the `project_admin` role and is audit-logged.
- **Definitions live at project level, state at environment level.** A flag *definition* (key, variants, description) is per project; its *rules/rollout/enabled* state is per environment. Same for scripts (source per project; deployment per environment), configs (key per project; value per environment), model aliases (alias per project; mapping per environment).
- **Client** is the spec's `ctx.clients("server")`: a project-level named source. Each SDK key MAY be bound to one client; events carry `client_id`. Clients exist so hooks can branch on origin and crashes can be grouped per app.
- **Members** belong to orgs via memberships; project access is via org role or project-level role grant.
- **End users** ("users" in the product and script API) belong to an environment and are never members.

### 4.2 ID scheme

- Internal: UUIDv7 (RFC 9562), generated by `Ket.ID.generate/1` on the server, or client-side by SDKs for events (so retries dedupe).
- **UUIDv8 exceptions (deterministic, name-based; RFC 9562 §5.8)** — the only entities allowed to deviate:

| Prefix | Derivation | Why |
|---|---|---|
| `usr` | `SHA-256("ket:usr:v1" ‖ env_id ‖ kind ‖ distinct_id)[0..15]`, version 8 (02 §8.1) | every edge node, the AI proxy, flags and scripts compute a user's id with zero lookups at 200k ev/s |
| `iss` | `SHA-256("ket:iss:v1" ‖ env_id ‖ fingerprint)[0..15]`, version 8 (06 §2.6) | every node groups a crash into its issue without a shard round trip; concurrent first occurrences converge on one id |

  Both are not time-ordered; tables keyed by them must not assume UUIDv7 locality (use `ts` in sort keys).
- Storage: 16-byte binary. Postgres `uuid`; SQLite `BLOB` (16); ClickHouse `UUID`.
- External: `<prefix>_<suffix>` where suffix is the 128-bit value in lowercase Crockford base32, 26 chars (TypeID v0.3 compatible: prefix `[a-z]{2,8}`, separator `_`). Example: `prj_01jdc3v6p8fq2t9x7n4k5m3w2a`.
- Ecto type `Ket.ID.Type` (parameterized by prefix) casts both forms, dumps binary, loads to prefixed string. Elixir code passes prefixed strings everywhere; only the repo/CH layers see binaries.
- Customer-supplied identifiers are **not** Ket IDs: `app_user_id` (customer's user id, spec `ctx.user.appId`), `anonymous_id`, `distinct_id` alias. Max 200 bytes UTF-8.
- Unknown-prefix or wrong-prefix IDs in API input → `400 invalid_id`.

Registered prefixes (all plan files MUST use these; add new ones here):

| Prefix | Entity | Prefix | Entity |
|---|---|---|---|
| `org` | org | `flg` | flag |
| `prj` | project | `exp` | experiment |
| `env` | environment | `coh` | cohort |
| `cli` | client | `ins` | insight |
| `mem` | member | `dsh` | dashboard |
| `usr` | end user (Ket-internal user id) | `scr` | script |
| `dev` | device | `scv` | script version |
| `ses` | session (end-user analytics session) | `dpl` | deployment (script activation) |
| `evt` | event | `inv` | script invocation |
| `crs` | crash occurrence | `job` | durable job (Ket-facing id; Oban id internal) |
| `iss` | issue (grouped crashes) | `cfg` | config var |
| `rel` | release | `sec` | secret |
| `art` | debug artifact (source map, dSYM, mapping) | `cnn` | connector |
| `att` | attachment | `cmp` | computed value definition |
| `fbk` | feedback | `kvk` | (reserved) user KV key namespace |
| `srv` | survey | `whk` | webhook / destination |
| `air` | AI request | `jrn` | journey |
| `cnv` | AI conversation | `tpl` | message template |
| `msg` | AI conversation message | `dlv` | message delivery |
| `mdl` | model alias | `alr` | alert |
| `prv` | AI provider (registry entry) | `agr` | agent run |
| `vk` | AI virtual key | `aud` | audit entry |
| `key` | API key / token record | `exr` | export job |
| `dsr` | data subject request | `prm` | prompt (managed) |
| `fcl` | feedback cluster (06) | `pmv` | prompt version (04) |
| `rtr` | AI routing rule (04) | `bdg` | AI budget (04) |
| `grd` | AI guardrail (04) | `stm` | satisfaction model (04) |
| `dst` | eval dataset (04) | `evl` | evaluator (04) |
| `evr` | eval run (04) | `fsc` | flag scheduled change (05) |
| `pst` | AI request preset (04 §25.1) | | |
| `frp` | flag rollout plan (05) | `met` | experiment metric (05) |
| `lyr` | experiment layer (05) | `chn` | messaging channel (05) |
| `sub` | subscription preference (05) | `enr` | journey enrollment (05) |
| `iam` | in-app message (05) | `ofr` | offer (05) |
| `rfp` | referral program (05) | `ref` | referral (05) |
| `lnk` | tracked link (05) | `asy` | audience sync (05) |
| `sdn` | sync destination: a connected CRM or webhook (05 §2.3, R-28) | | |
| `prp` | action proposal (07) | `amm` | agent memory (07) |
| `oac` | OAuth client (07) | `fnd` | finding / anomaly (07) |
| `dig` | digest (07) | `aut` | OAuth authorization / grant (07) |
| `res` | agent result ref (07) | `sso` | SSO connection (08) |
| `dom` | verified domain (08) | `tea` | team (08) |
| `wdl` | webhook delivery = `webhook-id` (08) | `rev` | revenue event source (v1, `Ket.Revenue`) |
| `file` | AI file (04 §25.6, Files API) | `batch` | AI batch (04 §25.6, Batch API) |
| `bsp` | behavior space (02 §9.6) | `pol` | behavior policy (05 §8.6) |
| `plm` | policy model (05 §8.6) | `rpt` | scheduled report (02 §10.9) |
| `repo` | git repository, one per project (03 §21) | `rmt` | linked git remote (03 §21.6) |
| `dpr` | deploy request: a deploy waiting for env approval (03 §21.4) | `sqh` | SQL editor query history entry (02 §10.7) |
| `apr` | approval request: an Op waiting for a second member on a protected env (05 §5.3) | `mss` | member (dashboard) session, `member_sessions` (§4.4) |
| `rtl` | AI rate limit (04 §10.3, added by #82) | `rpr` | report run: one frozen run of a scheduled report (02 §10.9, added #157) |
| `dsi` | eval dataset item (04 §15.3, added #168) | `evo` | online eval: sampled live-traffic scoring (04 §15.3, added #168) |
| `aup` | debug artifact upload (06 §2.5.4, added #86) | `pif` | PII finding sample: the PII review queue (06 §5.4.2, added #93) |
| `asi` | audit sink: webhook, syslog or S3 stream of the audit log (06 §5.9, added #96) | `shl` | public link or embed of a dashboard/insight (08 §2.14, added #105) |
| `int` | integration install (12 §2.2, R-30) | `isr` | integration run: sync, backfill, health or test (12 §2.2) |
| `inc` | alert incident: ops rules, crash rules and external alert sources (12 §4.2) | `req` | request: the id of every public request, returned as `ket-request-id` (13 §12, R-31) |
| `bkp` | backup: one backup file and its catalog row (13 §7.1) | `bpl` | backup plan: scope, destination, schedule, retention (13 §7.1) |
| `rst` | restore run (13 §7.1) | `fpr` | forge pull/merge request opened or tracked by Ket for a project repo (14 §7.5, R-32) |
| `dsf` | data request form (14 §14, R-32) | `dss` | data request form submission (14 §14) |
| `ssc` | script schedule: a code or dashboard cron row of `script_schedules` (18 §12, R-37) | `uik` | UI Kit item: one `ui/<kind>/<name>` directory or React email of the project repo (19 §4.3, R-38) |
| `uiv` | UI Kit version: one compile of an item tree (19 §4.3) | `uip` | UI Kit preview link token (19 §13.6) |
| `bcr` | broadcast run: one occurrence of a broadcast with its audience snapshot, variants and winner (22 §3, R-41) | `aul` | audience list: a CSV upload or URL list of recipients (22 §4.2) |
| `ads` | ad spend source: an ad platform install, upload, sheet URL or script (22 §9.1) | `acm` | ad campaign map: spend selector to touchpoint selector (22 §10.2) |
| `lgt` | legal template (22 §12) | `lgp` | legal party: a counterparty of legal documents (22 §12) |
| `lgd` | legal document (22 §12) | `ldv` | legal document version: frozen render, PDF and hash (22 §12) |
| `lge` | legal envelope: one signing request (22 §14) | `lgs` | legal signer of an envelope (22 §14) |
| `lrp` | legal request page (22 §16) | `lrq` | legal request from a request page (22 §16) |
| `sps` | sub-processor change notice subscriber (22 §13.2) | `ann` | chart annotation (22 §19) |
| `fwr` | forward rule: one OTel forwarding or peer push rule of a destination (21 §5.2, R-40) | `pdm` | product metric definition exported as Prometheus/OTLP metrics (21 §5.4) |
| `ksh` | Ket share: what another Ket instance may read, call and push (21 §8.1) | `kpr` | Ket pairing request approved by code (21 §8.3) |
| `kbl` | knowledge library (25 §3, R-44) | `kbs` | knowledge source: crawl, files, text, git, tickets, help center, script (25 §4) |
| `kbd` | knowledge document (25 §3) | `kbc` | knowledge chunk, a row of `knowledge_chunks` in the analytics backend (25 §6.1) |
| `kbq` | knowledge query: one retrieval logged in `knowledge_queries` (25 §9.1) | `tkt` | support ticket; feedback is one ticket type (25 §10) |
| `tkm` | ticket message: reply, internal note, requester message or system event (25 §11) | `ctc` | support contact: a requester that is not an identified user (25 §10.3) |
| `spc` | support channel: one intake (widget, email, chat app) (25 §12) | `cnr` | canned reply or macro (25 §11) |
| `sla` | SLA policy (25 §13.2) | `bhr` | business hours calendar (25 §13.1) |
| `srr` | support routing rule (25 §13.3) | `hlp` | help center (25 §15) |
| `hcc` | help center collection (25 §15) | `hca` | help center article (25 §15) |
| `aic` | AI cluster: a topic of AI traffic, MCP intents or knowledge gaps (25 §17.4) | `acr` | AI clustering run (25 §17.4) |
| `mcs` | monitored or hosted MCP server of the customer (25 §18) | | |
| `krm` | KRM monitor: one named resource monitor agent (26 §9.1, R-45) | `krp` | KRM config profile (26 §5.2) |
| `krv` | KRM config version: one resolved config pushed to a monitor (26 §5.2) | `gfd` | Grafana dashboard generated and synced by Ket (26 §17.3) |
| `rsc` | Railway scale change: one replica layout change of a Railway service, manual or autoscale (27 §14.1, R-46) | `cfd` | Cloudflare OTLP destination binding: one destination Ket serves, with its bound key (28 §6, R-47) |
| `cfj` | Cloudflare Logpush job binding: one Logpush job delivering to Ket, with its bound key (28 §12) | `dcb` | docs bundle: one downloaded docs markdown tree of the server's release line (30 §14.3, R-50) |
| `cfw` | Cloudflare worker export: a Worker whose export to Ket was turned on through the API, with the settings it had before (28 §8.4, R-47) | | |
| `act` | action: a named event or element matcher (23 §3.1, R-42) | `tfm` | transformation step of an env's ingest pipeline (23 §4.1) |
| `dsn` | event destination: real-time template or script destination (23 §5.1) | `dlq` | destination dead letter (23 §5.2) |
| `drp` | destination replay run (23 §5.2) | `wst` | warehouse synced table (23 §6.1) |
| `ept` | endpoint: a named SQL/KetQL query behind `/ep/v1` (23 §7.1) | `epv` | endpoint version (23 §7.1) |
| `rpl` | replay recording: one tab or app process of a session (24 §3.1, R-43) | `rcm` | replay comment at a timestamp (24 §7) |
| `wsc` | web script (24 §11.1) | `wsv` | web script version (24 §11.1) |
| `wsp` | web script preview link token (24 §12.4) | `eaf` | early access feature (24 §15) |
| `ald` | alert delivery: one notification of an incident through one route, sent, failed, suppressed or deferred (12 §4.4, added #232) | `als` | alert settings: default routes and quiet hours of an org, project or env (12 §4.4, added #232) |
| `fsr` | forge source: a project's release or debug artifact source on a forge repository (14 §5–§6, R-32, added #266) | `gsr` | git source: a project whose primary repository is on a forge (14 §7, R-32, added #268) |
| `gfw` | forge write: a commit Ket sends to the primary forge repository (14 §7.3, added #268) | `gmg` | git migration: a move of a project's repository between Ket and a forge (14 §7.6, added #270) |

CI lint `plan-registry` (§3.4) greps `docs/plan/*.md` for `` `[a-z]{2,4}_` `` id prefixes in code spans and `KET_[A-Z_]+` env vars and fails when one is not registered in this file.

### 4.3 API key and token types

Format: `ket_<kind>_<30 random base62><6 base62 CRC32 of the preceding part>`. The checksum allows SDKs, the CLI, and secret scanners to reject typos offline without a DB hit. Stored as `SHA-256(token)` (32 bytes) + first 12 chars as `display_prefix`. High-entropy tokens do not need a slow hash. Lookup: ETS `keys_by_hash` → `%Ket.Keys.Key{}`; miss → app DB → ETS (negative-cache misses for 30 s to blunt key-guessing load).

| Kind | Prefix | Scope | Secret? | Used by | Can do |
|---|---|---|---|---|---|
| Public ingest key | `ket_pk_` | one environment (+ optional client) | No (shipped in apps) | browser/mobile SDKs | ingest, flag eval (client-safe flags only), computed values marked `public`, feedback submit, surveys fetch. Identity claims are **unverified** unless accompanied by a Ket user token (§4.7) |
| Secret server key | `ket_sk_` | one environment (its project for project-scoped Ops) ∩ optional `scopes` | Yes | server SDKs, backends | everything `pk` can + trusted overrides (timestamps, identify any user), flag rule download for local eval, User Store r/w, computed r/w, AI proxy, and **every Op of its environment and project on `/api/v1`** (the app API, R-3: anything a script or the dashboard can do). Org-level Ops (members, SSO, instance) need a member token. Actor kind `:api_key`. |
| AI virtual key **[added]** | `ket_vk_` | one environment + model allowlist + budget | Yes | app backends, or client-side AI with per-user caps | AI proxy only |
| Personal access token | `ket_pat_` | member; optional grants (§4.5); expiry required (max 1 y) | Yes | CLI, scripts, CI, MCP clients, `git` | management API as the member, ∩ grants |
| Service account token **[added]** | `ket_sat_` | org-owned bot identity; authority = its grants only (§4.5), capped by the creator's permissions at issue; expiry optional (R-19) | Yes | CI deploys (`ket scripts deploy`, `git push`), MCP clients | management API per its grants |
| Ket share key **[added, R-40]** | `ket_shr_` | one share (`ksh_`): projects/envs, data kinds, row filters, mode, Op patterns, push, expiry (21 §8) | Yes | another Ket instance | exactly what the share allows: peering endpoints and Ops, pushed events and OTLP, query APIs |
| KRM monitor token **[added, R-45]** | `ket_krm_` | one KRM monitor (`krm_`), scopes ⊂ `ingest`, `logs`, `config`, `otlp`; or an enrollment key (scope `enroll`, name pattern, max uses, expiry) (26 §9.2) | Yes | the KRM agent | the agent API of its monitor only (`/krm/v1/*`, KRM resources on the OTLP receiver); an enrollment key only creates a monitor and mints its token; never reads data |
| MCP access token | `ket_mcp_` | OAuth 2.1 access token (1 h), scopes ∩ member perms; `api_keys.oauth_grant_id` links it to its grant (07 §4.10) | Yes | MCP clients | Ops as MCP tools, ∩ scopes |
| MCP refresh token | `ket_mcr_` | OAuth refresh token (30 d, rotated on use) | Yes | MCP clients | mint `ket_mcp_` only |
| Ket user token | (JWS, not a `ket_` string) | one end user of one env, ≤ 7 d | No (per-user, short-lived) | client SDKs | prove `app_user_id` on pk traffic (§4.7) |
| Agent run token | `ket_agt_` | minted per agent run, TTL = run length (max 2 h), scopes ∩ invoking member perms | internal | `Ket.Agent` | Ops, with confirmation gates (§9.3) |
| Bridge capability | (opaque, not a `ket_` string) | one script invocation | internal | workerd → bridge | only the bridge ops granted to that hook |

Fine-grained keys (R-19): `pat`, `sat` and `sk` rows carry key-level restrictions checked in `Ket.Keys.authenticate/2` (which receives the peer IP, resolved with the `KET_INGEST_TRUSTED_PROXIES` rules): `ip_allow` (CIDR list, empty = any), `surfaces` (subset of `rest`, `mcp`, `git`; `pk`/`vk` ignore it), `expires_at` (`sat`: optional; the dashboard suggests 90 d; an admin may create a non-expiring key). Rotation (`keys.rotate {key_id, grace_s = 86400}`) issues a new token with the same grants and `family_id` and sets the old row's `expires_at = min(expires_at, now + grace)`; audit identity is the family. On `/mcp`, `sat`/`pat` are accepted when `surfaces` contains `mcp` and a grant covers `mcp:connect` (07 §4.10); such a session confirms like an `:mcp` actor. Git (03 §21.5) takes HTTP Basic with a `pat` or `sat` token as password when `surfaces` contains `git`.

As built (Milestone B, #145): `Ket.Keys.authenticate(token, surface, ip)`; the restrictions apply to `pat`, `sat` and `sk` only, and an unknown peer IP (nil) fails a non-empty allowlist. **Added:** a fourth surface `sdk` (the edge endpoints `/i`, `/f`, `/c`, OFREP and crash envelopes, `Ket.Keys.authenticate_public/2`); migration `20261129200000_add_api_key_grants` adds it to existing `sk` rows so they keep working there, and new keys default to all four. The migration also adds `grants`, `ip_allow`, `family_id`, `rotated_from`, `description`, `last_used_ip` (flushed with `last_used_at`), an `updated_at` that `keys.update`/`keys.rotate` set (part of the cache's anti-entropy fingerprint), and `audit_entries.key_id`/`via`. A rotated key's actor id is its `family_id`. Ops `keys.list/get/create/update/revoke/rotate/check` (07 §3.10) are org-scoped; an `env_id` in the input targets that environment, so a `project_admin` manages its environments' `pk`/`sk` keys; `keys.create`/`keys.rotate` are `rest`-only (the token never reaches a model); `grace_s` ≤ 30 d. On `/mcp` the check is `Ket.Keys.authenticate(token, "mcp", ip)` plus `Ket.Authz.any_grant?(actor, "mcp:connect")`; the `/mcp` transport itself arrives with #108. `keys.usage` comes with #146. **Added (R-40, 21 §5.3.1):** a fifth surface `obs` for the Tempo, Jaeger, Loki, Prometheus and Elasticsearch-compatible query APIs and the product metrics scrape under `/obs/v1/`; new keys default to all five, and the migration adds it to existing `sk` and `sat` rows that hold `analytics:read`. **Added (R-42, 23 §7.3):** a sixth surface `endpoints` for `/ep/v1` endpoint calls; new keys default to all six, and no migration adds it (no existing key holds `endpoints:*`). **Added (R-45, 26 §9.2):** key kind `krm` (`ket_krm_`) with `monitor_id`, KRM scopes and enrollment fields; it ignores `surfaces` (its routes are fixed) and honours `ip_allow`, expiry and rotation. **Added (R-44, 25 §8.5):** the key-level restriction `knowledge_libraries` on `pat`, `sat`, `sk` and `vk` rows (and on OAuth grants) limits knowledge retrieval, the per-library MCP endpoints and `ket_knowledge` to the listed libraries; empty means no restriction. **Added (Milestone H, #411, 21 §8.2):** key kind `shr` (`ket_shr_`) with `share_id`: its cache row carries the share's scope, addresses and expiry instead of grants, the actor kind is `:peer`, `keys.*` neither lists nor changes it (`ket_shares.*` does).

As built (Milestone B, #146): `keys.usage {key_id, since (default 7 d, at most 90 d), op, surface, ip, family = true}` answers `summary` (totals, calls per hour, calls per Op) and `rows` per Op × surface × peer IP (calls, errors, last call; paged, most calls first). Counting: every `Ket.Ops.run/4` call of an actor with a `key_id` (allowed or not) and every git or edge (`sdk`) authentication counts in the node's ETS table `:ket_keys_usage` (`Ket.Keys.count_call/4`, key × hour × op × surface × IP; `pk` keys keep no IP); `Ket.Keys.Cache` adds the counts to `api_key_usage` (migration `20261201090000_create_api_key_usage`, `ON CONFLICT` increments) with its 60 s `last_used_at` flush and drops rows older than 90 days. **Added:** `keys.audit {key_id}` (the audit entries made with the key's rotation family or about it, newest first) and `keys.list member_id` (a member's personal tokens).

**Added (R-47, 28 §6.1):** an `sk` may carry a `binding` (`api_keys.binding`, JSON `{kind, id}`, kinds `cloudflare_destination` and `cloudflare_logpush`): with surfaces `[sdk]` and no grants it then authenticates only on the edge path of its binding (`/otlp/v1/traces` or `/otlp/v1/logs` for a `cfd_` binding of that signal, `/logpush/v1/<dataset>` for a `cfj_`), so a key held by Cloudflare writes one env's telemetry and nothing else. No new key kind.

Key revocation: DB update + PubSub `keys:<hash_prefix>` broadcast; nodes drop the ETS entry. Max propagation p99 1 s (§11). `last_used_at` is accumulated in memory and flushed every 60 s (never a write per request).

### 4.4 Authentication

- Dashboard: email + password (Argon2id), magic link, OAuth (Google, GitHub), TOTP 2FA, WebAuthn passkeys, OIDC SSO — v1. SAML + SCIM — later. Because every member is a trusted admin who can deploy code (R-1), the install owner can require 2FA or SSO for all members (org setting).
- Sessions: server-side `member_sessions` table (token hash, member, ip, ua, expires), cookie `ket_session` (`HttpOnly; Secure; SameSite=Lax`), CSRF double-submit token header `x-ket-csrf` for cookie-authenticated mutations. Session cache in ETS (60 s TTL) so `/api/v1` calls do not hit the DB.
- **As built (Milestone B, #98)**: `Ket.Accounts` (password sign-in only): table `member_sessions` (`mss_` ids; `token_hash` = hex SHA-256 of the 32-byte cookie value, `ip`, `user_agent`, `sudo_at`, `last_seen_at` written at most every 5 min, `expires_at` = sign-in + 14 days; logout and revoke delete the row). Each authenticated request reads the session row (no ETS cache yet, so revocation is immediate). CSRF token = base64url SHA-256 of `"ket-csrf" ‖ cookie value`, returned by `/api/v1/me`, required as `x-ket-csrf` on cookie mutations; bodies must be `application/json`. Login and re-auth are limited like git passwords (10 failures per ip+email, 30 per ip in 5 min, bounded concurrent Argon2 checks; `rate_limited` with `retry-after`); unknown email, wrong password and disabled member all answer `invalid_credentials`. A member with a `totp_secret` is refused (`totp_required`) until 2FA lands (#126). The REST layer (#106) builds the member actor with `Ket.Accounts.authenticate/1` + `actor/3`. Org/project/env slugs reserved by the dashboard URL scheme are rejected (08 §2.5).
- Programmatic: `Authorization: Bearer ket_...`. Edge endpoints additionally accept the public key in the body/query (`api_key`) for `sendBeacon` and `<img>` fallbacks.
- MCP: OAuth 2.1 authorization server built into Ket (authorization code + PKCE, dynamic client registration, protected resource metadata) as the MCP authorization spec requires for remote servers. Decision (D17): in-house `Ket.OAuth` (authorization code + PKCE S256, Client ID Metadata Documents, DCR for compatibility, RFC 9728/8414/8707/9207), designed in 07 §4.10. `boruta` was evaluated and not adopted (3.x beta, CIMD unverified).

### 4.5 RBAC baseline

- RBAC limits what each trusted member may change (and which envs they see); it is not a defense against hostile tenants (R-1).
- Permission strings `<resource>:<action>`; actions `read | write | delete | deploy | admin` plus specials (`pii:read`, `data:export`, `members:manage`, `secrets:reveal`). Without `pii:read`, PII-tagged values are **masked** in every response (OD-26).
- Registered permission resources (plans may add actions, not resources, without updating this list): `analytics`, `insights`, `cohorts`, `sql`, `events`, `users`, `computed`, `crashes`, `feedback`, `surveys` (06 §7), `flags`, `experiments`, `scripts` (+ `scripts:grant`), `config`, `secrets`, `connectors`, `jobs`, `ai` (`read/write/admin/debug`), `pipelines`, `messaging` (`read/write/send/admin`), `offers`, `audiences` (`audiences:sync`), `alerts`, `compliance`, `audit`, `members`, `instance` (`instance:admin`), `agent`, `mcp`, `keys` (`read/write`; R-19), `artifacts` (`read/write`; debug artifacts, 06 §2.13, added #86), `integrations` (`read/write/delete/admin`; 12 §2.4, R-30), `backups` (`read/write/delete/admin`; 13 §10, R-31), `ui` (`read/write/deploy`; UI Kit items, bindings and preview links, 19 §14, R-38), `shares` (`read/write/delete/admin`; Ket-to-Ket shares and pairing approvals, 21 §13, R-40), `ad_spend` (`read/write/delete`; ad spend sources, uploads, campaign maps and ROAS reports, 22 §24, R-41), `legal` (`read/write/delete/admin`; legal templates, documents, signing, request pages, 22 §24, R-41), `endpoints` (`read/write/delete/admin`; SQL/KetQL endpoints, 23 §11, R-42), `replay` (`read/write/delete/admin`; session recordings, 24 §22, R-43), `web_scripts` (`read/write/deploy/delete`; 24 §22), `early_access` (`read/write/delete`; 24 §22), `support` (`read/write/delete/admin`; tickets, channels, SLAs, routing, help centers, 25 §24, R-44), `knowledge` (`read/write/delete/admin`; knowledge libraries and retrieval, 25 §24), `mcp_servers` (`read/write/delete/admin`; monitored and hosted customer MCP servers, 25 §24), `monitors` (`read/write/delete/admin`; KRM monitors, profiles, configs, tokens and enrollment keys, 26 §23, R-45). R-33 adds the action `insights:admin` (shared area views, dashboard sidebar pins; owner, admin, project_admin; 15 §5.3).
- Built-in org roles: `owner`, `admin`, `member`, `viewer`. Built-in project roles: `project_admin`, `developer`, `analyst`, `viewer`. Effective permissions = org role ∪ project role grant. Custom roles — v1.
- Single check: `Ket.Authz.can?(%Ket.Actor{} = actor, permission, resource)` where resource carries `org_id/project_id/env_id`. Every Op declares its permission; the Ops runner calls `can?` — contexts never re-implement checks.
- `%Ket.Actor{kind: :member | :service_account | :api_key | :agent | :mcp | :script | :system, id, org_id, on_behalf_of: mem_id | nil, grants: compiled | :all, via: :rest | :mcp | :git | :cli | nil, key_id, request_id}`. `scopes`/`env_ids` remain derived fields while legacy rows load.
- **Grants (R-19).** `api_keys.grants` is a list (≤ 50) of `{perm | role, envs | projects, match?}`: `perm` uses the 07 §4.11 hierarchy (`admin ⊃ delete ⊃ write ⊃ read`, `deploy ⊃ write` for scripts and flags, `<resource>:*`); `role` expands to a built-in or custom role's matrix, evaluated per call. `envs: [env_id]` or `projects: [prj_id] |envs: [key env] | "*"` (every env of those projects). `match` narrows by name pattern (glob, `*` only), v1 matchers: `flag` (key), `script` (slug), `branch` (git branch), `insight` and `dashboard` (name). An Op opts in by declaring `resource_key:` (§9.3); a grant with `match` never covers an Op without `resource_key` (fail closed; list Ops filter results with `Ket.Authz.filter_keys/3`). Legacy `scopes` (string list, `"all"`) load as `[{perm: s, envs: [key env] \| "*"}]` in `Ket.Keys.Cache.row/2`, so old keys behave unchanged. The cache compiles grants into `%{perm_prefix => [grant]}`: one map lookup plus a few glob matches per check (budget P29).
- **Authority per key kind**: `sat` = its grants only; issuing needs `keys:write` and the creator must hold every granted permission on every scope it names (`members`, `instance`, `audit` grants need org owner); a later demotion of the creator does not shrink the key (an org asset) but `keys.list` flags it `exceeds_creator`. `pat` = grants ∩ the member's current roles. `sk` = every non-org Op of its env/project ∩ grants if set. `mcp`/`agt` unchanged (07 §4.10). A malformed grant row loads as no permission and increments `ket_keys_invalid_grants_total`.
- **As built (Milestone B, #145).** `Ket.Keys.Grants` validates the stored form (string keys; `envs`/`projects` a list or `"*"` = every env of the org; `match` values a pattern or a list of ≤ 20; patterns `[A-Za-z0-9_.-/:*]`) and compiles it into the ETS row as `%{resource => [grant], roles: [grant]}` with globs split on `*` (no regex, so rows broadcast between nodes); `Ket.Authz` evaluates it. An env-scoped grant also covers project-level resources of that env's project (as env-restricted `sk` keys always did). Op metadata `resource_key: {matcher, field | {mod, fun} | :list}`: the runner adds `key: {matcher, name}` to the resource; `:list` Ops (and the git transport) authorize with `{matcher, :any}` and narrow per item with `Ket.Authz.filter_keys/6` or `key_allowed?/4` (pure, no DB read). Annotated: every flag Op naming a `key` (`flags.list`, `flags.evaluate`, `flags.list_user_overrides` filter), `scripts.*` and `scripts.deploy/rollback/promote/pause/resume` (slug), `insights.*` saved-insight Ops (name), and every `git_*` Op (`match.branch`, checked per ref by `Ket.Git.Apply`); renames (`scripts.update` slug, `insights.update` name) must stay inside the key's patterns. No `dashboard` Ops exist yet, so that matcher never matches. Legacy rows (`grants` null) keep the `scopes`/`env_ids` path unchanged instead of being converted (same semantics); a legacy `sat` has no authority. `role` grants name built-in roles (custom roles do not exist yet). `mcp:connect` is a registered special. Ceiling (`Ket.Ops.Keys.Ceiling`): role grants expand to the role's matrix; a grant's name pattern is checked as a name against the creator's patterns; a caller restricted by its own grants can only issue keys with grants; `keys.update` lets grants only shrink (each new grant inside one old grant); `sat`/`pat` take no `env_id`; a `pat` is always the caller's own. `keys.check` answers for an Op, scope, name, surface and IP without running anything.
- **As built (Milestone B, #145 review).** The ceiling checks a `projects` grant on the project and on each of its live envs (an env-scoped creator grant never mints a project-wide key); one key's grants name at most 1000 scope x name-pattern checks. `keys.rotate` applies the same ceiling to the key's grants (a restricted caller never rotates a key without grants), and a `pat` is rotated only by its member or the org owner. `keys.update` treats a legacy `scopes` list as `{perm, envs: "*"}` grants, so it cannot widen one. A push to `refs/heads/env/<slug>` checks `scripts:write` on that environment. An `sk` never holds `keys:*`. Git objects read by full id (`git_blobs.get`, `git_trees.get`, a commit `parent`) are capabilities: `match.branch` limits refs, not object reads, so a key that learns a sha can read that content.
- Scripts run as actor kind `:script` with permissions derived from the hook's declared capabilities (the scripting plan defines the capability list). Each bridge op is backed by the same Op (or its fast-path function) that the app API exposes (R-3, §9.3), so a script can never do something the secret-key API cannot.
- Environment protection **[added]**: environments of kind `production` MAY require approval (second member) for `flags:write`, `scripts:deploy` — v1. The `scripts:deploy` gate covers dashboard deploys, `git push` to the env branch and branch routing in that env alike: each creates a deploy request (`dpr_`, 03 §21.4) that a second member approves; nothing goes live before. As built (Milestone B, #159): the gate is `environments.settings.require_approval` (a list of `scripts:deploy`, `flags:write`), set by the Op `environments.protection_update` (any env kind); `scripts:deploy` is enforced by `Ket.Scripts.GitDeploy` / `Ket.Scripts.DeployRequests`. As built (Milestone C, #70): `flags:write` is enforced by the generic approval gate of `Ket.Ops` (`Ket.Ops.Approvals`, `apr_` approval requests, Ops `approval_requests.*`; 05 §5.3). As built (Milestone F): an `approval: true` Op may gate on another permission per input (`approval_permission/1`); `experiments.conclude` shipping to the flag (`apply_flag`) gates and is decided as `flags:write`.

### 4.6 Core tenancy DDL (Postgres shown; SQLite mapping in §5.3)

```sql
CREATE TABLE orgs (
  id           uuid PRIMARY KEY,
  slug         text NOT NULL UNIQUE,
  name         text NOT NULL,
  settings     jsonb NOT NULL DEFAULT '{}',
  inserted_at  timestamp(6) NOT NULL,
  updated_at   timestamp(6) NOT NULL,
  deleted_at   timestamp(6)
);

CREATE TABLE projects (
  id           uuid PRIMARY KEY,
  org_id       uuid NOT NULL REFERENCES orgs(id),
  slug         text NOT NULL,
  name         text NOT NULL,
  timezone     text NOT NULL DEFAULT 'UTC',
  settings     jsonb NOT NULL DEFAULT '{}',
  inserted_at  timestamp(6) NOT NULL,
  updated_at   timestamp(6) NOT NULL,
  deleted_at   timestamp(6),
  UNIQUE (org_id, slug)
);

CREATE TABLE environments (
  id              uuid PRIMARY KEY,
  project_id      uuid NOT NULL REFERENCES projects(id),
  slug            text NOT NULL,
  name            text NOT NULL,
  kind            text NOT NULL CHECK (kind IN ('production','staging','development','custom')),
  config_version  bigint NOT NULL DEFAULT 0,      -- bumped in every config-mutating tx
  retention_days  integer NOT NULL DEFAULT 365,
  identity_link_env_id uuid REFERENCES environments(id),  -- opt-in read-only user link, same project (OD-31, §4.1)
  settings        jsonb NOT NULL DEFAULT '{}',
  inserted_at     timestamp(6) NOT NULL,
  updated_at      timestamp(6) NOT NULL,
  deleted_at      timestamp(6),
  UNIQUE (project_id, slug)
);

CREATE TABLE clients (
  id          uuid PRIMARY KEY,
  project_id  uuid NOT NULL REFERENCES projects(id),
  slug        text NOT NULL,                       -- 'server', 'web', 'ios'
  platform    text NOT NULL,                       -- a `platform` registry key (§4.8); built-ins 'web','ios','android','server','desktop','other'
  inserted_at timestamp(6) NOT NULL,
  updated_at  timestamp(6) NOT NULL,
  UNIQUE (project_id, slug)
);

CREATE TABLE members (
  id             uuid PRIMARY KEY,
  email          text NOT NULL UNIQUE,              -- stored lowercased
  name           text,
  password_hash  text,
  totp_secret    bytea,                             -- encrypted (§13)
  inserted_at    timestamp(6) NOT NULL,
  updated_at     timestamp(6) NOT NULL,
  disabled_at    timestamp(6)
);

CREATE TABLE memberships (
  org_id      uuid NOT NULL REFERENCES orgs(id),
  member_id   uuid NOT NULL REFERENCES members(id),
  role        text NOT NULL,
  inserted_at timestamp(6) NOT NULL,
  PRIMARY KEY (org_id, member_id)
);

CREATE TABLE project_grants (
  project_id  uuid NOT NULL REFERENCES projects(id),
  member_id   uuid NOT NULL REFERENCES members(id),
  role        text NOT NULL,
  inserted_at timestamp(6) NOT NULL,
  PRIMARY KEY (project_id, member_id)
);

CREATE TABLE api_keys (
  id              uuid PRIMARY KEY,
  org_id          uuid NOT NULL REFERENCES orgs(id),
  env_id          uuid REFERENCES environments(id),   -- null for pat/sat/mcp
  client_id       uuid REFERENCES clients(id),
  member_id       uuid REFERENCES members(id),        -- owner for pat/mcp
  kind            text NOT NULL,                       -- pk|sk|vk|pat|sat|mcp|agt
  name            text NOT NULL,
  display_prefix  text NOT NULL,
  token_hash      bytea NOT NULL UNIQUE,               -- sha256
  scopes          jsonb NOT NULL DEFAULT '"all"',  -- legacy; loaded as grants when grants is null
  grants          jsonb,                           -- §4.5 grant list (R-19); null = legacy scopes
  ip_allow        jsonb NOT NULL DEFAULT '[]',     -- CIDR list, empty = any
  surfaces        jsonb NOT NULL DEFAULT '["rest","mcp","git"]',
  family_id       uuid,                            -- id of the first key of a rotation chain
  rotated_from    uuid REFERENCES api_keys(id),
  description     text,
  expires_at      timestamp(6),
  last_used_at    timestamp(6),
  last_used_ip    text,                            -- flushed with last_used_at (60 s)
  revoked_at      timestamp(6),
  created_by      uuid,
  inserted_at     timestamp(6) NOT NULL
);

CREATE TABLE audit_entries (
  id            uuid PRIMARY KEY,                      -- UUIDv7 → time-ordered
  org_id        uuid NOT NULL,
  project_id    uuid,
  env_id        uuid,
  actor_kind    text NOT NULL,
  actor_id      text NOT NULL,                         -- prefixed id
  on_behalf_of  text,
  key_id        uuid,                                  -- authenticating api_keys row, if any (R-19)
  via           text,                                  -- rest | mcp | git | cli | dashboard
  op            text NOT NULL,                         -- 'flags.update'
  resource_type text NOT NULL,
  resource_id   text,
  changes       jsonb NOT NULL DEFAULT '{}',           -- {field: [old, new]}, secrets redacted
  request_id    text,
  ip            text,
  user_agent    text,
  inserted_at   timestamp(6) NOT NULL
);
CREATE INDEX audit_entries_org_time ON audit_entries (org_id, id DESC);
```

Open questions — none. Answered: envs share end-user identity only through the opt-in read-only link (OD-31); no workspace above org (OD-87).

Risks
- Identity link: a staging script reading production users is intended, but a staging bug must not write production data. Mitigation: the link is read-only at the `Ket.Shard`/`Ket.Users` API level (writes always resolve to the caller's env), with a test per write op.
- Public keys are by design extractable; abuse = fake ingest. Mitigation: per-key and per-IP rate limits, optional allowed-origins list per key, server-side `ket_sk_` for trusted properties.

### 4.7 End-user identity verification (Ket user token) — v1

Problem: anyone holding a `ket_pk_` can `identify(victim_app_user_id)`, send events as that user, and read that user's flags/offers. Owner example 2 would grant discounts to attacker-chosen users. One mechanism closes this everywhere.

- **Token**: compact JWS, HS256, `{"sub": "<app_user_id>", "env": "env_…", "iat", "exp", "kid"}`, signed with the env's **identity secret** (`environments.identity_secrets`, two active `kid`s for rotation; created with the env; revealed once; `secrets:reveal` to rotate). `exp − iat` ≤ 7 days (recommended 24 h). Customers mint it in their backend with any JWT library or `ket.users.mintToken(appUserId, {ttlS})` in every server SDK (`ket.ai.mintUserToken` in 04 is an alias).
- **Carriage**: HTTP header `ket-user-token` on every pk endpoint (`/i/v1/*` JSON, `/f/v1/*`, `/c/v1/*`, `/ai/v1/*` client-side, feedback, surveys, OFREP); KPK extension section `0x81 IDENTITY` (02 §4.4) for packed batches and `sendBeacon`; `user_token` field in JSON batch bodies. SDKs expose `ket.identify(appUserId, { userToken })` and refresh via a customer callback `getUserToken()` before `exp`.
- **Verification**: `Ket.Keys.verify_user_token/2` at the edge: ETS lookup of the env identity secret, HMAC (≈ 2 µs), `exp`/`env` check, `sub == app_user_id` of the event/context. Invalid or expired token → the request is processed as **unverified** (never rejected, so analytics are not lost) and `ket_identity_token_invalid_total{reason}` increments.
- **Marking**: every committed event, flag evaluation, exposure, AI request and feedback row carries `identity_verified UInt8` (CH) / `identity_verified: bool` (app). `sk` requests and server-originated events are verified by definition.
- **Script API**: `ctx.user.verified` (03 §7); prefilter `hook({ when: "user.verified" })`.
- **Defaults over pk without verification** (per env setting `require_verified_identity`, default **on** for new envs, OD-19):
  - flags with server locality, per-user overrides (`$flags.`), offers (`$offer.`), in-app messages and inbox: the env default is returned with reason `UNVERIFIED`; no per-user state is disclosed; no exposure is recorded for experiments.
  - user KV and computed values with `public_verified` visibility: `403 identity_unverified`. `public` values are readable without a token (the customer opted in).
  - ingest is accepted; events are stored with `identity_verified = 0`; `$identify` merges from unverified pk traffic still happen (analytics continuity) but are flagged, and per-user hook prefilters/insights can filter on verification.
- Without this env setting (legacy/opt-out), behavior is the pre-D15 trust model and the dashboard shows a warning banner.
- Docs: "Identity verification" guide (backend snippet per language), and owner example 2 in the docs checks `ctx.user.verified`.

Open questions — none. Answered: `require_verified_identity` defaults **on** (OD-19); client-only apps add a token endpoint before using per-user flags/offers over pk.

Risks
- Adoption friction: customers skip token minting. Mitigation: the SDK quickstart shows the 5-line backend endpoint; the dashboard shows the share of unverified identified traffic per env.
- Token theft from a compromised browser yields that user's own state only (scoped `sub`, short `exp`).

### 4.8 Project registries: platforms, device types, feedback sources (R-11)

These three value sets were fixed enums. They are now **registries**: built-in defaults plus project-defined entries. (The `clients` table of §4.6 was already project-defined by slug; this makes its `platform` open too.)

```sql
CREATE TABLE registries (
  project_id  uuid NOT NULL REFERENCES projects(id),
  kind        text NOT NULL CHECK (kind IN ('platform','device_type','feedback_source')),
  key         text NOT NULL,                       -- stable, ^[a-z][a-z0-9_]{0,31}$, never renamed
  label       text NOT NULL,                       -- <= 40 chars
  icon        text,                                -- emoji or built-in icon name, <= 16 chars
  category    text,                                -- <= 32 chars; for `platform` one of client|server|other
  builtin     boolean NOT NULL DEFAULT false,
  archived_at timestamp(6),
  inserted_at timestamp(6) NOT NULL,
  updated_at  timestamp(6) NOT NULL,
  PRIMARY KEY (project_id, kind, key)
);
```

- **Built-in defaults** (seeded per project, no new id prefix needed): `platform`: `web`, `ios`, `android` (category `client`), `server` (`server`), `desktop` (`client`), `other` (`other`). `device_type`: `desktop`, `mobile`, `tablet`, `bot`, `server`, `other`. `feedback_source`: `widget`, `api`, `crash_dialog`, `survey`, `estimated`, `email`. Built-in `label`/`icon` are editable; the key is immutable and a built-in cannot be archived, because code paths key off `bot`, `estimated`, `survey` and the `client` platform category.
- **Validation**: key pattern as above and unique per (project, kind); at most 64 entries per kind; `platform.category` in `client|server|other`. Violations return `400 invalid_input:registry_entry`. Config is strict (reject), telemetry is lenient (below).
- **Stored as strings**: CH columns are `LowCardinality(String)` (never `Enum8`), Postgres/SQLite columns are `text` without `CHECK`. Adding an entry needs no migration.
- **Unknown values at ingest** (`device_type`, `platform`/client platform, feedback `source`): **keep as-is and raise an ingestion warning** `unknown_registry_value` (aggregated per `(env, kind, value)`, 02 §7.6), never reject the event or batch. This matches the ingest rule that violations become warnings, never a whole-batch failure (02 §2.2), and avoids losing data when an SDK ships a new device type before the owner registers it. Values that do not match the key pattern are stored as `other` with the same warning (raw value kept in the warning sample). The dashboard lists unregistered values seen in the last 30 days with a one-click "add to registry". Exceptions where trust matters: `feedback_source` values `estimated` and `survey` are server-assigned, and a client-supplied one is overridden and warned; and `platform` rules (unbound `ket_pk_` may only bind clients whose platform category is `client`) use the registry category, so a custom platform defaults to category `other` and is not public-key-bindable until an admin marks it `client`.
- **R-44 (25 §10.1)** adds the kind `ticket_type` with built-ins `feedback`, `question`, `bug`, `request`, `incident`.
- **Surfaces (R-3)**: Ops `registries.list` (`projects:read`), `registries.upsert` and `registries.archive` (`projects:write`, audited), plus REST generated from them; dashboard `/settings/registries` (08); scripts read them through the generated types (`DeviceType`, `PlatformKey`, `FeedbackSource` in 03 §7 are `Open<RegOf<...>>`, so built-ins autocomplete and project keys type-check after `ket types`); the MCP resource `ket://env/<env_id>/schema` lists them. Filters in insights and the dashboard take their options from the registry (plus unregistered values seen).

### 4.9 Time windows (R-12)

One definition of "per day / per month / per hour" for every counter, budget, quota, cap, digest and chart interval in the plan. Other sections reference this one.

- **Units** (`WindowUnit`): `minute`, `hour`, `day`, `week`, `month`, `year`.
- **Two kinds**: *calendar-aligned* (`{window: unit}`, used by budgets, quotas, spend counters, `ctx.spending`, digests, insight intervals) and *rolling* (`{rolling: n, unit}` or `per_ms`, used by rate limits, frequency caps and throttles: the last `n × unit` ending now). A config says which kind it takes; budgets are calendar-aligned only, rate limits are rolling only.
- **Timezone**: calendar windows use the project timezone (`projects.timezone`, default `UTC`, so existing behaviour is unchanged). `day`, `week`, `month` and `year` start at local midnight (so a DST day is 23 or 25 h). `minute` and `hour` boundaries are epoch-aligned and timezone-independent. An insight may override the timezone in its AST (`date_range.timezone`). Changing the project timezone takes effect at the next window boundary and never rewrites history.
- **Week**: ISO 8601, starts Monday 00:00 (ClickHouse `toStartOfWeek(ts, 1, tz)`). Not configurable in v1.
- **Month** starts on the 1st 00:00, **year** on 1 January 00:00.
- **Reset**: counters are keyed `(scope, unit, window_start)`. At a boundary the new key starts at zero; there is no reset job. The previous key stays readable for two windows ("previous period", alert thresholds). After a restart a node reloads the base for day-and-longer windows from the ClickHouse rollups (summed over local-calendar bounds; where the project timezone is not UTC the hourly rollups are used), and for minute and hour windows from the raw tables for the last hour.
- **Not windows**: retention TTLs, session timeouts and cache TTLs are durations, not windows.

---

## 5. App-data layer (Turso/libSQL or AlloyDB/Postgres)

### 5.1 Facts (researched)

- `ecto_libsql` (unofficial, Rust NIF, v0.9.1) supports local files, remote Turso, and embedded replicas; deferred/immediate transactions and savepoints; **`Repo.stream/2` is not implemented**; maintainer states it will likely move to maintenance mode because Turso is moving away from libSQL ([README](https://ecto-libsql.hexdocs.pm/readme.html), [hex](https://hex.pm/packages/ecto_libsql)).
- Turso's newer engine has early Elixir bindings (`ex_turso` with an `Ecto.Adapters.Turso`, `tursox`) — early stage ([ex_turso](https://readme.hex.pm/ex_turso/3.0.4)). Not chosen for v1.
- `ecto_sqlite3` (exqlite) is the mature SQLite adapter and the one Oban's Lite engine documents.
- Oban supports SQLite via `Oban.Engines.Lite` since v2.14 and Postgres via `Basic` ([changelog](https://hexdocs.pm/oban/2.14.0/changelog.html), [engine docs](https://oban.hexdocs.pm/2.23.0/Oban.Engine.html)). Oban Pro/Web only partially work on SQLite ([forum](https://elixirforum.com/t/sqlite-with-obanweb-and-obanpro/67212)) — we use OSS only.
- `Oban.Notifiers.PG` broadcasts over distributed Erlang and needs a connected cluster ([docs](https://oban.hexdocs.pm/Oban.Notifiers.PG.html)).
- AlloyDB is PostgreSQL 17-compatible (GA) ([version policy](https://docs.cloud.google.com/alloydb/docs/db-version-policies)). LISTEN/NOTIFY is core Postgres but breaks behind transaction-mode poolers; we do not depend on it either way.

### 5.2 Configuration and the `Ket.Repo` facade

`KET_APP_DB_URL` selects the dialect at boot:

| URL scheme | Dialect | Repo module | Adapter | Oban engine |
|---|---|---|---|---|
| `postgres://`, `postgresql://` (AlloyDB, PG ≥ 15) | `:postgres` | `Ket.Repo.PG` | `Ecto.Adapters.Postgres` | `Oban.Engines.Basic` |
| `libsql://…?authToken=` (Turso remote) | `:sqlite` | `Ket.Repo.Lite` | `Ecto.Adapters.LibSql` | `Oban.Engines.Lite` **[spike S1]** |
| `libsql+replica://…` (embedded replica: local file synced with Turso) | `:sqlite` | `Ket.Repo.Lite` | `Ecto.Adapters.LibSql` | `Oban.Engines.Lite` **[spike S1]** |
| `file:/var/lib/ket/app.db` (local SQLite, single node) | `:sqlite` | `Ket.Repo.Lite` | `Ecto.Adapters.LibSql` | `Oban.Engines.Lite` |

Ecto fixes the adapter at `use Ecto.Repo` compile time, so both repo modules are compiled into the release, and `Ket.Repo` is a generated facade:

```elixir
defmodule Ket.Repo do
  # Delegates Ecto.Repo functions to the repo chosen at boot (list is illustrative, real impl covers all used ones).
  def impl, do: :persistent_term.get({__MODULE__, :impl})
  def dialect, do: :persistent_term.get({__MODULE__, :dialect})   # :postgres | :sqlite
  for {name, arity} <- [all: 2, one: 2, get: 3, insert: 2, update: 2, delete: 2,
                        insert_all: 3, update_all: 3, delete_all: 2, transaction: 2,
                        exists?: 2, aggregate: 3, preload: 3, query: 3] do
    args = Macro.generate_arguments(arity, __MODULE__)
    def unquote(name)(unquote_splicing(args)), do: impl().unquote(name)(unquote_splicing(args))
  end
end
```

`persistent_term` is correct here: written once at boot, never changed. Oban, migrations, and `Ecto.Migrator` receive `Ket.Repo.impl()` at runtime config.

Fallback if `ecto_libsql` fails a spike or stalls: `Ket.Repo.Lite` switches to `Ecto.Adapters.SQLite3` for `file:` URLs (no code change outside the repo module, same SQL dialect), and Turso remote support is dropped to "embedded replica via Turso's sync tooling" or deferred. Owner decides (Open questions).

### 5.3 Adapter-neutral schema rules (all plan files MUST follow)

| Need | Rule | Postgres | SQLite family |
|---|---|---|---|
| IDs | `Ket.ID.Type` + migration helper `Ket.Migration.id/1` | `uuid` | `BLOB` (16) |
| Timestamps | `:utc_datetime_usec` only | `timestamp(6)` | ISO-8601 `TEXT` (lexically sortable) |
| JSON | `:map` / `{:array, _}` via `Ket.Types.JSON`; **no JSON-path queries on hot paths**; when needed use `Ket.Repo.Dialect.json_get/2` macro | `jsonb` | `TEXT` + JSON1 `json_extract` |
| Arrays | not allowed as columns; use JSON or join table | — | — |
| Enums | `text` + `CHECK`, Elixir `Ecto.Enum` | | |
| Booleans | `:boolean` | `boolean` | `INTEGER 0/1` |
| Money/decimals | integer micro-units (`bigint`, 1e-6 USD for AI cost) | | |
| Upserts | `on_conflict` + `conflict_target` | yes | yes (SQLite ≥ 3.24) |
| `RETURNING` | allowed | yes | yes (≥ 3.35) |
| Advisory locks, `SELECT … FOR UPDATE SKIP LOCKED`, LISTEN/NOTIFY, sequences, PG extensions, triggers | **forbidden** in app code (Oban handles its own) | | |
| Full-text search | not in app DB; use CH or in-memory | | |
| Streaming large result sets | keyset pagination (`WHERE id > ? ORDER BY id LIMIT n`); `Repo.stream` forbidden (`ecto_libsql` gap) | | |
| Long transactions | ≤ 50 ms, no network calls inside a transaction | | |

Migrations: one set in `priv/repo/migrations`, written with `Ecto.Migration` DSL + `Ket.Migration` helpers. A migration needing dialect-specific SQL MUST branch on `Ket.Repo.dialect()` and have both branches tested (CI matrix runs both). SQLite cannot `ALTER COLUMN`; schema changes that need it use create-copy-swap, encapsulated in `Ket.Migration.rebuild_table/2`.

### 5.4 Concurrency characteristics and what that means

- SQLite family = **single writer**. Budget (local file, WAL mode, `synchronous=NORMAL`, `busy_timeout=5000`): ~5k small write tx/s per node; Turso remote adds one network RTT per write tx. Therefore:
  - All high-frequency writes are **coalesced**: user KV (via shard owners, §7.3), `last_used_at`, and counters flush in batched transactions (default every 50 ms or 500 ops).
  - No per-event app-DB write on the ingest path, ever (both dialects).
- Postgres/AlloyDB: pool size per node default 20; hot paths still go through ETS; AlloyDB read pool MAY be configured as `KET_APP_DB_READ_URL` for list-heavy dashboard queries (replica lag tolerated only for non-config reads).
- Multi-node with SQLite family: only the Turso remote / embedded-replica modes are valid; a local `file:` URL with `KET_ROLES` on more than one node is refused at boot.

### 5.5 Keeping config caches hot

1. Each config-bearing context (`Flags`, `Scripts`, `Keys`, `AI` routing, `Tenancy` settings, `Computed` defs, `Events` schema) implements `Ket.Cache.Snapshot` behaviour: `load(env_id) :: {version, term}`.
2. Snapshots live in ETS table `:ket_cfg` (`read_concurrency: true`), key `{kind, env_id}` → `{version, compiled_term}`. Compiled = pre-processed for evaluation (e.g., flag rules compiled to match functions/data, not raw JSON).
3. Every mutating Op increments `environments.config_version` in the same transaction and, after commit, broadcasts on `"cfg:" <> env_id`.
4. Receivers reload only the changed `kind` for that env (debounced 10 ms, so a 100-flag bulk edit reloads once).
5. Anti-entropy: every 10 s each node reads `SELECT id, config_version FROM environments WHERE updated_at > $last` (cheap, indexed) and reloads any env whose version is ahead — covers missed broadcasts and netsplits.
6. Cold start: snapshots load lazily on first request per env (singleflight via a per-key `:global`-free ETS lock + `Task`), with eager preload of the N most active envs at boot (N=1000 default).

Open questions
- Is Turso **remote** (multi-node) a hard requirement, or is SQLite mainly wanted for zero-dependency single-node installs? If the latter, we can use `ecto_sqlite3` (mature) and drop `ecto_libsql` risk entirely.
- Required Postgres floor: AlloyDB only, or also vanilla PG 15+/Neon/Supabase? Plan assumes any PG ≥ 15.

Risks
- **[spike S1]** Oban `Lite` engine on `ecto_libsql` (remote Turso) is unverified. Fallbacks in order: (a) jobs on a separate Postgres `KET_JOBS_DB_URL`; (b) single-node only for SQLite family. Decision by end of week 1.
- `ecto_libsql` maintenance trajectory (stated maintenance mode). Mitigation: all SQLite access through `Ket.Repo.Lite`; swap cost limited to one module + CI matrix.
- Write-coalescing means an acknowledged KV write can be lost on node crash within the flush window (≤ 50 ms). Documented semantics in the scripting plan; scripts needing durability use `jobs.enqueue`.

---

## 6. ClickHouse access

R-25: this section describes the ClickHouse backend. Every analytics call goes through `Ket.Analytics` (11 §3); the DuckDB and Doris backends, their feature mapping and their configuration are in 11 §4–§7. QuestDB (Later, R-48) is in 29.

### 6.1 Clients

- `ch` 0.9.x: HTTP client on DBConnection, RowBinary / RowBinaryWithNamesAndTypes encode, streamed chunked inserts with `encode: false`, per-query `settings` ([README](https://ch.hexdocs.pm/readme.html)).
- `ecto_ch` (Plausible, 0.10.x; Ecto 3.13 needs ≥ 0.7) ([hex](https://www.hex.pm/packages/ecto_ch)) — used only for low-volume, schema-mapped reads (e.g., listing issues). Analytics queries are compiled by `Ket.Query` to SQL strings with bound parameters (`{name:Type}` placeholders), not Ecto.

### 6.2 Pools

| Pool | Module | Size/node | Settings |
|---|---|---|---|
| Write | `Ket.CH.Write` | 4 | `insert_deduplication_token`, `async_insert=0` (we batch), `wait_end_of_query=1` |
| Read (interactive) | `Ket.CH.Read` | 16 | `readonly=2`, `max_execution_time=30`, `max_memory_usage=2G` (reference CH host has 8 GB, OD-39), `log_comment=<json: env_id, op, request_id>` |
| Read (background) | `Ket.CH.Batch` | 4 | longer limits for exports/rollups/experiments |

Per-env concurrency limit (default 4 interactive queries per env, so one heavy dashboard cannot starve ClickHouse) enforced in Elixir with a counting semaphore in ETS; overflow queues up to 2 s then `429 query_concurrency`.

### 6.3 Write path

1. Ingest appends encoded rows to the node WAL (`Ket.Ingest.WAL`): segment files `wal/<table>/<seq>.seg` (64 MB), record = `u32 len | u32 crc32c | payload (RowBinary row block)`, group-commit fsync every 2 ms or 256 KB, whichever first.
2. `Ket.Ingest.Batcher` (one GenServer per CH table per node; `events` sharded ×4 by `:erlang.phash2(env_id)` to spread encoding across schedulers) accumulates RowBinary iodata.
3. Flush when **100k rows or 16 MB or 1 s** elapsed. One HTTP insert `INSERT INTO ket.events FORMAT RowBinaryWithNamesAndTypes`, streamed, with `insert_deduplication_token = "<node>:<table>:<segment>:<offset_from>-<offset_to>"`. Non-replicated tables require `non_replicated_deduplication_window` set **[verify on 25.8 LTS]**.
4. On 2xx, checkpoint offset; fully checkpointed segments are deleted.
5. On failure: exponential backoff (100 ms → 30 s), batches keep accumulating in WAL (disk-bound, default cap 20 GB per node ≈ hours at peak). When WAL > 80 % cap, edge returns `503` + `Retry-After` and SDKs buffer locally.
6. On restart: replay unacknowledged ranges; CH dedup makes replay idempotent.
7. The WAL is **not replicated** (OD-40). Acked-but-not-yet-inserted rows survive process and node restarts, not loss of the disk; operators put `KET_WAL_DIR` on durable storage (a persistent volume, not tmpfs or ephemeral instance storage), and the self-hosting guide says so.

Rationale: ClickHouse wants few, large inserts; acking on WAL keeps p99 ingest latency independent of CH health. Kafka/Redpanda is **not** in v1; an optional `Ket.Ingest.Sink.Kafka` MAY be added later for very large clusters.

### 6.4 Schema conventions (deep schemas in the analytics/crash/AI plans)

- Database `ket`. Tables plural snake_case. Every table has `env_id UUID` as the **first** `ORDER BY` column.
- Time column `ts DateTime64(3, 'UTC')`; `PARTITION BY toYYYYMM(ts)`; TTL `ts + toIntervalDay(retention_days)` with `retention_days UInt16` stored per row (copied from env at ingest).
- Free-form properties: native `JSON` type **[verify perf on 25.8 LTS, the floor (OD-32)]** or `Map(LowCardinality(String), String)` fallback; hot properties materialized as columns by the analytics plan.
- Strings with few distinct values `LowCardinality(String)`; large text `CODEC(ZSTD(3))`.
- Engine: `MergeTree` single node; `ReplicatedMergeTree` + `Distributed` in cluster mode via migration template variables `{engine}`, `{on_cluster}`.
- Migrations: `priv/ch/migrations/NNNN_<name>.sql`, applied by `Ket.CH.Migrator` (tracked in `ket.schema_migrations`), forward-only, idempotent (`IF NOT EXISTS`), run by `jobs` role leader at boot.

Skeleton (illustrative only; the analytics plan owns the real DDL):

```sql
CREATE TABLE IF NOT EXISTS ket.events {on_cluster}
(
  env_id          UUID,
  ts              DateTime64(3, 'UTC'),
  event           LowCardinality(String),
  uuid            UUID,
  user_id         UUID,                 -- Ket usr_ (resolved); zero-UUID sentinel when unknown, never Nullable in sort keys (OD-65)
  app_user_id     String,
  anonymous_id    String,
  session_id      UUID,
  client_id       UUID,
  properties      JSON,
  received_at     DateTime64(3, 'UTC'),
  retention_days  UInt16
)
ENGINE = {engine}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, event, toDate(ts), user_id, ts)
TTL toDateTime(ts) + toIntervalDay(retention_days);
```

### 6.5 Query path

`Ket.Query.compile(ast, env) → {sql, params, settings}` → `Ket.CH.Read.query/4` → results decoded (`RowBinaryWithNamesAndTypes` for large, `JSONCompact` acceptable for small) → result cache.

- Environment isolation for compiled insight queries (staging vs production, and RBAC: a member reaches only envs they may read) is enforced by the compiler (env filter injected, never user-supplied) and fuzz tests; they run as CH user `ket_reader`. **Raw SQL (SQL editor, v1)** uses the per-env design of 02 §10.7: one CH user `ket_sql_<env_hex>` per env with a `CONST` custom setting `SQL_ket_env_id`, `SQL SECURITY DEFINER` views in `ket_sql` owned by `ket_sql_definer`, row policies keyed on `getSetting('SQL_ket_env_id')`, and no `dictGet`. Verified by spike S3. CI check `ch-row-policy` (§3.4) fails when a `ket.*` table has neither a `ket_sql_env` row policy nor a `-- ket:sql_exposed: false` header.
- Result cache: key `sha256(sql, params, env config_version)`; L1 Cachex per node (512 MB cap), TTL by time range (≤ 1 h range: 30 s; historical-only ranges: 24 h). Dashboard tiles refresh via background job, not on page load, above 10 s query time.
- Long queries: `query_id` = request_id; cancel via `KILL QUERY` on client disconnect.

Open questions — none. Answered: ClickHouse floor is 25.8 LTS (OD-32); ClickHouse Cloud is a best-effort target (OD-33): CI runs against self-hosted CH only, CH Cloud issues are fixed when reported.

Risks
- `ch` is HTTP-only; for very large result exports the HTTP overhead is fine, but there is no native-protocol client. Mitigation: exports use CH `INSERT INTO FUNCTION s3(...)` server-side, never stream through Elixir.

---

## 7. Internal messaging, clustering, caching, jobs, storage

### 7.1 Clustering

- `libcluster` strategies: `Cluster.Strategy.Gossip` (compose multi-node, dev), `Cluster.Strategy.Kubernetes.DNS` (Helm; headless service), `Epmd` (static), `Ket.Cluster.Railway` (Railway private networking: A and AAAA polling of `RAILWAY_PRIVATE_DOMAIN` plus the node heartbeats; chosen automatically on Railway, 27 §12). Configured by `KET_CLUSTER_STRATEGY`.
- Distribution over TLS (`-proto_dist inet_tls`) in production; cookie from secret `KET_ERLANG_COOKIE`. Full mesh; supported cluster size ≤ 64 nodes, one region per install, except Railway multi-region replicas, which cluster across regions with per-region roles (27 §13, R-46).
- Role membership via `:pg` groups `{:ket_role, role}`; `Ket.Cluster.members(role)`.
- Amended for Railway (R-46, 27 §13, #570): replicas of one Railway service may run in several regions and still form one cluster. With `KET_ROLES` unset, a replica reads its roles from the instance setting `railway.region_roles` (region → `KET_ROLES` value; unmapped regions run `all`) at boot, before the role subtrees start; `railway.primary_region` names the region the app DB lives in, and `jobs` or `query` outside it is warned about (preset `edge,api,ai,scripts`). Other platforms keep one region per install.
- As built (Milestone F, #126): `Ket.Cluster.topologies/2` builds the libcluster topology for `gossip`, `k8s_dns` (service `KET_CLUSTER_QUERY`, default `ket-headless`) and `epmd` (node names in `KET_CLUSTER_QUERY`); `none` (default) and nodes without distribution start no libcluster. The `railway` strategy (#569) plugs into `topologies/2` as `Ket.Cluster.Railway` (27 §12.5). `Ket.Cluster.Skew` disconnects nodes more than one minor apart (08 §6); TLS distribution is not configured by Ket (an operator `-proto_dist` setting).

### 7.2 Messaging patterns (the only allowed ones)

| Pattern | Mechanism | Use |
|---|---|---|
| Broadcast, fire-and-forget | `Phoenix.PubSub` (PG adapter) | config invalidation, key revocation, live tails to dashboards |
| Request/response to a specific owner | `Ket.Cluster.call(role, key, {m, f, a}, timeout)` = ring lookup + `:erpc.call/5` | shard owner ops (user KV, counters) |
| Local async work | `Task.Supervisor` with bounded concurrency | enrichment, non-durable hook dispatch |
| Durable async work | Oban | anything that must survive restart |
| Script ↔ Elixir | HTTP over UDS (§8) | invoke + bridge |

Forbidden: `:global` registration in hot paths, unbounded mailboxes (every GenServer that receives external traffic has a load-shedding check on `Process.info(self(), :message_queue_len)`), DB polling loops other than the anti-entropy poll.

PubSub topic names: `"<kind>:<id>"` — `cfg:<env_id>`, `keys:<hash8>`, `tail:<env_id>:<stream>` (streams `events`, `crashes`, `ai`, …), `agent:<agr_id>`, `deploy:<env_id>`, `cmp:<env_id>` (computed invalidation), `query:<query_id>` (progress), `scv:<scv_id>` (script version events), `uflag:<env_id>:<usr_id>` (per-user flag/offer change), `ai_health:<prv_id>`, `ai_spend:<env_id>`, `ai_playground:<env_id>:<run_id>`, `iss:<iss_id>`, `art:<art_id>`, `job:<job_id>` (script test streams). Browser channel topics (Phoenix Channels) reuse the same names, authorized per topic kind.

### 7.3 `Ket.Shard` — owner-routed user state

- Ring: `ExHashRing`-style consistent hash over **`state`-role** nodes × 64 vnodes. `state` is its own role (D19); by default every node with `edge` or `scripts` also runs `state`, so ingest `dispatch_events`/`record_activity`, flag eval with server locality, user KV and computed reads, and AI conversation state usually find a local or one-hop owner. In the Helm split the `ket-edge` StatefulSet runs `edge,state` and `ket-scripts` runs `scripts,state`. **[verify `ex_hash_ring` (Discord) current status; fallback: in-house jump-consistent-hash over sorted node list, ~40 LOC]**.
- Key `{env_id, user_id}` → node → local partition (`:erlang.phash2(key, 256)`) → partition GenServer owns an ETS table of hot user state (KV values + versions + recent idem keys, per-event-name trigger counters, recent event-uuid LRU for hook dedupe, profile cache). Generic keys are allowed for non-user state: `{env_id, {:cnv, id}}` (AI conversations), `{env_id, {:iss, id}}` (crash counters), `{env_id, {:identity, partition}}` (identity owners, 02 §8.3).
- Cross-node cost is budgeted: remote owner adds ≤ 300 µs p50 (P14). The k6 topology suite (§11.3) runs P6/F3b/C1/C2/P14 on the 3-pod Helm topology with remote owners.
- Reads hit owner ETS; misses load from app DB (KV) / CH (profile, counters bootstrap).
- Writes are applied in the owner (serialized → CAS `set(key, fn)` is trivially correct), acknowledged, and flushed to app DB in batches (≤ 50 ms).
- Ring change (node join/leave): partitions hand off by flushing dirty state then dropping; requests during handoff (≤ 1 s) are retried by `Ket.Cluster.call`. Single node = trivial ring.

### 7.4 Caching layers

| Layer | Tech | Content | Invalidation |
|---|---|---|---|
| L0 | `persistent_term` | boot-time constants only (repo impl, roles, compiled wire schemas) | never at runtime |
| L1 | ETS `:ket_cfg` | per-env config snapshots | PubSub + version anti-entropy |
| L1 | ETS per shard partition | user KV / counters / profiles | owner-only writes |
| L1 | Cachex | query results, AI exact-match response cache, session cache, GeoIP lookups | TTL + LRU size caps |
| L2 (optional) | Valkey (`KET_VALKEY_URL`) | cross-node AI response cache, global rate limits | TTL |
| L3 | App DB / CH | source of truth | — |

Without Valkey, rate limits are per node with limit ÷ `length(Ket.Cluster.members(:edge))` (documented approximation).

### 7.5 Durable jobs (Oban)

- Engines per §5.2; `notifier: Oban.Notifiers.PG`; `peer: Oban.Peers.Global` **[verify module name in 2.24]** — no LISTEN/NOTIFY anywhere.
- Queues (concurrency per `jobs` node, configurable): `default: 10`, `ch_maint: 2`, `rollups: 4`, `symbolicate: 8`, `scripts: 20` (cron, `jobs.enqueue`, retries of failed durable invocations), `scripts_spill: 10` (durable event-hook invocations spilled by the edge hook WAL consumer when over budget; durable event hooks normally do **not** create Oban rows, D16), `ai_async: 10` (satisfaction, evals), `ai_online: 4` (online eval scoring, #168), `messaging: 20`, `webhooks: 20`, `exports: 2`, `agent: 5`, `compliance: 2`.
  - As built (Milestone B): `scripts_cron: 1` runs only the per-minute script schedule tick (`Ket.Scripts.Jobs.Scheduler`), so long `default` jobs cannot make it late (late occurrences are skipped unless `catchUp`).
- Uniqueness via Oban `unique:`; no advisory locks.
- Job args: JSON, ≤ 64 KB; larger payloads go to object storage and the job carries the key.
- Queues contributed today (`Ket.Jobs`; the rest arrive with their contexts): `default: 10` (base, `Ket.Jobs.Prune`), `ch_maint: 2` (users squash and reconcile), `cohorts: 1` (materialization, one at a time, 02 §10.6), `exports: 2`, `webhooks: 20` (outbound delivery, `Ket.Webhooks.Maintenance`), `scripts: 20` (`webhooks.receive`).
- Pruning: `Ket.Jobs.Prune` (hourly cron; OSS `Oban.Plugins.Pruner` has one `max_age`): 7 d (completed, cancelled), 30 d (discarded). Cron via `Oban.Plugins.Cron` for static jobs; per-script cron schedules are rows in `script_schedules` evaluated by a single `Ket.Scripts.Jobs.Scheduler` cron job every minute (Oban OSS has no dynamic cron).
- Throughput targets on the reference hardware (P25): SQLite family ≥ 500 jobs/s; Postgres ≥ 2.5k jobs/s (est.).

### 7.6 Object storage

`Ket.Storage` behaviour (`put/4`, `get/2`, `presign_get/3`, `presign_put/3`, `delete/2`, `list/3`), backends:
- `Ket.Storage.FS` — default for single node (`/var/lib/ket/objects`, content-addressed dirs).
- `Ket.Storage.S3` — any S3-compatible (AWS, GCS interop, R2, Garage, SeaweedFS). Client: the in-house SigV4 client `Ket.ObjectStore.S3` built for backups (13 §6.2, #252).
- MinIO is **not** recommended as the bundled S3: community edition stopped publishing images (Oct 2025) and entered maintenance mode (Dec 2025) ([InfoQ](https://infoq.com/news/2025/12/minio-s3-api-alternatives/)). Compose uses FS; docs show Garage as the self-hosted S3 option.

Key layout: `<org_id>/<project_id>/<env_id>/<kind>/<yyyy>/<mm>/<id>[.<ext>]`; kinds: `crash-dumps`, `attachments`, `debug-artifacts`, `feedback-media`, `exports`, `script-bundles` (content-addressed `sha256`), `replay` (later), `ai-bodies` (optional large prompt/response bodies). Uploads from SDKs/CLI use presigned PUT (S3) or a streaming endpoint (FS).

Open questions — none. Answered: Valkey is optional (OD-44); every feature works without it, with per-node rate-limit approximation (§7.4).

Risks
- Full-mesh distributed Erlang across regions is not viable; an install is one region. A second region is a second install.
- Oban dynamic cron is Pro-only; the in-house per-minute scheduler is simple but must be tested for drift and duplicate firing (guarded by Oban `unique` on `{schedule_id, minute}`).

---

## 8. workerd integration overview (deep design in the scripting plan)

### 8.1 Facts (researched)

- workerd README: it "on its own does not contain suitable defense-in-depth against the possibility of implementation bugs"; possibly malicious code must run "inside an appropriate secure sandbox, such as a virtual machine" ([workerd](https://github.com/cloudflare/workerd)). Ket runs only trusted code (R-1), so no VM sandbox is used.
- workerd's config schema has a `workerLoader` binding: dynamically loads Workers from code supplied at runtime and caches them by name, unloading unused ones ([workerd.capnp](https://raw.githubusercontent.com/cloudflare/workerd/main/src/workerd/server/workerd.capnp)). Cloudflare's hosted equivalent exposes `get(id, callback)` and `globalOutbound: null` to block network ([Worker Loader docs](https://developers.cloudflare.com/workers/runtime-apis/bindings/worker-loader)). A third-party self-hosted platform (WDL) uses stock workerd's `workerLoader` to load immutable versions by id ([WDL](https://raw.githubusercontent.com/wdl-dev/wdl/main/README.md)).
- The capnp schema has **no CPU or memory limit options** for workers (only `memoryCache` limits). Limits must be enforced outside workerd.
- Network services support CIDR `allow`/`deny`, default public-only.
- Supported OS: Linux, macOS, Windows x86-64.

### 8.2 Process model

- On each `scripts` node, `Ket.Scripts.Runtime.Supervisor` runs `N` workerd processes (**default 1**, `KET_WORKERD_PROCS`, OD-74), each via `MuonTrap.Daemon` in its own cgroup v2 (`memory.max` default 1 GiB, `cpu.max` default 2 cores, `memory.oom.group=1`) ([MuonTrap](https://github.com/fhunleth/muontrap)).
- Each process is rendered a capnp config from `runtime/capnp/ket.capnp.eex`: one trusted **host worker** (our code, `runtime/host`) with a `workerLoader` binding, a socket on `unix:/run/ket/wd-<n>.sock` for invocations, and an `external` service pointing to `unix:/run/ket/bridge.sock` for bridge calls (address syntax `"unix:/path"` verified, 03 §1).
- Script code has no direct network: dynamic workers are created with `globalOutbound` = a host entrypoint that forwards to the bridge op `net.fetch` (Elixir applies secret-ref substitution, SSRF guard on the resolved IP — URLs often come from end-user data — timeouts, size limit, rate limit, audit). Scripts are trusted (R-1); this exists so egress has one choke point for secrets, limits and logs. `utils.fetch`/`utils.discordWebhook` etc. call the `net.fetch` bridge op directly with a `url_ref` (secret refs are valid URLs `https://ket-secret.invalid/<name>`, substituted before the host check; 03 §5.5).
- One pool per node. With the default single process, every script on the node shares it; operators who want a smaller watchdog blast radius raise `KET_WORKERD_PROCS`.
- Separate **test process** (`KET_SCRIPTS_SANDBOX_PROCS`, default 1) for `scripts.test` runs from the dashboard / agent / API, so an experimental infinite loop never kills the process serving production hooks.

### 8.3 Contract (summary)

Elixir → workerd: `POST /invoke` over UDS, HTTP/1.1 keep-alive (Finch pool per process).

```
headers:
  ket-invocation: inv_...           ket-deadline-ms: 50
  ket-version-key: scv_<id>:<sha256-12>:<env8>   ket-hook: ai.onRequest.initialPickModel
  ket-capability: <token, 03 §5.3>   # held by the host worker only; script JS gets a per-invocation RPC stub
body (application/json): { "ctx": { ...hook-specific snapshot... }, "config": {...}, "env": "env_..." }
response 200: { "result": <hook return value | null>, "effects": [ ... ], "logs": [ ... ], "cpu_ms": 1.4 }
response 500: { "error": { "name", "message", "stack" } }
```

- Host worker: `env.LOADER.get(versionKey, () => fetchBundleFromBridge(versionKey))` — one isolate per version × env, bundle fetched once per process per version, then cached by workerd.
- Script bundles are built by Elixir at version-create time (TS→JS via the `esbuild` binary), content-addressed, immutable. npm imports are allowed for any package via esm.sh, resolved and pinned at deploy and vendored into the bundle (OD-76), so runtime never fetches code.
- workerd → Elixir: host worker calls `POST /bridge/v1/<op>` on the bridge socket, attaching the capability token from its in-flight map (script code never sees it, 03 §4.2); Elixir verifies token, op ∈ allowed_ops, deadline not exceeded. Op names are `<family>.<snake_verb>` (`user.kv.get`, `user.kv.cas`, `events.trigger`, `appdb.query`, `net.fetch`, `computed.set`, `jobs.enqueue`, `ai.smart_decide`, `flags.set_state`, `offers.grant`, `config.get`, `secrets.get`; full list and bitmask order in 03 §5.4).
- Pure, context-local reads (config values, ctx fields) are delivered in the invoke body to avoid round trips; the bridge is for I/O and state.
- Effects that the caller must apply atomically (e.g., `ctx.setPriority`, `ctx.conversation.setModel`) are returned in `effects[]` as `{"t":"<family>.<snake_verb>","v":…}` (closed set in 03 §7), not done via bridge calls.

Hook classes (R-5: every hook path is sync by default; `<hook path>.background` registers the async variant, e.g. `ai.conversation.newMessage.background`):

| Class | Examples | Deadline (default / max) | On timeout/error |
|---|---|---|---|
| Sync (default), in-request | `ai.onRequest.initialPickModel` | 50 ms / 500 ms; **400 ms / 1000 ms when the script declares `ai:["decide"]`** | fail-open to default behavior; logged; circuit-break after 5 consecutive failures for 30 s |
| Sync (default), in-request | `flags.evaluate:<key>` | **20 ms / 50 ms** | fail-open (rule result without the script rule) |
| Sync (default), in-request | `ai.conversation.newMessage` (OD-05), `events.trigger:<name>`, `crash.report` | per 03 §6.2 (`hooks.json`) | fail-open; logged; same circuit breaker |
| Background, at-most-once | `<any hook>.background` | 5 s / 30 s | logged; no retry; never blocks the request |
| Background, durable | `.background` hooks with `mode: "durable"`, `jobs.enqueue` targets, cron | 30 s / 15 min | event hooks: edge hook WAL consumer (D16), failures → Oban retry with backoff; jobs/cron: Oban |

Per-hook timeouts in 03 §6.2 (`hooks.json`) are normative; this table is the summary.

Watchdog: if an invocation exceeds deadline + 100 ms and the process does not respond to a health ping within 500 ms (e.g., infinite loop), the process is killed (cgroup kill) and restarted; in-flight invocations on that process fail per their class rules. With the default single process, a kill fails every in-flight invocation on the node until the replacement is ready (target < 300 ms, S7); sync hooks fail open, so requests still complete.

### 8.4 Resource limits and separation (R-1)

Script authors are trusted admins (R-1), so there is no tenant-isolation layer (no gVisor, no microVMs, no per-tenant pools or invocation quotas). What remains protects the server from **buggy** scripts and keeps staging away from production: workerd process boundary + no direct network (egress via `net.fetch`) + unprivileged user + read-only filesystem + cgroup v2 memory/CPU caps + per-hook deadlines + watchdog + quarantine after repeated kills + loader keys that include the env (03 §4.4), so module globals never cross staging ↔ production.

Elixir hooks (OD-08): admins load Elixir hook modules dynamically (`KET_PLUGINS_DIR` or uploaded through the scripts Ops), compiled into the running BEAM with no sandbox. They are not covered by cgroup limits or the workerd watchdog; a runaway Elixir hook can degrade the node. Each runs under a `Task` with the hook deadline and is killed on timeout; that is the only limit (03 §13).

Open questions — none. Answered: Elixir hooks are trusted and loaded dynamically by admins (OD-08); loader keys include the env (03 §4.4).

Risks
- workerd has no per-isolate CPU/memory limits in config → a runaway script affects every script sharing its process (by default, every script on the node) until the watchdog kills it. Mitigation above; the scripting plan must benchmark kill+restart time (target < 300 ms).
- A compromised admin account can run arbitrary code on the server (scripts and Elixir hooks). Mitigation: org setting to require 2FA/SSO for members (§4.4) and an audit entry for every script and Elixir-hook deploy.
- `workerLoader` behavior in open-source workerd (props on loopback bindings, eviction policy) is only partially documented → **[spike S2]** in week 1: load 10k distinct versions, measure memory, eviction, cold-load latency.

---

## 9. Internal API patterns

### 9.1 Context function signatures

- Commands: `Ket.Flags.update_flag(%Ket.Actor{}, flag_id, params) :: {:ok, Flag.t()} | {:error, Ket.Error.t()}`. Contexts assume authorization already happened in the Ops layer but still take the actor for audit and tenancy scoping.
- Queries: `Ket.Flags.list_flags(%Ket.Actor{}, project_id, opts)`; return `{:ok, %Ket.Page{items, next_cursor}}`.
- Hot paths (edge, eval) bypass Ops and call explicit fast functions (`Ket.Flags.Eval.evaluate/3`) that read snapshots only.
- No exceptions for control flow across context boundaries; `raise` only for programmer errors.

### 9.2 Errors

`%Ket.Error{code: atom, message: String.t, details: map, status: 400..599}`. Codes are snake_case and stable (documented in API reference): `invalid_input`, `invalid_id`, `not_found`, `forbidden`, `unauthenticated`, `conflict`, `rate_limited`, `quota_exceeded`, `query_concurrency`, `deadline_exceeded`, `upstream_error`, `unavailable`, `confirmation_required`, `identity_unverified`, `reauth_required`, `sso_required`, `tail_limit`, `forbidden_capability`, `effect_rejected`, `hook_failed`, `compute_failed`, `script_error`; AI (04 §2.4): `budget_exceeded`, `model_not_allowed`, `unknown_model`, `unsupported_feature`, `guardrail_blocked`, `no_healthy_target`, `upstream_timeout`, `context_length_exceeded`, `provider_auth_failed`, `provider_script_failed`, `invalid_model_variant` (04 §25.1); flags/messaging (05 §20): `invalid_expression`, `flag_not_found`, `prerequisite_cycle`, `experiment_locked`, `journey_invalid`, `template_invalid`, `consent_required`, `channel_unverified`. `invalid_input` carries `details.reason` (e.g. `reserved_key`, `reserved_alias`). `quota_exceeded` is only for resource limits (KV value size, script limits), never billing. HTTP responses use RFC 9457 `application/problem+json` with `type: "<KET_DOCS_URL>/reference/errors.md#<code>"` (the install's own bundled markdown; there is no Ket docs domain, OD-75), plus `code` and `request_id`.

As built (Milestone H, #616): `Ket.Error.Fixes` holds a cause and a fix for every code (`fix {text, command, setting, page, docs}`; `details.reason` or the message picks a narrower entry where one exists); problem+json, MCP errors, the `ket` commands and the API client carry them as `cause` and `fix`, and the client adds its own codes (`network_error`, `bad_gateway`, …). `scripts/ci/error-fixes.mjs` (plan checks) fails when a code raised anywhere has no entry, or an entry names a setting, route or docs page that does not exist. The provider-shaped error bodies of the AI gateway have no field for them, so Ket's own errors carry both in the message (`…\nWhy: …\nFix: …`, `Ket.AI.Formats.message/1`); the words of a provider and of an admin's own rule or script stay as they are. On the edge routes a caller without a secret key gets the fix without its `command`, `setting` and `page`. Limits an admin may want to change are settings with bounds (`{:int, min, max}` in `Ket.Config`, §10.4), read live from instance settings where a restart is not needed.

### 9.3 Ops registry (single source for REST, MCP, agent)

```elixir
defmodule Ket.Ops.Flags.Update do
  use Ket.Op,
    name: "flags.update",                    # <resource>.<verb>
    summary: "Update a feature flag's rules or rollout in one environment",
    permission: "flags:write",
    scope: :environment,                     # :org | :project | :environment
    input: Ket.Ops.Flags.Schemas.UpdateInput, # OpenApiSpex schema
    output: Ket.Ops.Flags.Schemas.Flag,
    http: {:patch, "/api/v1/environments/:env_id/flags/:flag_id"},
    confirm: :production,                    # :never | :destructive | :production | :always
    dry_run: true,
    idempotent: false,
    resource_key: {:flag, [:flag_key]}       # optional: name a key grant `match` can narrow (§4.5)

  @impl true
  def run(actor, input, opts), do: Ket.Flags.update_flag(actor, input.flag_id, input)
end
```

- `Ket.Ops.run(name, actor, input, opts)`: cast/validate input (OpenApiSpex) → `Ket.Authz.can?` → `confirm` gate (for `:agent`/`:mcp` actors returns `confirmation_required` with a `confirmation_id` unless pre-approved; dashboard shows an approve dialog) → `dry_run` support → `run/3` → audit (in the same transaction via `Ket.Repo.transaction`) → telemetry.
- REST router, OpenAPI document (`/api/v1/openapi.json`), MCP `tools/list`, and agent tool definitions are **generated** from the registry. MCP/agent tool name = op name with `.` → `_` (`flags_update`), because several LLM APIs restrict tool names to `[A-Za-z0-9_-]{1,64}`.
- An Op not in the registry cannot be called by MCP or the agent. CI test asserts every REST route maps to an Op.
- **App API parity (R-3).** Every Op is exposed on REST and callable with a `ket_sk_` key for its env/project (or a member token). The dashboard SPA calls only `/api/v1`, and every bridge op is implemented by calling an Op or its fast-path function, so nothing is dashboard-only or script-only. `exposure` may drop `:mcp` or `:agent` for an Op, never `:rest`. CI job `parity` (§3.4) enforces all three rules. Two bridge ops are plumbing, not features, and have no REST twin: `net.fetch` (exists only because script code has no direct network; an app uses its own HTTP client) and `secrets.get` (secrets are write-only from outside, §16 "Secret"); the `parity` check carries them as a named allowlist. **Added (R-45, 26 §13):** the KRM agent API Ops (`krm.hello`, `krm.config_poll`, `krm.config_ack`, `krm.ingest`, `krm.status_report`) are `exposure: [:rest]` under `/krm/v1/*` and authenticate with a `ket_krm_` key or the local socket, not an `sk` key; every other KRM Op (`krm_monitors.*`, `krm_profiles.*`, `krm_config.*`, `krm_metrics.*`, `krm_self.*`, `live_metrics.stream`, `grafana_dashboards.*`, `dashboards.export_grafana`/`import_grafana`) follows the normal rules.
- `resource_key: {type, input_path}` (optional) adds `%{type: :flag, key: "checkout-v2"}` to the resource given to `can?/3`, so a key grant with `match` (§4.5) can cover the call; types `:flag`, `:script`, `:branch`, `:insight`, `:dashboard`.
- Additional Op metadata (registered for 07 §2.1 and 08 §3): `risk`, `exposure` (`[:rest, :mcp, :agent]`), `toolset`, `core`, `undo` (inverse Op), `sensitive_inputs`, `pii_output`, `long_running`, `renderer`, `examples`, `errors`, `description`, `sensitive` (sudo mode). `Ket.Ops.run/4` accepts `approved_proposal:` and `dry_run:`; dry-run output is `{changes: [{path, old, new}], summary, impact}`. `Ket.Authz` supports an `:interactive` requirement (approving needs a member session credential, never an agent/MCP token).

### 9.4 Public HTTP conventions

- Base paths, all on one public hostname and port, routed by path prefix (OD-86, §2.3): `/api/v1` (app API: management + every feature, secret key or member token, R-3), `/i/v1` (ingest), `/f/v1` (flags), `/ofrep/v1` (OpenFeature remote eval, 05), `/c/v1` (computed reads, user KV reads, `compute`, `fn`), `/ai/v1` and `/ai/v1beta` (AI proxy; OpenAI-, Anthropic- and Gemini-shaped sub-routes), `/p/v1` (preference center, 05), `/r/<code>` and `/l/<slug>`, `/l/v1/c/<token>` (referrals, tracked links, click tracking, 05), `/mcp` (Streamable HTTP), `/socket` (Phoenix Channels), `/oauth/*`, `/.well-known/*`, `/docs/<path>.md` and `/llms.txt` (bundled markdown docs, R-4).
- Computed value updates (OD-43): SSE under `/c/v1`, WebSocket (Phoenix Channel topic `cmp:<env_id>`), ETag polling (`If-None-Match` on `/c/v1` reads → `304`), and outbound webhooks; exact routes and event names owned by 03.
- JSON fields `snake_case`; IDs prefixed strings; times RFC 3339 UTC with `Z` and ms precision; money as integer micro-USD with `_micros` suffix.
- Pagination: cursor (`?limit=50&cursor=...` → `next_cursor`); `limit` max 200.
  As built, every list Op takes `limit` (1..200, default 50) and `after` and returns its array plus `next` (null on the last page): the names `cohorts.members` shipped with first. The cursor is opaque (base64url JSON of the last row's sort key, `Ket.Repo.Page`), a keyset seek, so concurrent inserts and deletes neither repeat nor skip rows. Aggregates (`ingest.list_warnings`, top-N by count) and lists capped at a handful of rows (`groups.list_types`, ≤ 5) take no cursor. The OpenAPI document (`server/priv/openapi/ket.json`) is generated from the registry plus the edge routes (`KetWeb.ApiSpec`), and a test fails when the committed file is stale.
  As built (Milestone F, owner item 3f): searchable list Ops take `q` (a case-insensitive substring of a few named text fields, applied before paging: `Ket.Repo.Page.search/3` in the app DB, `matches?/2` for lists held in memory) and their screen filters as params, and answer `total`, the rows matching the filters over every page (`Ket.Repo.Page.counted/4`; null where a key's name grants hide rows from the count). Done for dashboards, insights (paged when `limit` is given), cohorts (`kind`), experiments (`archived: false`), flags (`value_type`, `enabled`, `lifecycle_status`), reports, policies, scripts (`runtime`, `origin`), members (`role`), shares (`mode`, `status`), AI aliases (`kind`), presets, providers, virtual keys (`revoked`) and the catalog; `events.list_definitions` / `events.list_properties` (offset paged) answer `total` too. Other lists keep `next` as their has-more signal.
- Idempotency: `Idempotency-Key` header on POST; stored 24 h (`idempotency_keys` table, response hash).
  As built (Milestone B, #106): `Ket.Idempotency` keys any non-GET `/api/v1` call per credential; the table holds the SHA-256 of method, path, query and body plus the stored status and body. A retry with the same request replays the answer (`idempotent-replayed: true`), a different request with the key or a retry while the first still runs is `409 conflict`, a 5xx releases the key, a claim left by a dead request is taken over after 10 min, and `Ket.Idempotency.Jobs.Prune` deletes keys older than 24 h hourly. Transient answers (5xx, 408, 423, 429, `retry_after`, a batch with such an item) and crashes release the key; finishing matches the claim's time so a taken-over request never overwrites the new claim; an Op declared `secret_output: true` (secrets.reveal, webhooks.create, incoming_webhooks.create, environments.identity_rotate), or a batch calling one, stores no body and its retry is `409 conflict`; a replayed problem carries the retry's `request_id`; the key must be 1 to 255 printable ASCII.
- Versioning: URL major `v1`; only additive changes within a major, enforced by `oasdiff` gate.
- Request id: every public response carries `ket-request-id: req_…` (`air_…` on the AI listener, the same 128-bit value), `x-request-id` (the client's own valid value, else the `req_` id) and `traceresponse`; an incoming `traceparent` is adopted. The `req_` id propagates to logs, CH `log_comment`, audit, problem+json and workerd invocations (13 §12, R-31).
- Rate-limit headers: `ratelimit-limit`, `ratelimit-remaining`, `ratelimit-reset` (IETF draft names).

### 9.5 MCP server

- Transport: Streamable HTTP at `/mcp`. Implementation (D17): **in-house** JSON-RPC MCP server (`Ket.MCP`, 07 §4.2) covering tools, resources, prompts, progress, cancellation, elicitation — bounded work because tool definitions are generated from Ops. [`anubis_mcp`](https://anubis-mcp.hexdocs.pm/readme.html) is not used.
- Resources: `ket://env/<env_id>/schema` (events/properties), `ket://scripts/<scr_id>/source`, `ket://docs/<path>` (the bundled markdown docs, so agents can read the generated references). The docs MCP (OD-71) is the `docs-only` profile of the same server over the same files.

Open questions — none. Answered: license AGPL-3.0 (OD-01, R-6); no docs domain, error `type` URLs point at the install's bundled docs and SDKs require an explicit host (OD-75).

Risks
- Generated REST from Ops can produce awkward resource URLs. Mitigation: `http:` is explicit per Op; generation only wires it.

---

## 10. Deployment targets and configuration

Docker is the only distribution (OD-85); every topology runs the same image `ghcr.io/<org>/ket:<ver>` (OD-83). There is no hosted Ket service (R-1).

### 10.1 Single node (docker-compose) — v1

```
services:
  ket:         image ghcr.io/<org>/ket:<ver>, KET_ROLES=all, port 8080 (one public port: app, API, ingest,
               flags, computed, AI, MCP, docs; routed by path), 9090 admin (internal only)
               volumes: /var/lib/ket (app.db, wal/, objects/, runtime/) on durable storage (OD-40)
               one workerd process (+ 1 test process) inside this container under MuonTrap (OD-74)
  clickhouse:  clickhouse/clickhouse-server:25.8 LTS (OD-32), volume
```

App DB defaults to `file:/var/lib/ket/app.db` (zero extra services). Valkey is optional and not in the compose file (OD-44). On the reference hardware (4 vCPU / 8 GB / NVMe, OD-39) with Ket **and** ClickHouse on the same host: ~5k events/s sustained end to end, ~10M events/day per default retention (estimate; `bench-load` all-in-one scenario confirms). The §11.1 per-node numbers assume ClickHouse on its own host.

### 10.2 Kubernetes (Helm) — v1

| Workload | Kind | Roles | Notes |
|---|---|---|---|
| `ket-edge` | StatefulSet (PVC for WAL) | `edge,state` | HPA on CPU + WAL depth metric; PDB. Runs the hook WAL consumer for durable `.background` event hooks over its own WAL (D16) |
| `ket-api` | Deployment | `api,query,ai` | HPA on CPU/concurrent streams |
| `ket-scripts` | Deployment | `scripts,state` | workerd as **sidecar container** sharing an `emptyDir` with the UDS; sidecar has no network (NetworkPolicy deny-all egress) |
| `ket-jobs` | Deployment | `jobs` | |
| headless Service | — | — | libcluster `Kubernetes.DNS` |
| Ingress | — | — | one hostname; `/i/`, `/f/`, `/c/`, `/ofrep/` → `ket-edge`; everything else (incl. `/ai/`) → `ket-api` (OD-86); TLS terminated here (assumed by P10) |

External: Postgres/AlloyDB or Turso; ClickHouse (Altinity operator; ClickHouse Cloud best-effort, OD-33); S3-compatible bucket; optional Valkey. Small clusters MAY run one Deployment with `KET_ROLES=all` + StatefulSet for WAL.

### 10.3 Backups, durability, upgrades

- Ket backups (R-31, 13): backup plans per instance/org/project/env write self-describing `.ketbak` files (plaintext header with format version, hashes, compression and encryption fields; zstd/gzip; AES-256-GCM with keyring or passphrase keys) to `s3`, `r2` and `hf_bucket` integrations or as a download; restore by scope from the dashboard, the API, `ket backup` and `ket-setup restore`. The native paths below stay documented next to it.
- ClickHouse: `BACKUP ... TO Disk('backups', ...)` to local disk by default via a nightly `ch_maint` job; S3 targets documented (OD-79).
- App DB: SQLite file via `VACUUM INTO` snapshot job; Postgres/AlloyDB via the operator's own tooling (documented, not run by Ket).
- WAL and object storage: on durable volumes; WAL is not replicated (OD-40).
- Upgrades: forward-only migrations at boot (`KET_AUTO_MIGRATE`). No formal support window; security fixes ship when they ship (OD-80).

### 10.4 Config surface

All env vars, validated at boot by `Ket.Config` (NimbleOptions); invalid config = refuse to start with a precise message; redacted dump at `GET /_admin/config` (admin port, owner role).

| Var | Default | Meaning |
|---|---|---|
| `KET_ROLES` | `all` | comma list of `edge,api,query,ai,scripts,jobs,state` (`state` defaults on with `edge` or `scripts`, D19) |
| `KET_PUBLIC_URL` | — | the one public URL (links, OAuth, SDK snippets); ingest and AI share it, routed by path (OD-86) |
| `KET_HTTP_PORT` / `KET_ADMIN_PORT` | 8080 / 9090 | public listener (all paths) / admin listener (metrics, health, config dump) |
| `KET_SECRET_KEY_BASE` | — | 64+ bytes; cookies, token HMAC |
| `KET_ENCRYPTION_KEYS` | — | default keyring for envelope encryption, `kid:base64(32 bytes)` comma list, first = active (§13, OD-25) |
| `KET_KMS_URI` | — | optional KMS/Vault key wrapping instead of the keyring: `awskms://<key-arn>`, `gcpkms://<key-name>`, `vault://<host>/transit/keys/<name>` (§13, OD-25) |
| `KET_APP_DB_URL` / `KET_APP_DB_READ_URL` / `KET_APP_DB_POOL_SIZE` | — / — / 20 | §5 |
| `KET_JOBS_DB_URL` | = app DB | only for spike S1 fallback |
| `KET_ANALYTICS_DB` | `clickhouse` | analytics backend: `clickhouse`, `duckdb` (embedded, single node), `doris` (R-25, 11 §5) or `questdb` (Later, R-48, 29 §15); the `KET_CH_*` vars apply only to `clickhouse` |
| `KET_CH_URL` / `KET_CH_READ_URL` / `KET_CH_CLUSTER` | — | `http(s)://user:pass@host:8123/ket`; cluster name enables `{on_cluster}` |
| `KET_DUCKDB_PATH` / `KET_DUCKDB_MEMORY_LIMIT` / `KET_DUCKDB_THREADS` | `<KET_DATA_DIR>/analytics.duckdb` / 50 % of the memory limit / schedulers online | DuckDB file, `memory_limit`, `threads` (11 §5) |
| `KET_DUCKDB_BACKUPS` | `2` | daily backup copies of the DuckDB file kept in `backups/` next to it, 0 = none (`Ket.Analytics.Jobs.Backup`, 11 §7.2; added in #193) |
| `KET_DORIS_URL` / `KET_DORIS_READ_URL` / `KET_DORIS_HTTP_URL` | — / — / `http://<KET_DORIS_URL host>:8030` | Doris FE over the MySQL protocol (`mysql://user:pass@fe:9030/ket`), optional read FE, Stream Load endpoint (11 §5) |
| `KET_DORIS_USER` / `KET_DORIS_PASSWORD` / `KET_DORIS_REPLICATION` / `KET_DORIS_UDF_URL` | — / — / 1 / `<KET_PUBLIC_URL>/_ket/doris/ket-udf.jar` | replace the URL userinfo; `replication_num` of Ket tables; where BEs fetch the `ket_funnel` UDAF jar (11 §7.6) |
| `KET_QUESTDB_URL` / `KET_QUESTDB_PG_URL` / `KET_QUESTDB_READ_URL` | — / `postgres://<userinfo>@<KET_QUESTDB_URL host>:8812/qdb` / — | QuestDB HTTP endpoint (ILP writes, `/exp` streams, REST), PG wire endpoint for SQL, optional read endpoint (an Enterprise replica) (Later, R-48, 29 §15) |
| `KET_QUESTDB_USER` / `KET_QUESTDB_PASSWORD` / `KET_QUESTDB_PREFIX` | — / — / empty | replace the userinfo of both QuestDB URLs; table-name prefix of every Ket table (QuestDB has one database per server) (29 §15) |
| `KET_QUESTDB_CLIENT_ROWS` / `KET_QUESTDB_TRACE_LOOKBACK_DAYS` | `20000000` / `7` | row cap of the Ket-side fallbacks (client funnel fold, long paths); days a trace-id lookup without a time hint scans (29 §6.5, §10.6) |
| `KET_DATA_DIR` | `/var/lib/ket` (binaries: `$XDG_DATA_HOME/ket` / `~/Library/Application Support/Ket`) | base of the default data paths (app.db, wal/, objects/, geoip/, symcache/, analytics.duckdb) (11 §5) |
| `KET_SECRETS_DIR` | — | directory of one file per secret var (file name = var name), read when the env var is unset; the setup CLI's secrets volume (11 §12) |
| `KET_CH_CANON_FN` | `ket_canon` | name of the canonical-id function the CH migrator creates and every query calls; functions are server-global, so each install sharing one ClickHouse server needs its own (a ClickHouse identifier). As built: set on a migrated install, the boot migrator creates the missing function; an existing one is never re-pointed |
| `KET_CH_USER` | — | replaces the user in `KET_CH_URL(S)`, so credentials need no URL escaping (with `KET_CH_PASSWORD`) |
| `KET_HTTP_ACCEPTORS` / `KET_HTTP_MAX_CONNECTIONS` | 256 / 16384 | public listener acceptor pool and connection cap (02 §6.2) |
| `KET_STORAGE_URL` | `file:///var/lib/ket/objects` | or `s3://bucket?region=&endpoint=` |
| `KET_VALKEY_URL` | — | optional |
| `KET_AI_RESP_CACHE_MB` | 256 | AI exact-match response cache (L1) size per node (04 §8.7) |
| `KET_CLUSTER_STRATEGY` / `KET_CLUSTER_QUERY` / `KET_ERLANG_COOKIE` | `none` (`railway` when Railway is detected and the backends allow several nodes) | `gossip`, `k8s_dns`, `epmd`, `railway` (27 §12); on Railway an unset cookie is derived from `KET_SECRET_KEY_BASE` |
| `KET_SETUP_TOKEN` / `KET_RAILWAY_TEMPLATE` | — / — | a preset one-time setup token, valid until the first admin exists (the Railway template generates it; 27 §28.5); the Railway template and revision an install was deployed from (27 §28.7) |
| `KET_DIST_PORT` | — (OTP default range); 9100 with the `railway` strategy | fixed Erlang distribution listen port (27 §12.3) |
| `KET_RAILWAY` / `KET_RAILWAY_TOKEN` / `KET_RAILWAY_API_URL` | `auto` / — / `https://backboard.railway.com/graphql/v2` | Railway detection (`off` disables it), bootstrap token stored as the instance connection on first boot (env or `KET_SECRETS_DIR`), the Railway GraphQL endpoint (27 §4, §5, §21) |
| `KET_CLOUDFLARE_API_URL` / `KET_LOGPUSH_MAX_BODY_MB` | `https://api.cloudflare.com/client/v4` / 100 | Cloudflare REST and GraphQL (`/graphql`) base URL (tests point it at the fake); largest decompressed Logpush request body accepted on `/logpush/v1/*` (28 §10.3, §22) |
| `KET_CLOUDFLARE_ITEMS_PER_MIN` / `KET_CLOUDFLARE_DEDUPE_S` | 200000 / 900 | spans or logs per minute a Cloudflare destination takes unless it sets its own `items_per_min`; how long a stored request is remembered to drop its repeat (0 = off) (28 §5) |
| `KET_CLOUDFLARE_MAX_DESTINATIONS` / `KET_CLOUDFLARE_MAX_INSTALLS` / `KET_CLOUDFLARE_API_TIMEOUT_MS` | 50 / 10 / 15000 | destinations per env; `cloudflare` installs per org that `cloudflare.connect` creates; timeout of one Cloudflare API call (28 §23) |
| `KET_CLOUDFLARE_TOKEN_CHECK_TIMEOUT_MS` / `KET_CLOUDFLARE_TOKEN_WARN_DAYS` / `KET_CLOUDFLARE_API_MAX_PAGES` | 30000 / 7 / 20 | time limit of one whole token check; days before a token's expiry that its connection shows `degraded`; pages read of one Cloudflare list (28 §7) |
| `KET_CLOUDFLARE_MAX_ACCOUNTS` / `KET_CLOUDFLARE_MAX_SERVICES` / `KET_CLOUDFLARE_FLUSH_S` / `KET_CLOUDFLARE_JOIN_WINDOW_S` | 20 / 200 / 60 / 120 | accounts per connection; workers in one destination's `service_map`; how often delivery counters are written; how far a Worker's spans and log rows may be from the request they join by ray id (28 §13.5, §20, §23) |
| `KET_LOGPUSH_MAX_LINES` / `KET_LOGPUSH_TIMEOUT_S` / `KET_LOGPUSH_EDGE_ROWS_PER_S` / `KET_LOGPUSH_MAX_JOBS` / `KET_LOGPUSH_MAX_RATIO` / `KET_LOGPUSH_MAX_ANNOTATIONS` / `KET_LOGPUSH_UPLOAD_INTERVAL_S` | 500000 / 120 / 500 / 50 / 200 / 50 / 30 | lines of one Logpush upload; seconds an upload may take; edge requests without a kept trace stored per second and env; Logpush jobs per env; decompressed to compressed size above which an upload is refused; annotations per chunk of 2,000 lines; `max_upload_interval_seconds` of Ket's jobs (28 §22) |
| `KET_CLOUDFLARE_SILENCE_AFTER_S` / `KET_CLOUDFLARE_FIRST_DELIVERY_H` | 1800 / 24 | seconds without a delivery after which a Cloudflare destination counts as silent unless it sets its own (0 = never); hours after which one that never got data shows a checklist (28 §9) |
| `KET_CLOUDFLARE_MAX_WORKERS` / `KET_CLOUDFLARE_METRICS_CATCHUP_H` / `KET_CLOUDFLARE_RETIRED_KEEP_DAYS` | 200 / 24 / 30 | tracked workers per connection; hours of worker metrics read after a pause; days before a retired worker monitor is deleted (28 §15, §23) |
| `KET_CLOUDFLARE_SCRIPTS_EVERY_S` / `KET_CLOUDFLARE_MAX_TRAFFIC_ZONES` | 900 / 50 | seconds between two reads of an account's worker list; zones with traffic metrics per connection (28 §15, §23) |
| `KET_CLOUDFLARE_CRASHES` / `KET_CLOUDFLARE_EXCEPTION_WAIT_S` / `KET_CLOUDFLARE_CRON_GRACE_S` / `KET_CLOUDFLARE_USAGE_EVERY_S` | true / 60 / 600 / 3600 | uncaught worker exceptions become crash occurrences; seconds one known only by its outcome waits for its message and stack; seconds a cron run may take to reach Ket before it is missed; seconds between two usage reads (28 §19) |
| `KET_CLOUDFLARE_RESTRICT_IPS` | false | the bound keys of Cloudflare destinations and Logpush jobs work only from Cloudflare's published addresses (28 §19 idea 11) |
| `KET_WAL_DIR` / `KET_WAL_MAX_BYTES` | `/var/lib/ket/wal` / 20 GiB | §6.3 |
| `KET_FORWARD_MAX_LAG_S` / `KET_FORWARD_MAX_LAG_BYTES` | 900 / 512 MiB | how far an OTel forwarding destination may be behind on a node before its oldest items are dropped (21 §5.2) |
| `KET_FORWARD_PENDING_BYTES` / `KET_FORWARD_STATS_DAYS` | 16 MiB / 7 | telemetry one forwarder (destination and environment) keeps in memory while its destination is slow or away; days the forward rules' counts are kept (21 §5.2) |
| `KET_DRAIN_DELAY_MS` | 5000 | on SIGTERM, how long a release node stays up refusing new ingest with readiness down before it stops (08 §6; keep it under the orchestrator's grace period) |
| `KET_WORKERD_BIN` / `KET_WORKERD_PROCS` / `KET_WORKERD_MEMORY_MAX` | `workerd` on `PATH` (the image bundles it) / **1** (OD-74) / 1 GiB | workerd binary, processes per scripts node, cgroup `memory.max` per process |
| `KET_GEOIP_DB` / `KET_GEOIP_ASN_DB` | `/var/lib/ket/geoip/dbip-city-lite.mmdb` / `/var/lib/ket/geoip/dbip-asn-lite.mmdb` (DB-IP City Lite / ASN Lite, CC BY 4.0, attribution in `NOTICE`) | mmdb paths, reloaded when the file changes; a MaxMind GeoLite2/GeoIP2 City / ASN mmdb is accepted (OD-35); no file = no geo and no datacenter-ASN bot signal (02 §3.4, §3.5) |
| `KET_SMTP_URL` | — | dashboard emails + messaging (v1). As built (#88): crash alert email, `smtp://[user:pass@]host[:port][?from=address]` (STARTTLS when offered) or `smtps://` |
| `KET_TELEMETRY_OTLP_ENDPOINT` | — | export Ket's own traces (#125); per-env export of customer-facing data is an `otlp` integration (12 §6.3) |
| `KET_TELEMETRY_SAMPLE_RATIO` / `KET_TELEMETRY_AI_SAMPLE_RATIO` | 0.01 / 0.001 | head sampling of Ket's own root traces (parent-based): API, MCP, jobs and the rest / AI proxy `/ai/`; ingest, flag and computed edge requests and admin-port probes are never traced per request (08 §8.2, #125) |
| `KET_LOG_FORMAT` / `KET_LOG_LEVEL` | `json` / `info` | |
| `KET_INGEST_MAX_INFLIGHT` / `KET_INGEST_TRUSTED_PROXIES` / `KET_INGEST_SKEW_THRESHOLD_MS` | 4096 / — / 60000 | 02 §6.3, §6.5; `KET_INGEST_TRUSTED_PROXIES` is a deprecated alias of `KET_TRUSTED_PROXIES` (R-30) |
| `KET_TRUSTED_PROXIES` | — | CIDRs and presets (`cloudflare`, `fastly`, `cloudfront`, `vercel`, `akamai`, `private`, `railway` (27 §9.1)) whose forwarding headers the whole public listener honours; the admin setting `proxy` adds to it with hot reload (12 §3) |
| `KET_CLIENT_IP_HEADERS` / `KET_GEO_HEADERS` / `KET_GEO_SOURCE` | `auto` / `auto` / `headers_then_geoip` | client IP header order; CDN geo header mapping (`off`, `cloudflare`, `vercel`, `cloudfront`, `fastly`, `custom`); geo precedence (`geoip`, `headers`) (12 §3.3–§3.4) |
| `KET_GEO_CUSTOM_HEADERS` | — | the `custom` geo mapping: `field=header` pairs (`country_code`, `region_code`, `region`, `city`, …); `KET_INGEST_REGION_HEADER` / `KET_INGEST_REGION_SUBDIVISION_HEADER` stay its country and subdivision (12 §3.4, added in #231) |
| `KET_PROXY_RANGES_AUTO_UPDATE` | `true` | daily refresh of the preset IP ranges from Cloudflare, Fastly and AWS; `false` uses the bundled snapshot (12 §3.2) |
| `KET_BACKUP_STAGING_DIR` / `KET_BACKUP_TARGET` | `<KET_DATA_DIR>/backups` / — | backup staging (download and local backups, deferred first parts, `VACUUM INTO` copies); default destination URL of `ket backup` (13 §9, §22) |
| `KET_BACKUP_ACCESS_KEY_ID` / `KET_BACKUP_SECRET_ACCESS_KEY` / `KET_BACKUP_PASSPHRASE` | — | credentials and passphrase for the `ket backup` commands on a stopped instance (env or `KET_SECRETS_DIR`, never argv; 13 §9) |
| `KET_RENDER_FONTS_DIR` / `KET_RENDER_MAX_CONCURRENCY` | — / 2 | extra fonts for server-rendered exports; as built (#424) `.ttf` files used for characters the bundled Inter fonts lack in legal PDFs (≤ 8 MiB per render); concurrent export renders per node on the sandbox pool (15 §6.3, R-33) |
| `KET_LEGAL_TEMPLATE_MAX_KB` / `KET_LEGAL_PDF_MAX_MB` | 256 / 25 | largest body of one legal template (1..4096 KiB) and largest PDF `legal_documents.create_from_pdf` takes (1..100 MiB) (22 §26, #424) |
| `KET_LEGAL_PAGES_PER_SECOND` | 20 | reads of the public legal pages per second and client address (1..10000), burst ten times that; their forms share the data request limit (22 §13.4, #425) |
| `KET_LEGAL_ASSIST_MAX_KB` / `KET_LEGAL_ASSIST_MAX_PAGES` / `KET_LEGAL_ASSIST_DOCX_MAX_MB` / `KET_LEGAL_ASSIST_PER_MINUTE` / `KET_LEGAL_ASSIST_TIMEOUT_S` | 400 / 500 / 16 / 10 / 300 | the legal helper `legal_assist.run` (22 §17, #429): longest text of one document sent to the model (1..4096 KiB), most pages of a PDF (1..10000), most a DOCX's text parts may unpack to (1..64 MiB), calls per member and minute (1..1000), how long one model answer may take (10..1800 s) |
| `KET_EXTERNAL_HOOK_MAX_BYTES` / `KET_EXTERNAL_HOOK_CTX_TTL_S` / `KET_EXTERNAL_HOOK_MAX_TIMEOUT_MS` | 262144 / 900 / 30000 | external script deliveries (12 §5.3): largest request body, life of the single-use `ctx_url` of a cut ctx (seconds), longest `external.timeout_ms` |
| `KET_GIT_TEST_MAX_CASES` | 200 | most cases in the `ket.tests.json` of one script (14 §7.5, #269) |
| `KET_MAINTENANCE` | `0` | `1` boots the node in instance maintenance mode (13 §8.6) |
| `KET_TRACES` / `KET_TRACES_MAX_PER_S` | `on` / 200 | request recording kill switch; kept request traces per second per node (13 §13, §20.3) |
| `KET_MEMORY_PROFILE` | `default` | Later (#279): `small` selects lazy role start, smaller pools and buffers for single-node installs |
| `KET_OTLP_GRPC_PORT` | — (off) | OTLP gRPC listener (Cowboy, `grpc_server`); OTLP/HTTP is always on the public port under `/otlp/v1/*` (12 §6.2) |
| `KET_KRM_BIN` / `KET_KRM_DIST_DIR` / `KET_KRM_SOCKET` | `krm` of the image's platform under `/opt/ket/krm/` / `/opt/ket/krm` / `<KET_DATA_DIR>/krm/krm.sock` | the KRM binary the self-monitor runs, the directory of per-platform binaries served at `/krm/v1/download`, and the local UDS listener for the self-monitor (26 §10, §11.4, R-45) |
| `KET_KRM_IMAGE` / `KET_KRM_DOWNLOADS_PER_HOUR` | — / 60 | the KRM image named in the docker install command (the Ket image is built with it); KRM binaries one client address may download an hour (1..100000) (26 §11.4) |
| `KET_INGEST_SYNC_HOOK_MAX_MS` | 1000 | how long ingest waits for sync event hooks before the 200 (02 §6.9, 03 §6.3) |
| `KET_INGEST_REGION_HEADER` / `KET_INGEST_REGION_SUBDIVISION_HEADER` | — | consent region from a trusted proxy's geo header, e.g. `cf-ipcountry` / `cf-region-code` (02 §6.5) |
| `KET_WAL_FSYNC` | `group` | `group`, `interval_10ms`, `none` (02 §6.9; `none` logs a boot warning: acks are not durable) |
| `KET_GEOIP_AUTO_UPDATE` | `true` | monthly DB-IP Lite refresh (`Ket.Ingest.Jobs.RefreshGeoIP`, jobs node) of the files at the default paths; a custom path is never overwritten |
| `KET_SCRIPTS_MAX_INFLIGHT` / `KET_SCRIPTS_MAX_ISOLATES_PER_PROC` / `KET_SCRIPTS_SANDBOX_PROCS` | 256 / 128 / 1 | 03 §3 |
| `KET_SCRIPTS_ALLOW_HTTP` | `false` | allow plain `http://` egress from scripts (03 §5.5) |
| `KET_SCRIPTS_GROUPING` / `KET_SCRIPTS_PREWARM` / `KET_SCRIPTS_PREWARM_MAX_ISOLATES` | `on` / `auto` / 64 | request script grouping kill switch (`off` wins over every setting); prewarming `on`, `off` or `auto` (on except with `KET_MEMORY_PROFILE=small`); isolates per workerd process that prewarming may load (17 §7.7, §8.5, R-36) |
| `KET_SCRIPTS_WAL_HOOK_MAX_BYTES` / `KET_SCRIPTS_WAL_HOOK_MAX_LAG_S` | 2 GiB / 3600 | hook WAL consumer budget (D16) |
| `KET_HOOK_CACHE_MAX_MB` | 64 | node-local cache of hook results with `deps` (03 §6.4, R-27) |
| `KET_PLUGINS_ENABLED` / `KET_PLUGINS_DIR` | `true` / — | Elixir hook modules loaded dynamically by admins (OD-08, 03 §13); `false` turns the feature off |
| `KET_TSC_BIN` / `KET_ESBUILD_BIN` | bundled (`/opt/tsc/lib/tsc`, `esbuild` on `PATH`; elsewhere `tsc` / `esbuild` on `PATH`) | script build (03 §9.2); without tsc the advisory type-check is skipped with an info diagnostic |
| `KET_TAILWIND_BIN` / `KET_UI_VENDOR_DIR` / `KET_UI_COMPILE_CONCURRENCY` | bundled (`tailwindcss` 4.3.5 standalone on `PATH`) / `/opt/ket/ui-vendor` / 2 | UI Kit compiler (19 §6): the Tailwind v4 binary, the vendored library allow-list with its lock, compiles at once per node |
| `KET_UI_NPM_REGISTRY` | `https://registry.npmjs.org` | the npm registry that ui_kit.vendor_add downloads admin-vendored UI packages from (19 §5); compiles never use it |
| `KET_ESM_URL` | `https://esm.sh` | npm imports of script builds (03 §9.2 step 2, OD-76); a self-hosted esm.sh for air-gapped installs |
| `KET_CONNECTORS_ALLOW_LOCAL_FILES` | `false` | SQLite connector files (03 §12) |
| `KET_WORKERD_MODE` | `process` (the image and compose set `nocgroup`) | `process`, `sidecar` (k8s, accepted once the Helm chart lands), `nocgroup` (no cgroup delegation; the non-root image) |
| `KET_WEBHOOKS_ALLOW_PRIVATE_NETWORK` | `false` | outbound webhooks may reach RFC 1918 / CGNAT / ULA targets; loopback and metadata stay blocked (§13) |
| `KET_EXPORTS_ALLOW_PRIVATE_NETWORK` | `false` | batch export destinations (02 §12.1) may be RFC 1918 / CGNAT / ULA hosts, e.g. a MinIO on the same network; loopback and metadata stay blocked (§13) |
| `KET_GRAFANA_IMPORT_MAX_KB` / `KET_GRAFANA_IMPORT_TIMEOUT_MS` | `8192` / `15000` | Grafana dashboard JSON imported from a URL (26 §19.2): the largest file read and how long Ket waits for it |
| `KET_SOURCE_URL` | — (not shown) | AGPL §13 source link of the running build (08 §9.8): `GET /api/v1/instance` `source_url`, login page, dashboard footer. Added (Milestone B, #98): no upstream default yet, unset hides the link |
| `KET_DOCS_URL` | `<KET_PUBLIC_URL>/docs` | base of the bundled markdown docs for error `type` URLs and UI links (R-4, OD-75) |
| `KET_DOCS_UPSTREAM` | — | URL of the `ket-docs` container; set → `/docs/` is streamed to it, unset → raw bundled markdown (R-50, 30 §13); `ket-setup` sets it from `[docs]` |
| `KET_DOCS_PUBLIC_URL` | baked at release build (empty when none) | the public docs site: agent docs source `public`, version links, bundle source (30 §14.4) |
| `KET_DOCS_MCP` | — (off) | agent docs MCP: `instance` (`<KET_DOCS_UPSTREAM>/docs/mcp`), `public` or an `https://` URL; answers fall back to the local tree (30 §14) |
| `KET_DOCS_AUTO_REFRESH` / `KET_DOCS_BUNDLE_URL` | `off` / derived | refresh the local docs bundle of this release line `off`, `daily` or `weekly`; where refresh reads `index.json` (default: the upstream container, else the public site; 30 §14.3) |
| `KET_PEERING_REQUESTS` / `KET_INSTANCE_NAME` | `off` / host of `KET_PUBLIC_URL` | whether other Ket instances may ask for a pairing (also live instance settings; a dashboard window opens it for a while), and the name they see (21 §8.3) |
| `KET_PEERING_WINDOW_S` / `KET_PEERING_REQUEST_TTL_S` / `KET_PEERING_REQUESTS_PER_HOUR` / `KET_PEERING_MAX_PENDING` | 1800 / 86400 / 10 / 50 | pairing: length of an opened window, life of a request and of an unclaimed approval, requests per address and hour, requests waiting on the instance (21 §8.3) |
| `KET_PEERING_POLL_S` / `KET_PEERING_HANDSHAKE_S` / `KET_PEERING_TIMEOUT_MS` | 5 / 3600 / 10000 | local side: poll of a pairing, repeat of the handshake, timeout of a call to a peer (21 §8.3–§8.4) |
| `KET_PEERING_MAX_ANSWER_MB` / `KET_PEERING_MAX_HELLO_KB` / `KET_PEERING_ALLOW_HTTP` | 32 / 256 / `false` | local side: largest answer of a peer (its whole Op list) and largest handshake answer; plain http outside the private network (21 §8.4) |
| `KET_PEERING_POLLS_PER_MIN` / `KET_PEERING_KEEP_DAYS` / `KET_PEERING_MAX_GRACE_DAYS` | 60 / 90 / 30 | remote side: pairing calls per address and minute, life of decided requests, longest rotation grace (21 §8.2–§8.3) |
| `KET_PEERING_CALL_TIMEOUT_MS` | 60000 | local side: timeout of a query, export page or Op call to a peer (21 §9) |
| `KET_PEERING_SYNC_PAGE` / `KET_PEERING_SYNC_OVERLAP_S` | 5000 / 600 | local side: rows per page of a sync, how far a run reads back (21 §9.2) |
| `KET_PEERING_RECONCILE_H` / `KET_PEERING_RECONCILE_DAYS` | 24 / 7 | local side: how often the hourly counts are compared, how many days back (21 §9.2) |
| `KET_PEERING_DSR_LOG_DAYS` | 365 | remote side: how long tombstones of erased subjects are kept for peers (21 §9.2) |
| `KET_AUTO_MIGRATE` | `true` | run app-DB/CH migrations at boot (08 §6) |
| `KET_STOP_ON_ROLE_FAILURE` | `true` | stop the BEAM (exit 1) when the role keeper gives up on a role, so the restart policy starts a fresh node (§12) |
| `KET_PHONE_HOME` | `off` | opt-in anonymous usage ping (08 §9.5) |
| `KET_CH_OVERRIDE_DICT_MAX_BYTES` | 1 GiB | identity override dictionary budget (02 §8.4) |
| `KET_AI_CATALOG_SYNC` | `true` | model catalog sync (04 §6.1) |
| `KET_CRASH_SPOOL_MAX_BYTES` / `KET_CRASH_PIPELINE_INFLIGHT` | 5 GiB / auto | crash blob spool and pipeline concurrency (06 §2.3) |
| `KET_CRASH_SPOOL_RETENTION_S` | 604800 (7 days) | age after which the spool janitor deletes spooled attachments (06 §2.3) |
| `KET_QUERY_TIMEOUT_S` / `KET_QUERY_MEMORY_MAX_BYTES` | 30 / 2000000000 | time and memory of one statement of the analytics read pool (§6.2; 5–600 s, 0.1–1000 GB; #616) |
| `KET_SESSION_TTL_DAYS` / `KET_OAUTH_REFRESH_TTL_DAYS` | 14 / 30 | how long a dashboard session and an unused MCP grant last (06 §5; 1–365; #616) |
| `KET_CRASH_ATTACHMENT_RETENTION_DAYS` / `KET_DEBUG_ARTIFACT_RETENTION_DAYS` | 30 / 180 | crash attachments (1–365) and debug artifacts unused for this long (1–3650) are deleted (06 §2; #616) |
| `KET_AI_CONVERSATION_RETENTION_DAYS` / `KET_JOB_HISTORY_RETENTION_DAYS` | 90 / 30 | ended AI conversations (1–3650) and discarded Oban jobs, script dead letters included (1–365) (04, §7.5; #616) |
| `KET_WEBHOOK_DELIVERY_RETENTION_DAYS` / `KET_WEBHOOK_DISABLE_AFTER_DAYS` | 30 / 5 | delivery rows kept (1–365); failing days before an endpoint is turned off (1–90) (08 §3.3; #616) |
| `KET_UPLOAD_MAX_MB` | 200 | largest audience list or ad spend file (1–2048; #616) |
| `KET_SYMBOLIZER_MEMORY_MAX` / `KET_SYMBOLIZER_THREADS` / `KET_SYMCACHE_MAX_BYTES` | 1.5 GiB / 2 / 10 GiB | `ket-symbolizer` sidecar (06 §2.5.2, re-based to the 4 vCPU reference node, OD-39); as built (#86) `KET_SYMCACHE_MAX_BYTES` caps the caches the sidecar keeps mapped |
| `KET_SYMBOLIZER_BIN` / `KET_SYMBOLIZER_MODE` / `KET_SYMCACHE_DIR` | `ket-symbolizer` / `process` / `/var/lib/ket/symcache` | sidecar binary (path or name on PATH), `process` or `nocgroup` (the image sets `nocgroup`, as for workerd), work dir for artifact processing (added #86) |
| `KET_ALLOW_INSECURE_DB` | `0` | allow non-TLS app-DB URLs (06 §5.8) |
| `KET_MCP_PROFILE` / `KET_MCP_PUBLIC_DOCS` | `full` / `false` | MCP tool profile (`docs-only` serves only the bundled markdown docs, OD-71, 07 §7) |
| `KET_AGENT_PROVIDER_<NAME>` | — | agent model credentials; Fast/Smart model mapping lives in settings (OD-66, 07 §5.2) |
| `KET_DEV_AI` / `KET_CH_PASSWORD` | — | mock provider switch (dev and CI agent evals on recorded fixtures, OD-72); CH password when not in `KET_CH_URL` |

Per-org/project/env settings live in the DB `settings` columns, never env vars.

[added] Boot preflight (`Ket.Config.preflight/2`, prod only) refuses to start when: an `edge` node's `KET_WAL_DIR` is not an absolute writable directory; `KET_GEOIP_DB` / `KET_GEOIP_ASN_DB` exist but are not readable regular files (missing is fine: lookups return nothing until the file appears); a `scripts` node with the runtime on has a `KET_WORKERD_BIN` that is neither an executable path nor a name on `PATH`. `deploy/compose/.env.example` lists every var with its default (a test keeps it complete) and compose passes `.env` through `env_file`.

Open questions — none. Answered: Docker only, no single binary (OD-85), amended by R-25 (single-file binaries and the setup CLI, 11 §11–§12); image `ghcr.io/<org>/ket` (OD-83).

Risks
- workerd inside the main container (compose) means a workerd crash loop shares the container's resources; cgroups (MuonTrap) need a writable cgroup subtree, which some Docker setups do not delegate. Fallback: `KET_WORKERD_MODE=nocgroup` (no per-process cgroup limits; the container's own limits and the watchdog remain) + a warning on boot.

---

## 11. Performance budgets and perf engineering

### 11.1 Global budget table

Reference hardware (OD-39): **1 node = 4 vCPU (modern x86-64 or Graviton), 8 GB RAM, NVMe**. Headline numbers are for **one Ket node** (`KET_ROLES=all`) with ClickHouse on a separate host of the same size; cluster-topology numbers are published alongside (OD-38). Numbers are per node unless stated, measured at the server (excludes client network). Every row has a benchmark id; CI gates use these numbers.

Re-basing from the earlier 8 vCPU / 16 GB reference: CPU-bound throughput was halved; latencies at that throughput, per-core rates, flush- or timer-bound rows and client-side rows are unchanged; ClickHouse rows were re-based from a 16 vCPU to a 4 vCPU ClickHouse host. **Rows marked (est.) are estimates until the first `bench-load` run on the reference hardware confirms them**; the confirmed values replace them in this table and in `docs/performance.md`.

| # | Path | Throughput | p50 | p99 | Memory | Design lever | Bench id |
|---|---|---|---|---|---|---|---|
| P1 | Ingest accept (packed, 50 events/req, no sync event hooks) | 100k events/s, 2k req/s (est.) | 2 ms | 10 ms | ≤ 1 GB RSS under load | plain Plug, ETS auth, Rust NIF decode, WAL group commit | `k6/ingest_packed`, `bench/wire_decode` |
| P2 | Ingest accept (JSON, 1 event/req) | 15k req/s (est.) | 1.5 ms | 8 ms | same | same | `k6/ingest_json` |
| P3 | Ingest → queryable in CH | — | 2 s | 5 s | — | 1 s / 100k row flush | `e2e/freshness` |
| P4 | CH insert throughput (1 CH node, 4 vCPU / 8 GB) | ≥ 150k rows/s (est.) | — | — | — | large RowBinary batches, ≤ 2 inserts/s/table/node | `bench/ch_insert` |
| P5 | Wire decode (`ket_wire` Rust NIF) | ≥ 1.5M events/s/core | — | — | — | single pass over the frame, no per-field term allocation until the RowBinary output | `bench/wire_decode` |
| P6 | Flag eval API (no sync hook, 20 flags) | 25k req/s (est.) | 0.5 ms | 3 ms | snapshot ≤ 50 MB for 10k envs | compiled rules in ETS, profile cache in shard | `k6/flags_eval`, `bench/flag_eval` |
| P7 | Flag local eval in server SDK (OD-50) | — | 2 µs/flag | 10 µs/flag (40 µs Python/Ruby) | rules payload ≤ 256 KB gz/env | precompiled rule JSON, murmur3 bucketing | SDK bench suites |
| P8 | Config propagation (mutation → all nodes) | — | 100 ms | 1 s | — | PubSub + 10 s anti-entropy | `e2e/config_propagation` |
| P9 | AI proxy added latency (non-streaming, excl. provider) | 2.5k req/s (est.) | 2 ms | 10 ms | ≤ 64 KB/stream | ETS budgets, no body buffering | `k6/ai_proxy_mock` |
| P10 | AI proxy TTFT overhead (streaming; TLS terminated at the LB, OD-59) | 10k concurrent streams (est., S-AI-1 re-measures on 4 vCPU) | 1 ms | 5 ms | ≤ 64 KB/stream | chunk pass-through, incremental usage parse | `k6/ai_stream_mock` |
| P11 | Script invoke overhead (warm, trivial hook) | 2.5k inv/s per workerd process; default 1 process (est.) | 0.8 ms | 5 ms | ≤ 1 GiB per workerd proc | UDS keep-alive, ctx in body, LOADER cache | `runtime/bench/invoke` |
| P12 | Script cold load (version not in process) | — | 15 ms | 50 ms | — | content-addressed bundle, pre-warm on deploy | `runtime/bench/cold` |
| P13 | Bridge call round trip | 25k calls/s (est.) | 0.2 ms | 1.5 ms | — | UDS HTTP, ETS-backed ops | `runtime/bench/bridge` |
| P14 | User KV get / CAS (owner node) | 50k ops/s (est.) | 20 µs local / 300 µs remote | 2 ms | ≤ 1 KB/user hot entry | owner shard ETS, batched flush | `bench/user_kv` |
| P15 | Query: trends 30 d on 100M events (1 CH node, 4 vCPU / 8 GB) | 5 concurrent (est.) | 1 s (est.) | 5 s (est.) | CH `max_memory_usage` 2 GB | sort key `(env_id, event, date)`, materialized props | `bench/query_fixtures` |
| P16 | Query compile (`Ket.Query`) | — | 0.3 ms | 2 ms | — | pure functions, cached plans | `bench/query_compile` |
| P17 | Cached insight hit | — | 3 ms | 20 ms | Cachex ≤ 512 MB | result cache | `k6/query_cached` |
| P18 | App API (CRUD, `/api/v1`) | 1k req/s (est.) | 10 ms | 50 ms | — | ETS sessions/keys, small tx | `k6/api_crud` |
| P19 | Crash ingest (5 KB event + grouping) | 1.5k/s (est.) | 5 ms | 25 ms | — | fingerprint in edge, symbolication async | `k6/crash_ingest` |
| P20 | Symbolication (source map, JS) | 100/s per jobs node (est.) | 100 ms | 2 s | map cache ≤ 1 GB | parsed map LRU | `bench/symbolicate` |
| P21 | Dashboard SPA (desktop only, OD-16) | — | LCP ≤ 1.2 s (cached), ≤ 2.5 s cold on Fast 4G | route change ≤ 100 ms | initial JS ≤ 250 KB gz | route-level code split, TanStack Query prefetch | Lighthouse CI (desktop preset), Playwright traces |
| P22 | Live event tail to dashboard | 1k events/s per viewer (sampled above) | 200 ms | 1 s | — | PubSub sampled stream | `e2e/tail` |
| P23 | Node idle footprint (no workerd) | — | — | — | ≤ 350 MB RSS | lazy snapshot load | `e2e/footprint` |
| P24 | Node boot → ready | — | 5 s | 15 s | — | lazy envs, eager top-N | `e2e/boot` |
| P25 | Oban throughput | PG ≥ 2.5k jobs/s (est.), SQLite ≥ 500 jobs/s | — | — | — | — | `bench/oban` |
| P26 | SDK browser bundle | — | core ≤ 16 KB gz (raised from 12 KB to 14 KB on 2026-11-22 and to 16 KB on 2026-11-24, owner), + flags ≤ 4 KB, + feedback widget lazy | — | — | tree-shaking, packed format | size-limit in CI |
| P27 | Identify / merge processing | ≥ 10k identify ops/s per env, ≥ 25k/s per node (est.) | 1 ms | 10 ms (notify → override written to batcher) | identity hot map ≤ 1M entries/node | identity owner partitioned by `phash2(anonymous_id, 32)` within the env (02 §8.3); over a partition's 10k mailbox bound → shed to the 5-min reconcile job (merge delayed, never lost) with `ket_identity_shed_total` | `bench/identify` |
| P28 | Event-hook dispatch at owner (dedupe + counter + ctx build) | 50k events/s per node (est.) | 15 µs | 100 µs | uuid LRU ≤ 4,096 per hot user | serialized per user in the shard partition | `bench/dispatch_events` |
| P29 | API key authenticate + grant check (50 grants, CIDR check, R-19) | — | 1 µs | 2 µs (est.) | grants compiled into the ETS key row | `%{perm_prefix => [grant]}` lookup, precompiled globs and CIDRs | `bench/authz.exs` |

Not halved, and why: P5 is per core; P3, P8, P24 are timer- or flush-bound; P7, P21, P26 run on the client; P12, P16, P17 are single-request latencies; P10 is bounded by memory per stream (10k × 64 KB = 640 MB of 8 GB) and owner-confirmed (OD-59), but its per-chunk CPU on 4 vCPU is the least certain number in this table; P23 is a footprint; SQLite Oban is single-writer and disk-bound.

Rule: a subsystem plan MAY tighten these but MUST NOT loosen them without owner sign-off recorded in that plan's Open questions.

### 11.2 Design rules that make the budgets achievable

1. No app-DB or CH round trip on P1/P2/P6/P9/P10 request paths (ETS only; shard calls allowed with 5 ms deadline + fallback).
2. No JSON on internal hot paths where binaries suffice (WAL holds RowBinary; packed format decodes straight to RowBinary iodata where possible).
3. Every queue is bounded and every bound has a shed policy (429/503, drop-with-counter, or durable spill).
4. Every outbound call has a deadline; deadlines propagate (`ket-deadline-ms`).
5. Hot GenServers are sharded by `phash2` across schedulers; no single-process bottleneck on the ingest path.
6. Refc binaries (> 64 bytes, shared heap) are not held in long-lived process state beyond the batch window, to avoid binary leaks; batchers hibernate after flush.

### 11.3 Benchmarking and gates

- **Micro (Benchee)**: `server/bench/<id>.exs`, fixed inputs from `bench/fixtures`, `mix ket.bench <id> --json` → results committed as baseline on `main` (artifact store). PR gate: median regression > 10 % or p99 regression > 20 % fails, after 3 repeated runs.
- **Load (k6)**: scenarios in `bench/k6/`. Packed payloads are pre-generated (k6 posts binary bodies). Mock LLM provider (`bench/mock-provider`, a tiny Elixir/Bandit app that streams fixed tokens with configurable latency) so P9/P10 measure Ket only. Nightly on fixed hardware against compose; thresholds encoded in each scenario (`thresholds: { http_req_duration: ['p(99)<10'] }`) and mirrored from §11.1.
- **Soak**: weekly 6 h at 70 % of P1 capacity; gates: RSS growth < 5 %, no WAL growth, no mailbox > 10k.
- **Chaos** (v1): kill CH for 10 min during load (WAL absorbs, no data loss), kill the workerd process (hooks degrade per class; with the default single process this is the whole node's runtime), partition a node (anti-entropy converges ≤ 15 s), `hook_sleeps_15min` (ingest p99 unchanged for `.background` hooks; sync event hooks fail open at their deadline) and `dup_batch_two_nodes_plus_replay` (03 §17).
- **Topology suite** (v1 gate, nightly): k6 scenarios for P6/F3b/C1/C2/P14/P27 on the 3-pod Helm topology (edge, api, scripts separate) with remote shard owners.
- **Profiling toolbox**: `:observer_cli` + `recon` in prod (admin-port remote shell, audited), `eflambe`/`perf` with `+JPperf true` for flame graphs, `:telemetry` spans everywhere, CH `system.query_log` digest per release, Chrome DevTools/Lighthouse traces for the SPA.
- **Telemetry**: every Op and hot path emits `[:ket, <context>, <action>, :start | :stop | :exception]`; Prometheus metrics `ket_<context>_<name>_<unit>` on admin port; OpenTelemetry traces optional (OTLP).
- **Perf report**: each release updates `docs/performance.md` with the budget table and measured values on the reference hardware (R-4, OD-39).

### 11.4 Native offload rule (R-17)

Rust moves are decided by measurement, not by taste. A path moves to a NIF only when **all** hold:
1. It has a budget row and its harness misses it on the reference runner, **or** a CPU profile at reference load shows it ≥ 10 % of node CPU.
2. It is a pure function of bounded input: no I/O, no callbacks into the BEAM, no state shared with Elixir.
3. The Rust version is ≥ 3× faster **including** NIF call and term construction, in the same harness.
4. The Elixir implementation stays in `test/support` as the differential-test oracle (StreamData), not as a production fallback: one production path, as OD-34.

Exception: new numeric kernels above ~10⁷ flops per call with no Elixir version (behavior vectors: batch scoring, PCA, k-means++, 02 §9.6) are written in Rust directly. Untrusted complex formats (minidumps, debug files) go to sidecars (06), never a NIF.

Where it lives: `server/native/ket_wire` keeps the wire codec (its audited dependency set is unchanged, 02 §4.14). Everything else goes to `server/native/ket_native` (module `Ket.Native`, own Boundary context with `exports: []`, called only through wrappers in the owning contexts such as `Ket.Behavior.Kernels` and `Ket.Ingest.Geo.Native`). Same rules as `ket_wire`: `#![forbid(unsafe_code)]`, `panic = "unwind"`, `cargo deny` with licenses limited to MIT/Apache-2.0/BSD/ISC/Zlib/Unicode, `cargo audit`, `clippy -D warnings`, fuzz targets for every parser; built in the Docker image and by `scripts/dmix` on Windows. Work ≤ 1 ms runs on the normal scheduler, larger work on `DirtyCpu`, chunked so one call is ≤ 100 ms and the Elixir caller loops (cancellable); inputs and outputs are binaries of packed `f32`, never float lists.

Candidates (each gets a harness `server/bench/native/<name>.exs` with fixtures in `bench/fixtures/native/`, run by `just bench native`, and a Part 1 decision row "pending measurement" in 10-decisions; nothing moves before a developer runs the harness):

| Path | Today | Rust option | Move when |
|---|---|---|---|
| GeoIP lookup (02 §3.4, I5 ≤ 3 µs) | `locus` (Erlang mmdb reader) | `maxminddb` crate, DB read into memory (no mmap: a replaced file under mmap is SIGBUS), hot reload by swapping a `ResourceArc` | I5 geo p99 > 3 µs |
| RowBinary encode (02 §6.4) | Elixir, compiled per column list | fused into the `ket_wire` decode output | encode ≥ 15 % of edge CPU (I4) |
| murmur3 bucketing (05 §4.1) | Elixir | 20-line NIF, normal scheduler | F2 misses and the hash is ≥ 30 % of it |
| CH result decode for ≥ 1M-row charts | Elixir | NIF decoder | Q-rows with ≥ 1M result rows miss |
| Git pack index / delta resolve (03 §21) | Elixir (`:zlib`) | `gix-pack` (MIT/Apache-2.0) | R18 (push) misses |
| Behavior kernels (02 §9.6) | — | Rust from the start (exception above) | — |

Not candidates: UA parsing (the LRU makes misses cold, and a different regex corpus changes results), SHA-256/zstd/JSON (already C in OTP), KEX regex (semantics must match the SDKs, 05 §3.8), script bundling (once per version, under `MuonTrap`; a long-lived esbuild service process is the cheap fix if builds of many scripts are slow), symbolication (sidecar). Profiling recipe: `docs/guides/self-hosting/profiling.md` (`+JPperf true`, `perf record -g`, flame graph, `:tprof` call counts at the I1 rate); results go to `docs/performance.md`.

As built (Milestone B, #147/#148): the harnesses are `server/bench/native/{geoip,rowbinary_encode,murmur3,ch_result_decode,git_pack,behavior_kernels}.exs` with seeded fixture generators in `bench/fixtures/native/fixtures.exs` (`MIX_ENV=test`, `--no-start`, `quick` argv for a smoke run); decision rows ADR-47..ADR-52. Until `Ket.Git` exists (#158) `git_pack.exs` times the inflate + SHA-1 floor of a received pack. `ket_native` kernels: `affine` (batch scoring and projection), `nearest`, `min_dist` + `weighted_pick` (k-means++), `kmeans_accumulate`/`_finalize` (Lloyd), `moments_accumulate`/`_finalize` (covariance with a pairwise merge), `power_iterate` (PCA with deflation) and, added, `logreg_accumulate`/`_step`/`_predict` (L2 logistic regression by Newton steps for the 05 §8.6.3 propensity model). Accumulator states between chunked calls are packed `f64` (inputs and outputs stay packed `f32`) so chunking loses no precision. One call is capped at 25M multiply-adds (`:too_much_work` past it); the wrapper `Ket.Behavior.Kernels` defaults to 10M per call, uses the normal scheduler only up to 250k, takes a `:deadline`, seeds randomness from `:seed`, and emits `[:ket, :behavior, :kernel]` per call. The `native` job runs per crate (matrix) with a `cargo deny check` step and, for `ket_native`, the oracle property tests.

Open questions — none. Answered: reference hardware is 4 vCPU / 8 GB / NVMe (OD-39); benchmarks run both topologies with the 1-node number as headline (OD-38); 10k streams/node stays, with LB TLS termination stated (OD-59).

Risks
- Budgets P1/P5 assume the NIF decodes without per-field term allocation; the ingest plan must prove it with `bench/wire_decode` before the format is frozen.
- Re-based (est.) rows may land lower on 4 vCPU when roles compete for cores under `KET_ROLES=all` (ingest, AI streams, scripts, jobs on one box). Mitigation: the first reference run replaces every (est.) value; a row that misses by more than 20 % is re-budgeted with owner sign-off, not silently.

---

## 12. Observability of Ket itself

- Logs: JSON via `logger_json`, fields `ts, level, msg, request_id, org_id, env_id, op, node, role` (`request_id` = the `req_` id, 13 §12).
- Request analysis (R-31, 13 Part B): `Ket.Trace` records spans for every public request in the request process and keeps a trace at the end by percentage, KEX expression and errors; kept traces are stored on the analytics backend and shown under `/requests`. Separate from the OTel SDK export below (#125). Never log secrets, tokens, raw event payloads, or AI bodies (redaction filter enforced in logger formatter).
- Health: `/_health/live` (BEAM up), `/_health/ready` (role-specific: edge = WAL writable + key snapshot loaded; api = app DB reachable; scripts = ≥ 1 healthy workerd).
- [added] Readiness per role (`Ket.Health`): edge also fails while one table's batcher has had work for 120 s without a completed insert and the ClickHouse write pool still answers (the response's `details.batchers` names the tables) and does not check the ClickHouse read pool (the WAL buffers ingest); `api`/`query`/`jobs` check `Ket.CH.Read`; `jobs` checks this node's Oban is running (as built, review 6: no queue-lag check, a backlog is the `ket.oban.queue.depth` metric); `state` checks this node is in the `state` group. A down check with a reason adds it under `details`.
- [added] Role keeper (`Ket.Roles.Keeper`): a role subtree that gave up (`:transient`, past its restart intensity) is restarted after 5 s, 30 s, 2 min, then 10 min; after 5 restarts that did not hold it is `failed` and `/_health/live` answers 503 so the orchestrator restarts the node (as built: with `KET_STOP_ON_ROLE_FAILURE=true`, the default, the keeper also stops the BEAM with exit 1, because compose's `restart: unless-stopped` never restarts an unhealthy container); 10 min up resets the count. `POST /_admin/roles/<role>/restart` on the admin port (loopback peers only, the port has no auth) restarts a role at once. `/metrics` on the admin port serves the 08 §8.1 Peep exposition. Operator notes: `docs/guides/operations.md`.
- Dogfooding (optional): Ket can report its own crashes/events into a designated env via the server SDK path, off by default.

Open questions — none.
Risks — telemetry overhead on hot paths; handlers MUST be cheap (counters/histograms only; no logging in handlers).

---

## 13. Security baseline (cross-cutting; compliance plan goes deeper)

- Secrets at rest (provider API keys, connector credentials, script secrets, TOTP, identity secrets): envelope encryption AES-256-GCM with a per-record data key; module `Ket.Vault` (`cloak_ecto` acceptable **[verify maintenance]**). Two key-encryption backends, **both v1** (OD-25):
  - **Keyring (default)**: `KET_ENCRYPTION_KEYS`, `kid:base64(32 bytes)` list; the first entry wraps new data keys, every listed `kid` can unwrap. Rotation = prepend a new key, run the `vault.rewrap` job (re-wraps data keys only, not payloads), then drop the old entry.
  - **As built (Milestone B, #48)**: `Ket.Vault` envelope v1 = `<<1, kid_len, kid, wrap_iv(12), wrap_tag(16), wrapped_dek(32), iv(12), tag(16), ciphertext>>`; the DEK wrap is bound to its kid and the payload to the caller's AAD (the row it belongs to), so a ciphertext copied to another row does not decrypt. `Ket.Vault.rewrap/1` is the rewrap primitive (the job and the KMS backend are #53). Without `KET_ENCRYPTION_KEYS`, storing a secret answers `unavailable`; dev and test configs carry a fixed keyring.
  - **KMS/Vault (option)**: `KET_KMS_URI` (AWS KMS, GCP KMS, HashiCorp Vault transit). Data keys are wrapped by the external key; unwrapped data keys are cached in memory for 10 min (bounded LRU) so hot paths never call the KMS. The wrapping backend is stored per record (`kid` = `kms:<key-version>`), so an install can move from keyring to KMS with the same `vault.rewrap` job.
  - **As built (Milestone B, #53)**: `Ket.Vault.KMS` speaks Vault transit (`vault://<host>[:port]/<mount>/keys/<name>`, `vault+http://` for a dev server; `VAULT_TOKEN`, `VAULT_NAMESPACE`), AWS KMS (`awskms://<key or alias ARN>`, SigV4 with `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` / `AWS_SESSION_TOKEN`, `AWS_ENDPOINT_URL_KMS`; as built in Milestone E (#96) the SDK default chain follows when no static key is set: web identity / IRSA via STS `AssumeRoleWithWebIdentity`, the ECS/EKS container credentials endpoint, then the EC2 instance role over IMDSv2, cached until 5 min before expiry) and GCP KMS (`gcpkms://projects/…/cryptoKeys/<k>`; `GOOGLE_OAUTH_ACCESS_TOKEN`, a service-account key in `GOOGLE_APPLICATION_CREDENTIALS`, or the metadata server), through `Ket.Egress` to the configured host only. Kids are `kms:vault:v<n>`, `kms:aws`, `kms:gcp:v<n>`; a KMS-wrapped record is envelope version 2 (`<<2, kid_len, kid, wrapped_len::16, wrapped, iv, tag, ct>>`, the KMS ciphertext has no fixed size). With `KET_KMS_URI` set the KMS wraps every new data key and the keyring only unwraps. The `vault.rewrap` job is `Ket.Secrets.Jobs.Rewrap` (daily at 04:41 UTC, and Op `vault.rewrap`, `instance:admin`): it erases revoked secret versions, then re-wraps every value whose kid is a non-active keyring key, batches of 500, compare-and-set on the old kid. Op `vault.status` (`instance:admin`) is the key inventory: backend, active kid, keyring kids, values per kid, `rewrap_pending` and `unreadable` (a key dropped too early). `mix ket.keys.rewrap` (06) is not built: releases have no mix; the Op and the job cover it. Connector credentials are envelopes too (03 §12.4): `Ket.Connectors.Jobs.Rewrap` (04:43 UTC, queued by the same Op) seals rows stored before the vault and re-wraps old-kid envelopes; `vault.status` counts them per kid and reports `unsealed`.
- Transport: TLS terminated at ingress or Bandit; HSTS; distribution TLS between nodes.
- Dashboard: strict CSP (no inline scripts; SPA is static), `frame-ancestors 'none'`, SameSite cookies, CSRF header.
- Egress (scripts `net.fetch`, webhooks, connectors, AI providers): single `Ket.Egress` Finch pool family with response size caps and timeouts. **Connectors may reach private networks by default** (OD-29): they are configured by trusted admins and usually point at the customer's own DBs. Script `net.fetch`, webhooks and pipeline destinations keep the SSRF guard (resolve → block private/link-local/metadata ranges, per-target allowlist override), because their URLs can be built from end-user data.
- Connectors to customer DBs: credentials encrypted; read-only by default (`default_transaction_read_only` on PG; read-only user recommended in docs); per-connector pool (≤ 5 conns), lazy start, idle stop after 10 min.
- PII: properties flagged PII in the schema registry are hashed/dropped at ingest per env policy; `pii:read` permission to view raw values, masked otherwise (OD-26).
- Untrusted end-user input inside the BEAM: the `ket_wire` NIF (OD-34) decodes bytes from public-key traffic. Rules: no `unwrap`/`panic` paths (`clippy` deny list), `catch_unwind` at the NIF boundary returning `{:error, :malformed}`, every length field checked against the remaining frame before allocation, output size bounded by the frame size limit (02 §4), CI fuzzing (§3.4 `native`).
- Supply chain: `mix deps.audit`, `pnpm audit`, `cargo audit`, Trivy, SBOM, pinned workerd. Script npm imports are resolved via esm.sh and pinned into the bundle at deploy (OD-76); the deploy audit entry records the resolved URLs and hashes.

Open questions — none. Answered: env-var keyring by default, KMS/Vault as an option, both v1 (OD-25).

Risks
- Scripts are trusted (R-1), but a buggy script with `appdb.query` can still damage customer data. Mitigation: connectors are read-only by default; write access is a per-connector admin setting.
- A NIF crash takes down the whole node, not just one request. Mitigation: the rules above plus fuzzing; a decode error is always a returned tuple, never a crash.
- esm.sh availability at deploy time: if it is down, deploys that add new imports fail (already-pinned bundles are unaffected).

---

## 14. Spikes (week 1–2, gate decisions)

| Id | Question | Pass criteria | Fallback |
|---|---|---|---|
| S1 | Oban `Lite` on `ecto_libsql` (local + Turso remote) | full Oban test subset green; 500 jobs/s local | jobs on `KET_JOBS_DB_URL` Postgres, or SQLite family single-node only |
| S2 | workerd `workerLoader` in self-hosted mode | 10k versions loaded/evicted, cold p99 ≤ 50 ms, memory stable, loopback bindings with props work | pre-generated capnp config per deployment set + rolling process restart on deploy |
| S3 | CH row policy with custom setting | policy enforced for `ket_reader`; bypass impossible via user SQL | compiler-only isolation + fuzz tests; SQL editor deferred |
| S4 | `ket_wire` Rust NIF decode at P5 (OD-34) | ≥ 1.5M events/s/core; 24 h fuzz run without a crash; decode of a max-size frame ≤ 1 ms or scheduled on a dirty CPU scheduler | simplify format (fewer varints) before freeze |
| S5 | MuonTrap cgroup v2 in Docker/k8s | limits applied, OOM kills group, restart < 300 ms | k8s sidecar resource limits; compose without per-process limits |
| S6 | Bridge latency (HTTP/1.1 over UDS, Bandit) | p50 ≤ 200 µs, p99 ≤ 1.5 ms at 25k calls/s on the 4 vCPU reference (03 §5.6) | multiplexed WebSocket per process |
| S7 | workerd watchdog kill + restart | runaway isolate killed ≤ 1 s, replacement ready p99 ≤ 300 ms | raise the default `KET_WORKERD_PROCS` above 1 for a smaller blast radius |
| S8 | Identity squash on a 3-replica CH cluster | literal-mapping `transform()` mutation (02 §8.4) applies identically on all replicas, ≤ 1 mutation/partition/day, write amplification measured; lightweight `UPDATE` (patch parts) evaluated on the pinned CH version | query-time `ket_canon` only, larger dictionary budget |
| S-I1 / S-I3 | Override dictionary memory + `ket_canon` cost; CH JSON column via RowBinary string insert at 500k rows/s (02 §18) | 02 §18 thresholds | 02 §18 fallbacks |
| S-AI-1 | 10k concurrent streams per node on the 4 vCPU / 8 GB reference (OD-59) | ≤ 64 KB/stream with TLS terminated at LB; TTFT overhead within P10 | lower published concurrency |
| S-UI1–3 | Dashboard: chart lib perf (100k points), Monaco lazy chunk size, SPA route-change budget | 08 §2.13 thresholds | alternatives listed in 08 §2.13 |

---

## 15. Naming conventions (binding for all plan files)

- **Elixir**: contexts `Ket.<Context>`; web `KetWeb.<…>`; Ops `Ket.Ops.<Context>.<Verb>`; jobs `Ket.<Context>.Jobs.<Name>`; schemas `Ket.<Context>.<Entity>` (singular). Functions `verb_noun` (`create_flag`, `list_flags`).
- **App DB tables**: plural snake_case (`flags`, `flag_env_states`, `script_versions`); FKs `<entity>_id`; join tables `<a>_<b>`; timestamps `inserted_at`, `updated_at`, soft delete `deleted_at`.
- **ClickHouse**: database `ket`; tables plural snake_case (`events`, `crash_occurrences`, `ai_requests`, `script_invocations`, `flag_exposures`); first sort key `env_id`; time `ts`.
- **IDs**: §4.2 prefixes only.
- **Built-in events/properties**: `$`-prefixed snake_case (`$pageview`, `$identify`, `$crash`, `$feedback`, `$ai_request`, `$flag_exposure`, `$survey_response`; props `$os`, `$browser`, `$device_type`, `$current_url`). Customer events: any UTF-8 ≤ 200 bytes, not starting with `$`.
- **HTTP JSON**: snake_case. **JS SDK and script API**: camelCase members; data keys (event names, property names, KV keys, config keys) passed through verbatim.
- **Script API normalization of the owner's examples**: `util`→`utils` (only `utils` exists); `lenght`→`length`; `ctx.model(alias)` and `ctx.models(alias)` → one form, `ctx.models(alias)` (callable registry with `.forDeciding()`, `.list()`); `ctx.getUser()` → `ctx.user` (nullable, `.verified`); `.data.creation_date` → `ctx.user.props.creation_date` when the app sends it, else `ctx.user.createdAt`; `setModelReasoningEffort` kept; `ctx.setPriority("5")` takes a number `1..5`; times are epoch-ms numbers (`utils.now()`, `utils.days(n)`). The scripting plan owns the final `.d.ts` in `packages/script-types`.
- **Hook names**: dotted paths matching the script global (`ai.onRequest.initialPickModel`, `ai.conversation.newMessage`, `events.trigger:<event_name>` as the registry id for `events.event("<name>").trigger`, `crash.report`, `flags.evaluate:<flag_key>`, `journeys.node:<slug>`). Every hook is sync (awaited); the suffix `.background` on any hook path names its async variant (`ai.conversation.newMessage.background`, R-5). For keyed families the suffix goes on the path segment before the key (03 §6.2 owns the exact grammar).
- **Hook ids** are the dotted script-API path, always (`feedback.surveyResponse`, `ai.satisfactionEstimated`); keyed families add `:<key>`. Registration is assignment style only. `Ket.Scripts.HookCatalog` / `hooks.json` is the single list (03 §6.2).
- **Bridge ops and effects**: `<family>.<snake_verb>` (`ai.smart_decide`, `flags.set_state`; effects `{"t":"crash.set_priority","v":5}`). Elixir entry for smartDecide: `Ket.AI.Decide.run/2`.
- **Reserved names**: model aliases starting with `ket.` (`ket.decider`, `ket.judge`, `ket.auto`, `ket.agent.main|quick|small`) are Ket-owned; customer aliases cannot start with `ket.`. User-KV keys starting with `$` (`$flags.`, `$offer.`, `$exp.`, `$iam.`, `$inbox`) are Ket-owned and writable only by the owning ops (`flags.override`, `offers.grant`, …).
- **Internal AI traffic**: CH `ai_requests.origin` ∈ `app | ket_agent | ket_feature` with a `purpose` sub-field (04 §17.2); customer dashboards default to `origin = 'app'`.
- **Outbound signatures**: Standard Webhooks only (D18).
- **CH migration template variables**: `{on_cluster}`, `{engine}`, `{replacing_engine}`, `{aggregating_engine}`, `{summing_engine}` (each expands to the `Replicated*` form in cluster mode).
- **Ops**: `<resource>.<verb>` (`flags.update`, `scripts.deploy`); MCP/agent tool name replaces `.` with `_`.
- **Permissions**: `<resource>:<action>`.
- **PubSub topics**: `<kind>:<id>`. **Telemetry**: `[:ket, :<context>, :<action>, :start|:stop|:exception]`. **Metrics**: `ket_<context>_<name>_<unit>`.
- **Env vars**: `KET_<AREA>_<NAME>`.
- **Packages**: npm `@ket/<name>`; Hex (if any SDK) `ket_<name>`; Python `ket`. Docker image `ghcr.io/<org>/ket` (OD-83). Rust crates under `server/native/` named `ket_<name>`.
- **Files in docs/plan**: `NN-<topic>.md`; every section ends with "Open questions" and "Risks".
- **Tiers**: only `v1` and `later` (R-2); the word MVP is not used.
- **Docs**: markdown files under `docs/`; generated references under `docs/reference/` are never edited by hand (R-4).

## 16. Glossary (binding)

| Term | Meaning |
|---|---|
| Install | One self-hosted Ket deployment with one owner (R-1); not stored as an entity. |
| Org | Membership and SSO unit within an install; not a billing or tenant-isolation boundary. |
| Project | One product; holds definitions (flags, scripts, configs, model aliases, clients). |
| Environment (env) | Data isolation unit within a project; holds all data and per-env state. |
| Identity link | Opt-in read-only link letting one env read another env's users (OD-31, §4.1). |
| Client | Named app surface in a project (`server`, `web`, `ios`); events and keys may bind to one. |
| Member | Human dashboard user. Never "user". |
| User | End user of the customer's app, scoped to an env, Ket id `usr_`. |
| App user id | Customer's own id for a user (`app_user_id`, script `ctx.user.appId`). |
| Anonymous id | SDK-generated pre-identification id; merged into a User on identify. |
| Device | A physical/browser device seen for a user (`dev_`). |
| Session | End-user analytics session (`ses_`); not a dashboard login session (that is "member session"). |
| Event | Immutable analytics fact (`evt_`, stored in CH `events`). |
| Property | Key/value attached to an event or user. |
| User profile | Aggregated user data (props, devices, OSes, counts) — the "user data store". |
| User Store | Product name of User KV (OD-18; code name `UserKV`): script/server-writable key/value per user, owned by Ket (`ctx.user.kv`). |
| Computed value | Data produced by scripts/jobs and readable by apps via `/c/v1`. |
| Config var | Dashboard-set value read by scripts as `ctx.config.<key>`; per env. |
| Secret | Encrypted config var never returned in plaintext after creation. |
| Flag | Feature flag definition (project) + per-env state (rules, rollout, enabled). |
| Variant | One possible flag value. |
| Rollout | Percentage exposure; "incremental rollout" = scheduled percentage steps. |
| Experiment | Flag + metrics + statistical analysis. |
| Cohort | Saved set of users (static or rule-based). |
| Crash | One crash occurrence (`crs_`). |
| Issue | Group of crashes with the same fingerprint (`iss_`). |
| Release | App version identifier for crashes/artifacts. |
| Debug artifact | Source map / dSYM / ProGuard mapping (`art_`). |
| Feedback | User-submitted (or estimated) feedback record (`fbk_`). |
| Satisfaction estimate | Model-predicted feedback derived from AI interaction signals. |
| Provider | A registry entry (`prv_`), owned by an org or by a project (a project may override or disable an org one): `baseUrl`, `apiKey` (an org secret, or a project secret per env), `apiType` ∈ `openrouter`, `anthropic`, `google`, `openai`, `custom`. Not a vendor enum (R-8). A `custom` provider carries a two-way conversion script (04 §4.4). |
| Model kind | `chat`, `embedding`, `rerank`, `image`, `video`, `tts`, `stt` or `decision` (04 §24, R-9). |
| Model alias | Dashboard-defined name → concrete provider+model (+ usage description for deciding) (`mdl_`). |
| Decision model | Model used by `utils.smartDecide` to choose among aliases. |
| AI request | One proxied LLM call (`air_`). |
| Conversation / Message | Grouping of AI requests by app conversation id (`cnv_`, `msg_`). |
| Virtual key | AI-only key with budget + model allowlist (`ket_vk_`). |
| Script | Named JS (or operator Elixir) code unit with hooks (`scr_`). |
| Script version | Immutable built bundle of a script (`scv_`), content-addressed. |
| Deployment | Activation of a script version in an env, with optional rollout % (`dpl_`); rollback = re-activate a prior version. |
| Hook | Named extension point a script registers for (e.g., `crash.report`); sync (awaited) by default. |
| Background hook | The `.background` variant of a hook path; runs async and never blocks the request (R-5). |
| Invocation | One execution of a hook (`inv_`). |
| Runtime | The pool of workerd processes on a scripts node. |
| Host worker | Ket's worker inside each workerd process that loads script code and holds capability tokens. |
| Bridge | Elixir UDS API workerd calls for I/O/state (`/bridge/v1/<op>`). |
| Capability token | Per-invocation HMAC token limiting bridge ops; held by the host worker, never by script JS. |
| Capability manifest | A script's declared `capabilities({...})`, extracted at version creation. |
| Grant | Approved capability of a deployment (net host, connector, secret, ops). |
| Secret ref | Placeholder URL `https://ket-secret.invalid/<name>` substituted by Elixir on egress. |
| Version affinity | Routing invocations of one script version to the processes that already hold its isolate. |
| Quarantine | Disabling a deployment after repeated watchdog kills. |
| Prefilter | `hook({when})` expression evaluated in Elixir before invoking. |
| Ket user token | Short-lived HS256 token proving an end user's identity on public-key traffic (§4.7). |
| Verified identity | An event/evaluation whose user identity was proven by a Ket user token or a secret key. |
| State role | Nodes that own `Ket.Shard` partitions (D19). |
| Effect | Side effect returned by a hook for the caller to apply (e.g., set priority). |
| Connector | Connection to a customer app DB (`cnn_`). |
| Op | Registered operation; the unit of authz, audit, REST, MCP, agent tools. |
| Actor | Who performs an Op (member, key, agent, MCP client, script, system). |
| Agent run | One dashboard-agent session (`agr_`). |
| Edge | Nodes/listener serving ingest, flag eval, computed reads. |
| WAL | Edge node's local write-ahead log for ingested rows. |
| Batcher | Per-table process that turns WAL rows into CH inserts. |
| Snapshot | Compiled per-env config held in ETS. |
| Config version | Monotonic per-env counter bumped by every config mutation. |
| Shard / owner | Node+partition responsible for a user's hot state. |
| Packed format (KPK) | Ket's compressed binary ingest format (spec in the ingest plan, vectors in `packages/wire`). |
| Role | Subset of supervision trees a node runs (`edge, api, query, ai, scripts, jobs, state`). |
| App API | The secret-key REST API (`/api/v1`) exposing every Op (R-3). |

Open questions — none. Answered: product name "User Store", code name `UserKV` (OD-18).

Risks
- Glossary drift between plan files. Mitigation: this file is the registry; new terms/prefixes are added here first.
