# 09 — Roadmap

Status: v1 plan · 2026-11-21. Generated from the Linear issue list. One v1 release built on parallel tracks, no dates (OD-88); only **v1** and **later** tiers (R-2). Work top to bottom: M0 first, then tracks A–H in parallel, following each step's dependencies. Perf gates: the named budget rows hold on the 4 vCPU / 8 GB reference runner (OD-39) for 3 consecutive nightly runs, and the PR micro-bench gate (median regression > 10 % fails) is active for those paths.

Priority: Urgent = M0 foundation, High = core of each track, Medium = rest of v1, Low = later.

## M0 · Foundation & spikes

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 1 | Monorepo layout, mise pins, single Mix project with boundary | infra | Urgent | `mix compile` enforces context boundaries; `pnpm i` works in apps/web; layout matches 01 §3.1. |  |
| 2 | KET_ROLES supervision subtrees and Ket.Config validation | infra | Urgent | Booting with each role starts only its subtree; bad config fails fast with a readable message. | 1 |
| 3 | Ket.Repo facade with Postgres (AlloyDB) and libSQL (Turso) adapters | infra | Urgent | Same migration set and test suite pass on Postgres and libSQL in CI. | 1 |
| 4 | Tenancy DDL (org → project → environment) and Ket.ID | infra | Urgent | IDs round-trip, sort by time, reject wrong prefixes; tenancy CRUD tested on both DBs; project registries (platform, device type, feedback source) seeded and validated (01 §4.8). | 3 |
| 5 | Ket.Keys: ETS key auth and revocation over PubSub | infra | Urgent | Key check is an ETS read (no DB); revocation reaches every node < 1 s. | 4 |
| 6 | Ket.Ops registry, Ket.Authz.can?, transactional audit | api | Urgent | An example Op is callable through a generic dispatcher with authz + audit; registry is introspectable. | 4, 5 |
| 7 | ClickHouse migrator with template variables and ch pools | infra | Urgent | Migrations apply on single node and a 3-replica cluster in CI. | 1 |
| 8 | CI: lint, test matrix, openapi, image, bench runner | infra | Urgent | All jobs green on main; PR micro-bench gate fails on >10 % median regression. | 1 |
| 9 | CI: plan-types, plan-registry, ch-row-policy jobs | infra | Urgent | Jobs green; a broken snippet in docs fails CI. | 8 |
| 10 | docker compose single-node boot with health endpoints | infra | Urgent | `docker compose up` → ready green; idle RSS ≤ 350 MB, boot ≤ 15 s p99. | 2, 3, 7 |
| 11 | Spike S1: Oban Lite on ecto_libsql | infra | Urgent | Written pass/fallback result recorded in 10-decisions. | 3 |
| 12 | Spike S2: workerd workerLoader, RPC args, isolate memory | scripting | Urgent | Numbers recorded; fallback chosen if it fails. | 1 |
| 13 | Spike S3: CH per-env users, DEFINER views, row policies | analytics | Urgent | Pass/fallback recorded; row-policy bypass attempts fail. | 7 |
| 14 | Spike S4: KPK decode throughput with Rust NIF | ingest | Urgent | Decode throughput recorded vs budget on 4 vCPU. | 1 |
| 15 | Spike S5–S7: MuonTrap cgroups, bridge latency over UDS, watchdog | scripting | Urgent | Results recorded; bridge overhead within budget. | 12 |
| 16 | Spike S8 + S-I1/S-I3: identity squash, dictionary and JSON column | analytics | Urgent | Results recorded. | 7 |
| 17 | Spike S-AI-1: 10k concurrent streams per node | ai-proxy | Urgent | Published number with stated assumptions. | 1 |
| 18 | Spikes S-UI1–3 and S-D1: charts, grid, Monaco, docs gen | dashboard | Urgent | Picks recorded with numbers. | 1 |

## A · Ingest, analytics & SDKs

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 19 | KPK v1 packed codec, golden vectors and SDK_SPEC | ingest | High | Golden vectors pass in Elixir NIF and JS encoder; fuzzing finds no crash. | 14 |
| 20 | Edge router, admission control, JSON endpoints | ingest | High | Load test meets P1/P2 on reference hardware; 503 only above WAL threshold. | 10, 19 |
| 21 | Ket user token verification and identity_verified marking | ingest | High | Unverified callers cannot read/write another user's per-user state. | 20 |
| 22 | Consent field enforcement at the edge | compliance | High | Events without required consent are dropped/anonymized per mode; tests per region. | 20 |
| 23 | WAL group commit, batchers, replay and checkpoints | ingest | High | Chaos: CH down 10 min under load → no data loss. | 20 |
| 24 | Enrichment: GeoIP, UA, bots, UTM, clock skew | ingest | High | Enrichment adds < budget per event; fixtures pass; unknown device types are kept with an ingestion warning (01 §4.8). | 23 |
| 25 | Events, sessions and user-store ClickHouse DDL | analytics | High | DDL applies; duplicate rate 0 after OPTIMIZE. | 7 |
| 26 | Ket.Shard ring on the state role with handoff | analytics | High | Node add/remove loses no counter increments in tests. | 2 |
| 27 | Identity resolution: partitioned owners, overrides, daily squash | analytics | High | ≥ 20k identify/s per env; merged users query correctly. | 25, 26 |
| 28 | User Store (UserKV) with reserved namespaces and idem keys | analytics | High | Reserved keys rejected for scripts; retries never double-apply. | 26 |
| 29 | Computed values API with SSE, WebSocket, ETag polling and webhooks | api | High | Contract tests for every channel and auth case. | 28 |
| 30 | Insight engine: trends, funnels, retention | analytics | High | Query p95 meets budget on the 1B-row benchmark (1 node headline, OD-38). | 25 |
| 31 | Cohorts, result cache and singleflight | analytics | Medium | Repeated dashboard loads hit cache; cohort refresh tested. | 30 |
| 32 | Paths, stickiness and lifecycle insights | analytics | Medium | Each insight type has fixture tests and a perf row. | 30 |
| 33 | SQL editor with HogQL-style sugar | analytics | Medium | SQL-editor pentest suite green; sugar translation tests. | 13, 30 |
| 34 | Live tail and ingestion warnings | analytics | Medium | Tail shows events within 1 s; warnings for malformed batches. | 23 |
| 35 | Revenue analytics (Stripe, App Store, Play) | analytics | Medium | Revenue dashboard from fixture webhooks. | 30, 59 |
| 36 | Funnel correlation | analytics | Medium | Correlation results match a reference calculation. | 30 |
| 37 | Batch exports and PostHog/Segment-shaped ingest | analytics | Medium | Export round-trip test; Segment fixture accepted. | 23 |
| 38 | Web analytics and groups | analytics | Medium | Web dashboard from fixture traffic. | 30 |
| 39 | @ket/js core (TypeScript), React bindings, autocapture (pageviews, clicks, heatmaps) | sdk | High | wire-conformance green; size budget enforced in CI. | 19 |
| 40 | Node server SDK with mintToken | sdk | High | wire-conformance green. | 19, 21 |
| 41 | $ai_interaction capture module | sdk | High | Signals arrive linked to conversation ids. | 39 |
| 42 | Android (Kotlin) SDK | sdk | Medium | wire-conformance + flag-vectors green. | 19 |
| 44 | Go, Elixir, JVM SDKs and OFREP | sdk | Medium | Conformance suites green per SDK. | 40 |

## B · Script runtime

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 46 | workerd process pool, watchdog and quarantine | scripting | High | Runaway script killed within budget; server stays healthy. | 15 |
| 47 | Host worker and bridge router (ops catalog) | scripting | High | Bridge overhead within P13; contract tests for each op. | 46 |
| 48 | net.fetch egress, secrets and private-network access | scripting | High | Secrets never appear in logs/captures; fetch tests. | 47 |
| 49 | Hook catalog, hooks.json and dispatch (sync + .background) | scripting | High | Catalog generated into types and docs; sync/background semantics tested. | 47 |
| 50 | Shard-owner event dispatch with uuid dedupe | scripting | High | Duplicate batches never double-trigger. | 26, 49 |
| 51 | Edge hook WAL consumer with budget and Oban spill | scripting | High | Chaos: hook sleeping 15 min doesn't affect ingest. | 23, 49 |
| 52 | Build pipeline, esm.sh imports, deploy and rollback | scripting | High | Deploy → rollback in ≤ 2 s; pinned imports reproducible. | 47 |
| 53 | Secrets, config vars and capability grants | scripting | High | Rotation and keyring tests. | 48 |
| 54 | Script API types: @ket/script-types and ket CLI | scripting | High | Owner examples type-check; CLI deploys to a local instance. | 49 |
| 55 | Postgres and Redis connectors | scripting | High | Connector tests against containers. | 47 |
| 56 | MySQL, MongoDB, SQLite/Turso, ClickHouse and HTTP connectors | scripting | Medium | Connector tests against containers. | 55 |
| 57 | Script observability: logs, traces, ctx capture and replay | scripting | Medium | Replay of a captured invocation reproduces output. | 49 |
| 58 | Canary deploys and auto-rollback | scripting | Medium | Bad canary rolled back automatically in tests. | 52 |
| 59 | http.route, computed.compute and incoming webhooks | scripting | Medium | Endpoint and webhook verification tests. | 49, 29 |
| 60 | Elixir hook modules loaded dynamically | scripting | Medium | Load/unload a module without restart. | 49 |
| 61 | Schedules / cron hooks | scripting | Medium | Cron hook fires on schedule across restarts. | 11, 49 |

## C · Flags & experiments

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 62 | KEX expression compiler, KIR and evaluator | flags | High | flag-vectors conformance suite green. | 6 |
| 63 | Flag snapshots, evaluate API, SSE streaming and SSR bootstrap; boolean, string, number, integer, enum and JSON flag types | flags | High | Propagation < 1 s; remote eval < 5 ms p99; integer and enum flags validated at save and served typed end to end (payload, SDK `getInt`/`getEnum`, OFREP integer/string), R-14. | 62, 21 |
| 64 | Local evaluation in JS/Node SDKs | flags | High | Bench gate enforces p99. | 63, 39 |
| 65 | Rollouts: percentages, step/incremental rollouts, kill switch | flags | High | Bucketing stable across SDKs; schedule tests. | 63 |
| 66 | Per-user overrides visible and editable on the user page | flags | High | Edits audited; scripts see changes. | 65, 28 |
| 67 | Toggle flags from scripts (flags.flag(k).setState) | flags | High | Script toggles reflected in SDKs < 1 s. | 63, 49 |
| 68 | Experiments stats engine | flags | Medium | Parity with reference stats results. | 63, 30 |
| 69 | Experiments UI and guardrail metrics | flags | Medium | End-to-end experiment from fixtures. | 68 |
| 70 | Guarded rollouts, scheduled changes and approvals | flags | Medium | Regression halts rollout in tests. | 68 |
| 71 | Flag lifecycle, stale detection and archiving | flags | Medium | Archive behaviour tested in SDKs. | 63 |
| 72 | flags.evaluate hook and edge entrypoint | flags | Medium | Hook latency within budget. | 63, 49 |

## D · AI proxy

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 73 | apiType adapters (openrouter, anthropic, google, openai) and streaming passthrough | ai-proxy | High | Added latency within P9/P10 for each built-in apiType; adapters read provider rows from the registry (#138). | 17, 20, 138 |
| 74 | Request/response translation and parameter support matrix | ai-proxy | High | Translation matrix tests per target. | 73 |
| 75 | Model registry, aliases, per-model raw access toggle | ai-proxy | High | Alias resolution + toggle tests. | 73 |
| 76 | Routing rules, initialPickModel hook and smartDecide | ai-proxy | High | Owner example 1 routes correctly; sync hook ≤ budget. | 75, 49 |
| 77 | Prompt-cache passthrough, sticky routing and cache reporting | ai-proxy | High | Cache hits reported in OpenRouter-shaped usage. | 73 |
| 78 | Conversations: state, ai.conversation hooks, setModel/effort | ai-proxy | High | Owner example 4 behaves as documented. | 76, 49 |
| 79 | Spend counters, logging modes and redaction | ai-proxy | High | Counters exact in every window unit, minute to year, calendar-aligned in the project timezone (01 §4.9); log mode respected per request. | 73 |
| 80 | Client-abort policy per model and per request | ai-proxy | Medium | Both behaviours tested with usage accounting. | 73, 62 |
| 81 | Satisfaction estimation: heuristic, learned model, prefilled widget | ai-proxy | Medium | Estimator evaluated against labelled fixtures; estimates map to the configured sentiment options (06 §3.6). | 41, 78 |
| 82 | Budgets, virtual keys and rate limits | ai-proxy | Medium | P9/P10 hold with budgets on; a budget `period` accepts any window unit (01 §4.9). | 79 |
| 83 | Exact cache, guardrails, prompts and playground | ai-proxy | Medium | Cache hit tests; playground in dashboard. | 73 |
| 84 | Bedrock (Mantle), Azure OpenAI and Vertex as presets and custom-script templates | ai-proxy | Medium | Azure and Mantle are `openai`/`anthropic` presets (no code) with mock-provider tests; Vertex and SigV4 Bedrock ship as `custom` templates that pass `simulate_convert` fixtures. Per-vendor adapters are gone because providers are data (R-8). | 74, 138, 139 |
| 138 | AI provider registry: baseUrl, apiKey, apiType | ai-proxy | High | `ai.providers.*` Ops, REST and dashboard create providers with `apiType` in openrouter/anthropic/google/openai/custom; `apiKey` stored as a per-env project secret, write-only and never logged; `<slug>/<model>` direct access resolves; presets prefill rows; test button works. | 6, 53 |
| 139 | Custom apiType: two-way conversion scripts | ai-proxy | High | A `custom` provider's script (hooks `ai.provider(slug).convertRequest/convertResponse/convertStream/convertError`) converts request, response, stream chunks and usage for chat in every client format; deploy rejects a missing direction or a `.background` variant; `ai.providers.simulate_convert` works; fail-closed `provider_script_failed`; AI23 to AI25 recorded; spike S-AI-3 result written. | 73, 138, 49, 54 |
| 140 | Model kinds plumbing, embeddings and rerank | ai-proxy | Medium | Catalog/alias `kind`, kind-aware target filtering, non-token units in usage/cost/CH columns; `/ai/v1/embeddings` and `/ai/v1/rerank` pass golden fixtures on openrouter, openai and google (embeddings) with unsupported cells rejected at target-set time. | 138, 75 |
| 141 | Image generation | ai-proxy | Medium | `/ai/v1/images/generations` on openai, openrouter and google targets; per-image cost; no base64 reaches `ai_bodies`; optional media storage (`ai_store_media`) and `/ai/v1/outputs`. | 140 |
| 142 | Video generation (async jobs) | ai-proxy | Medium | Submit/poll/content/cancel against the mock provider's job mode, budget reservation and release, one request row at terminal state, signed `callback_url` delivery, job resume after a node restart. | 141, 11 |
| 143 | Text-to-speech and speech-to-text | ai-proxy | Medium | `/ai/v1/audio/speech` streams audio with backpressure and no scanner; `/ai/v1/audio/transcriptions` accepts multipart and JSON; usage in characters/seconds; no audio bytes in logs. | 140 |
| 144 | Decision models (Jev on OpenRouter) | ai-proxy | Medium | `/ai/v1/decisions` served by an openrouter provider; `smartDecide` and `ket.auto` can use a decision-kind decider with probability-based confidence. | 140, 76 |

## E · Crash, feedback & compliance

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 85 | Crash envelope ingest and Sentry SDK compatibility | crash | High | Sentry SDKs deliver errors to Ket in CI. | 20 |
| 86 | ket-symbolizer sidecar: source maps, dSYM, ProGuard | crash | High | Symbolication fixtures for each format. | 85 |
| 87 | Grouping, issues, releases and regressions | crash | High | Grouping fixtures stable. | 85 |
| 88 | crash.report hook, priority 1–5 and alerts | crash | High | Owner example 3 sends the Discord request. | 87, 49 |
| 89 | Breadcrumbs, attachments, flags-at-crash, PagerDuty/Teams | crash | Medium | Attachments stored in object storage. | 87 |
| 90 | Feedback API, widget, screenshots and crash dialog | feedback | High | Widget submits with screenshot; sentiment options come from the configurable set (06 §3.6) and old rows keep their stored value and score after edits. | 20 |
| 91 | Feedback inbox, surveys/NPS and AI triage | feedback | Medium | Triage clusters fixture feedback when enabled; triage and survey rating questions use the configured sentiment options, including per-survey overrides. | 90 |
| 92 | Consent SDK, banner component and cookieless mode | compliance | High | Consent transitions tested per region. | 22, 39 |
| 93 | PII redaction and IP anonymization at ingest | compliance | High | Redaction fixtures pass; masked UI values. | 23 |
| 94 | Retention policies and TTL jobs | compliance | High | Expired data removed in tests. | 25 |
| 95 | DSAR export and erase pipeline | compliance | High | Store-registry test proves full erasure. | 94 |
| 96 | Encryption at rest, keyring/KMS and audit log UI | compliance | Medium | Key rotation test; audit UI lists Op calls. | 6 |
| 97 | Self-hoster compliance kit (DPA/TOMs templates, docs) | compliance | Medium | Docs present in repo. | 95 |

## F · Dashboard, API, MCP & agent

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 98 | Dashboard shell: SPA on coss ui, auth, env switcher, command palette | dashboard | High | Route bundle and TTI budgets met. | 6, 18 |
| 99 | Insight builder and chart components | dashboard | High | 1M-point chart renders within budget. | 98, 30 |
| 100 | Users, events, cohorts and User Store pages | dashboard | High | Pages load within budget. | 98, 28 |
| 101 | Script editor (Monaco + types), deployments and invocation logs | dashboard | High | Edit → test → deploy from the UI. | 98, 52 |
| 102 | Flag and experiment editors | dashboard | High | Create and roll out a flag from UI. | 98, 63 |
| 103 | Crash, feedback and AI pages | dashboard | High | Pages load within budget. | 98, 87, 73 |
| 104 | Settings, compliance and admin pages | dashboard | Medium | All settings reachable and audited. | 98 |
| 105 | Public links and dashboard embeds | dashboard | Medium | Embed renders with scoped token. | 99 |
| 106 | REST API generation from Ops, OpenAPI and @ket/api client | api | High | Parity test: every Op has a REST route. | 6 |
| 107 | Outbound webhooks incl. org-level events | api | Medium | Signature verification tests. | 106 |
| 108 | MCP server: transport, tools, resources, prompts | mcp-agent | High | MCP conformance harness green. | 106 |
| 109 | MCP confirmations and OAuth 2.1 authorization server | mcp-agent | High | OAuth flow works with a real MCP client. | 108 |
| 110 | Agent run loop through Ket's AI proxy with Fast/Smart modes | mcp-agent | High | Mode switch changes model; traffic tagged origin=ket_agent. | 73, 108 |
| 111 | Agent UI: proposals, approvals, undo and audit | mcp-agent | High | Destructive action requires approval; undo restores. | 110, 98 |
| 112 | Agent script authoring loop | mcp-agent | High | Agent ships a working script end-to-end in eval. | 110, 52 |
| 113 | NL → insight and explain-this-chart | mcp-agent | Medium | Eval cases pass. | 110, 30 |
| 114 | Agent eval suite on recorded fixtures ($0 budget) | mcp-agent | High | Eval suite runs in CI at zero model cost. | 110 |
| 115 | Anomaly detection, findings and digests | mcp-agent | Medium | Injected anomaly detected in fixtures. | 110, 30 |

## G · Marketing

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 116 | Messaging channels: email, in-app, webhook, push | marketing | Medium | Send through each channel in tests. | 49, 22 |
| 117 | Journeys engine and visual builder | marketing | Medium | Journey executes end-to-end in tests. | 116 |
| 118 | Broadcasts, preference center | marketing | Medium | Unsubscribe flow works. | 116 |
| 119 | Offers, referrals, tracked links and attribution | marketing | Medium | Attribution matches fixture journeys. | 28, 30 |
| 120 | CRM sync and lifecycle segments | marketing | Medium | Sync to a mock CRM. | 31 |

## H · Docs, ops & v1 release

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 121 | Markdown docs: generated script, REST and MCP references | docs | High | docs CI green: snippets compile, links resolve. | 54, 106, 108 |
| 122 | Recipes: owner examples and identity verification guide | docs | High | Recipes tested by owner-examples job. | 121, 127 |
| 123 | llms.txt and docs MCP | docs | Medium | Docs MCP answers a search query. | 121 |
| 124 | Setup wizard, backups and restore drill | infra | High | Restore drill passes. | 10 |
| 125 | Prometheus metrics, OpenTelemetry and shipped alerts | infra | Medium | Grafana dashboards import and show data. | 10 |
| 126 | Helm chart, rolling upgrades, OIDC SSO and 2FA | infra | Medium | Rolling upgrade under load loses no events. | 10 |
| 127 | Owner example scripts contract tests in CI | scripting | High | owner-examples CI job green: routing, KV state and Discord request match. | 54, 50, 55, 76, 78, 88 |
| 128 | v1 soak, chaos and release | infra | High | All perf gates green 3 nights; v1 tagged. | 127, 97, 112, 122, 124 |

## Later

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 43 | iOS (Swift) SDK | sdk | Low | — | 42 |
| 45 | React Native SDK | sdk | Low | — | 42 |
| 129 | Session replay (web and mobile) | crash | Low | — |  |
| 130 | Ad audience sync and ROAS import | marketing | Low | — |  |
| 131 | Semantic cache and AI evals | ai-proxy | Low | — |  |
| 132 | Notebooks, warehouse sources and importers | analytics | Low | — |  |
| 133 | Product tours, SMS and web push | marketing | Low | — |  |
| 134 | SAML and SCIM | infra | Low | — |  |
| 135 | Bedrock Converse API (as a custom template) | ai-proxy | Low | — |  |
| 136 | Python SDK | sdk | Low | — |  |
| 137 | Flutter SDK | sdk | Low | — |  |
