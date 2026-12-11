# 00 — Ket overview

> **Updated 2026-11-21:** tiers merged into v1 (R-2). Owner rulings and answers in [10-decisions.md](10-decisions.md) Part 2 override anything below — notably self-host only with no cloud or billing (R-1), AGPL-3.0, markdown docs in the repo rendered by a docs site (R-4 as amended by R-50), `.background` hooks and 4 vCPU / 8 GB reference hardware.

Status: draft v1 · 2026-11-20 · entry point to the plan set. Binding registry: [01-architecture](01-architecture.md). Decisions log: [10-decisions](10-decisions.md). Roadmap: [09-roadmap](09-roadmap.md).

## Product definition

Ket is a self-hostable product-analytics and growth platform for teams that ship apps with AI features. It combines event analytics (a packed, compressed ingest format into ClickHouse; insights, cohorts, a user data store), crash reporting and feedback (Sentry-envelope compatible), feature flags and experiments, an AI gateway that sits in front of the app's LLM calls (OpenRouter-compatible caching, smart routing, spend tracking, satisfaction estimation), and marketing automation (offers, journeys, messaging). All of it runs in one Elixir release. What makes Ket different is that every part of it can be automated with versioned JavaScript hooks, which run in self-hosted `workerd` and are deployed, canaried and rolled back by Elixir. Every action is also an Op: it shows up in the REST API, in the MCP server and in a built-in dashboard agent at the same time, with the same permissions and the same audit trail. The budgets that drive the design: 200k events/s per 8-vCPU node, sub-3 ms p99 flag evaluation, AI-proxy overhead under 10 ms p99, and a 16 KB browser SDK.

## Plan files

| File | Scope |
|---|---|
| [00-overview](00-overview.md) | this file |
| [01-architecture](01-architecture.md) | foundation: layout, tenancy, IDs, keys, identity verification, app DB, ClickHouse access, clustering, shards, jobs, workerd overview, Ops registry, deployment, global perf budgets, spikes, naming, glossary (**binding registry**) |
| [02-ingestion-and-data-model](02-ingestion-and-data-model.md) | KPK wire format, ingest edge, WAL/batchers, CH DDL, identity resolution, user data store, user KV, query layer, computed reads, exports, SDK plan |
| [03-scripting-runtime](03-scripting-runtime.md) | workerd process model, invoke/bridge protocols, capability tokens, hook catalog, **the only script-API `.d.ts`**, owner examples as CI fixtures, deploy/canary/rollback, durable execution, connectors, secrets |
| [04-ai-proxy](04-ai-proxy.md) | AI gateway: endpoints, providers, translation, parameter support matrix, aliases, smart routing, caching, conversations, budgets, logging, satisfaction estimation, guardrails, prompts |
| [05-flags-targeting-marketing](05-flags-targeting-marketing.md) | flags, KEX expression language, bucketing, rollouts, delivery, experiments, remote config, user-targeted automation, journeys, messaging, offers, attribution, referrals |
| [06-crash-feedback-compliance](06-crash-feedback-compliance.md) | crash capture, symbolication, grouping, issues, alerts, feedback, surveys, session replay, consent, PII, retention, DSAR, encryption, audit, legal docs |
| [07-ai-agent-and-mcp](07-ai-agent-and-mcp.md) | Op → tool generation, MCP server + OAuth AS, dashboard agent, proposals/approvals, script authoring loop, evals, AI in docs, in-product AI |
| [08-dashboard-docs-ops](08-dashboard-docs-ops.md) | TanStack Start SPA on coss ui, page map, charts, editor, public API, webhooks, docs site, self-hosting, upgrades, backups, observability, billing, SSO |
| [09-roadmap](09-roadmap.md) | milestones M0 → v1 → v1 → later, exit criteria and perf gates, Linear epics and issues |
| [10-decisions](10-decisions.md) | ADR log and the deduplicated list of owner decisions with recommended defaults |
| [13-backups-and-request-analysis](13-backups-and-request-analysis.md) | Ket-made backups (scopes, the `.ketbak` format with its plaintext header, S3/R2/HF/download destinations, schedules, retention, restore, maintenance mode, `ket backup`) and request analysis (request ids, tail-sampled request traces, flamegraph views) (R-31) |
| [12-connectors-and-integrations](12-connectors-and-integrations.md) | integrations with other tools (notifications, n8n-style script sources, OpenTelemetry, Grafana, analytics/crash imports, Cap, Uptime Kuma, Alertmanager), ops alert rules, reverse-proxy/CDN configuration (R-30) |
| [14-forges-forms-and-data-requests](14-forges-forms-and-data-requests.md) | git forges (GitHub, GitLab, Bitbucket, Gitea, Forgejo) as release, debug-artifact and primary git sources with write-back and PR-based deploy approvals; form platforms (Google Forms, Typeform, Tally, Jotform, SurveyMonkey, Formbricks, LimeSurvey, Fillout) as survey sources; the data request form generator (R-32) |
| [30-docs-site](30-docs-site.md) | the docs site `apps/docs` (React Router 8 framework mode): content pipeline from `docs/` and the generated references, tabs, Mintlify-like minimal design on DESIGN.md tokens, in-browser mock and try-it panels, search, the site's docs MCP, `llms.txt` and markdown twins, versions, Cloudflare Pages/Vercel/Netlify/Docker, the hidden `[docs]` table of `bill.toml` and Ket's `/docs` proxy, the agent's docs sources and docs bundles (R-50) |
| [15-insight-charts-views-and-export](15-insight-charts-views-and-export.md) | the time heatmap insight (punch card, calendar) and share/target vizzes; customizable area views built on dashboards; CSV/XLSX/PNG/PDF export of insights, dashboards and report runs; the visual query builder and agent help in the SQL editor (R-33) |

## Feature matrix

Source column: **owner** = in the owner's spec; **[added]** = added for competitive parity (reference product in the plan file). Tier is when it ships.

| Area | Feature | Tier | Source | Plan |
|---|---|---|---|---|
| Analytics | Events: capture, identify, alias, groups; server and client SDKs | v1 | owner | 02 |
| | Packed binary ingest format (KPK v1) + JSON fallback | v1 | owner | 02 §4 |
| | Identity resolution (anonymous → identified merge) | v1 | [added] | 02 §8 |
| | User data store: profiles, devices, OSes, triggered events, interaction behavior | v1 | owner | 02 §9 |
| | Insights: trends, funnels, retention | v1 | [added] | 02 §10 |
| | Insights: paths, stickiness, lifecycle | v1 | [added] | 02 §10 |
| | Dashboards, saved insights, annotations | v1 | [added] | 02, 08 |
| | Cohorts (static, dynamic) | v1 | [added] | 02 §10.6 |
| | Autocapture: pageviews/screens | v1 | [added] | 02 §3.1 |
| | Autocapture: clicks/forms, rage clicks | v1 | [added] | 02 §3.1 |
| | Live event tail | v1 | [added] | 08 |
| | Group / account analytics | v1 | [added] | 02 |
| | SQL editor (per-env sandboxed CH users) | v1 | [added] | 02 §10.7 |
| | Prompt → insight (InsightSpec or KetQL + capability-free transform), SQL insights, view tiles, dashboard variables, scheduled reports (R-20) | v1 | owner | 02 §10.9, 07 §5.10 |
| | Web analytics dashboard | v1 | [added] | 02, 05 §13 |
| | Event schema registry / governance / PII tags | v1 | [added] | 02 §13 |
| | Revenue analytics (Stripe/App Store/Play import, MRR, churn, LTV) | v1 | [added] | 01 §1 |
| | Funnel correlation / drivers | v1 | [added] | 01 §1 |
| | Drop-in PostHog/Segment-shaped ingest | v1 | [added] | 02 §5 |
| | Batch exports (S3/Parquet, BigQuery, Snowflake) | v1 | [added] | 02 §12 |
| | Heatmaps | later | [added] | 01 §1 |
| | Notebooks | later | [added] | 01 §1 |
| | Warehouse sources (join external tables) | L (R-42) | [added] | 23 Part D |
| | Actions, transformations, destinations, ELT catalog, endpoints (R-42) | L | [added] | 23 |
| | Importers (PostHog, Mixpanel, Amplitude) | later | [added] | 02 §12.3 |
| Crash | Crash reporting: browser JS, Node/Bun/Deno/Workers, React | v1 | owner | 06 §2 |
| | Sentry-SDK compatibility (covers mobile at launch) | v1 | [added] | 06 §2.2.3 |
| | Source maps, grouping, issues, regressions, releases | v1 | [added] | 06 §2.5–2.7 |
| | Priority 1–5 + `crash.report` hook | v1 | owner | 03 §8, 06 §2.9 |
| | Alerts: Discord, Slack, email, signed webhook | v1 | [added] | 06 §2.10 |
| | Native symbolication (dSYM, ProGuard, minidumps), first-party iOS/Android SDKs | v1 | [added] | 06 §2.5 |
| | Release health, attachments, flags-at-crash-time, PagerDuty | v1 | [added] | 06 |
| Feedback | Feedback API + widget + screenshot, crash dialog, inbox | v1 | owner | 06 §3 |
| | Satisfaction estimation: `$ai_interaction` capture, heuristic v0, prefilled `<AIFeedback>` | v1 | owner | 04 §13, 06 §3 |
| | Satisfaction: learned model, opt-in LLM judge | v1 | owner | 04 §13 |
| | Surveys (NPS/CSAT/CES), AI triage and clustering | v1 | [added] | 06 §3.4–3.5 |
| | Session replay (web) | v1 | [added] | 06 §4 |
| Flags | Boolean, multivariate, JSON (remote config) flags | v1 | owner + [added] | 05 §2, §9 |
| | Percentages, incremental rollouts, expression targeting (KEX) | v1 | owner | 05 §3–5 |
| | Script toggles: per-user overrides from scripts | v1 | owner | 05 §10 |
| | Script toggles: env-level `flags.flag(k).setState`, `flags.evaluate` hook | v1 | owner | 05 §10, 03 §6.2 |
| | Kill switch, prerequisites, revisions, explain, SSE streaming, SSR bootstrap, server-SDK local eval | v1 | [added] | 05 §6 |
| | Guarded rollouts, scheduled changes, approvals, stale detection, OpenFeature/OFREP | v1 | [added] | 05 §5, §7 |
| | Experiments (frequentist + sequential + CUPED, Bayesian, layers, holdouts) | v1 | [added] | 05 §8 |
| | Per-user behavior policies: behavior vectors, delta vectors (randomized or adjusted observational), weighted targets, `policy` rule, explore/holdout presets (R-16) | v1 | owner | 05 §8.6, 02 §9.6 |
| | Branch flags: route scripts/hooks per user to git branch deployments (R-15) | v1 | owner | 05 §2.1, 03 §21.7 |
| AI | AI proxy: providers as registry data (`baseUrl`, `apiKey`, `apiType` openrouter/anthropic/google/openai/custom; `custom` = two-way conversion script) | v1 | owner | 04 §4 |
| | Model kinds beyond chat: embeddings, rerank, image, video (async jobs), TTS, speech-to-text, decision models | v1 | owner | 04 §24 |
| | Caching identical to OpenRouter (cache_control passthrough, sticky routing) | v1 | owner | 04 §8 |
| | Smart routing: `initialPickModel` hook, `smartDecide`, aliases with usage descriptions | v1 | owner | 04 §7 |
| | Conversations: length/usage, sticky model + effort overrides | v1 | owner | 04 §9 |
| | Observability: traces, cost, latency, tokens; spend counters | v1 | [added] | 04 §10, §12 |
| | Fallbacks, retries, load balancing, health | v1 | [added] | 04 §7.6–7.8 |
| | Parameter support matrix (drop/clamp per provider) | v1 | [added] | 04 §5.3 |
| | Budgets, virtual keys, rate limits; exact-match cache; guardrails; prompts + playground; `ket.auto` | v1 | [added] | 04 §8, §10, §14, §15 |
| | Evals, semantic cache | later | [added] | 04 §8.8, §15.3 |
| Automation | JS scripts on workerd: versions, activation, canary, rollback | v1 (canary v1) | owner | 03 §9 |
| | Hooks for events, users, crash, feedback, AI, flags, cron, jobs | v1 | owner | 03 §6 |
| | Durable background jobs, cron | v1 | owner | 03 §10 |
| | Ket user KV (per-user state) | v1 | owner | 02 §9.5 |
| | Computed data (scripts compute, apps read) | v1 (read-through compute v1) | owner | 02 §11 |
| | App-DB connectors: Postgres, Redis | v1 | owner | 03 §12 |
| | Connectors: MySQL, MongoDB, SQLite, ClickHouse, HTTP | v1 | owner | 03 §12 |
| | Operator Elixir plugins ("or via elixir and loaded dynamically") | v1 | owner | 03 §13 |
| | Git-backed scripts: one repo per project, env branches, free branches, linked GitHub/Gitea/GitLab remotes (R-18) | v1 | owner | 03 §21 |
| | Script HTTP routes, `events.transform`, incoming webhooks | v1 | [added] | 03 §6.2 |
| | Outbound webhooks + event destinations | v1 | [added] | 08 §3.3 |
| | Alerts and subscriptions on insights | v1 | [added] | 01 §1 |
| Marketing | Offers (validated per-user grants) | v1 | [added] | 05 §11.7 |
| | Journeys (free-canvas builder, custom script nodes), broadcasts, templates (stored or in the git repo), email/in-app/webhook/Slack/Discord channels, script email providers, transactional `messages.send` (R-28) | v1 | [added] | 05 §11 |
| | Mobile push | later (R-28) | [added] | 05 §11.4 |
| | Caps, quiet hours, consent-aware sending, preference center | v1 | [added] | 05 §12 |
| | UTM, attribution, referrals, tracked links, lifecycle segments | v1 | [added] | 05 §13–14 |
| | CRM / reverse-ETL sync (signed webhook, HubSpot, Salesforce, Intercom, Twenty) | v1 | [added] | 05 §14.3 (R-28) |
| | Product tours, ad audience sync, SMS, web push, multi-touch attribution | later | [added] | 01 §1, 05 |
| AI-native | MCP server exposing every Op (tools, resources, prompts, confirmations, OAuth 2.1) | v1 | owner | 07 §4 |
| | Dashboard agent: anything the member can do, incl. write/test/deploy scripts, with approvals, undo and audit | v1 | owner | 07 §5 |
| | Agent eval suite in CI | v1 | [added] | 07 §6 |
| | Explain-this-chart | v1 | [added] | 07 §8.4 |
| | Anomaly detection, digests, crash hints, auto naming, scheduled automations | v1 | [added] | 07 §8 |
| Compliance | Consent (opt-in/opt-out/cookieless/auto), GPC, cookie banner | v1 | owner | 06 §5.3 |
| | PII redaction at ingest, IP anonymization, retention, DSAR export/erase | v1 | owner | 06 §5.4–5.6 |
| | Encryption, crypto-shredding, audit log | v1 | owner + [added] | 06 §5.8–5.9 |
| | End-user identity verification (Ket user token) | v1 | [added] | 01 §4.7 |
| | DPA, subprocessors, TOMs | v1 | owner | 06 §5.13 |
| | TCF/Google Consent Mode, children's mode, compliance center, tamper-evident audit | v1 | [added] | 06 |
| | Data residency (cells) | later | [added] | 06 §5.7 |
| Platform | Dashboard (TanStack Start SPA, coss ui), command palette, env switcher | v1 | owner | 08 §2 |
| | Docs site (`apps/docs`, R-50): generated API, script, MCP, hook, webhook, env and `bill.toml` references with try-it against an in-browser mock; search, docs MCP, `llms.txt`, versions; Pages/Vercel/Netlify or Docker | v1 | owner | 30, 08 §4, 07 §7 |
| | Agent docs offline from the bundled markdown, optional docs MCP, docs refresh into the instance (R-50) | v1 | owner | 30 §14, 07 §7 |
| | REST API + OpenAPI + `@ket/api` client | v1 | [added] | 08 §3 |
| | Fine-grained API keys: grants, optional expiry, IP allowlist, surfaces REST/MCP/git, rotation (R-19) | v1 | owner | 01 §4.3–§4.5 |
| | Native offload rule and the `ket_native` crate (R-17) | v1 | owner | 01 §11.4 |
| | docker-compose, backups, metrics, setup wizard | v1 | [added] | 08 §5–8 |
| | Helm, rolling upgrades, OIDC SSO, usage metering, billing | v1 | [added] | 08 §5, §9 |
| | SAML, SCIM, multi-region cells | later | [added] | 08 §9 |

## Key architecture decisions

Full list with alternatives in [10-decisions](10-decisions.md).

| Decision | One-line rationale |
|---|---|
| One Mix project, one OTP app, one release; roles pick subtrees (`KET_ROLES`) | One artifact to self-host. Boundaries are enforced at compile time, without umbrella overhead. |
| App DB behind a `Ket.Repo` facade: Postgres/AlloyDB (`postgrex`) or SQLite/Turso (`ecto_libsql`) | Required by the fixed stack. Hot paths never read it synchronously anyway. |
| ClickHouse via `ch` (HTTP RowBinary); Ket's own WAL + batcher, no async inserts | p99 ingest stays independent of CH health, with few large inserts and replay-idempotent tokens. |
| Ack after local WAL fsync | 2 ms ingest p99 at 200k ev/s, and the edge survives hours of CH downtime. |
| KPK v1 binary batches (deflate-raw in browsers, zstd on servers) | About 2.5× smaller than gzip JSON, decoded without a JSON parse, with an encoder ≤ 2 KB gz. |
| Deterministic UUIDv8 `usr_`/`iss_` ids | Zero-lookup identity and grouping on every node. |
| Config in per-node ETS snapshots, PubSub invalidation | No DB round trip on ingest, flag-eval or AI paths. |
| `Ket.Shard` owner-routed user state on a `state` role | Serialized per-user writes give trivial CAS, exact trigger counts and hook dedupe. |
| Ket user token (HS256, customer-minted) for every public-key endpoint, v1 | Public keys cannot prove identity. Without the token, the owner's discount example could be exploited. |
| workerd processes under MuonTrap + cgroups; tenant code via `workerLoader`; one isolate per version × env | Owner-fixed runtime. Dynamic loading, and globals never cross environments. |
| Capability tokens only in the host worker; tenant JS gets a per-invocation RPC stub | Tenant code cannot stash and replay another invocation's privileges. |
| Bridge = HTTP/1.1 over UDS with auto-batching | Boring, debuggable, and within the 1.5 ms p99 bridge budget (spike S6). |
| Secret refs are valid URLs substituted in Elixir before the host check | Plaintext never enters JS, and the owner's Discord example works. |
| Durable event hooks from an edge-local WAL consumer with its own budget and Oban spill | No DB row per event, and a broken hook can never stall ingest. |
| One `.d.ts` (03 §7) plus CI type-checking of every plan/docs `ts` block | The script API cannot drift across plans or docs. |
| Effects `{"t":"<family>.<snake_verb>","v":…}`; bridge ops `<family>.<snake_verb>` | One wire vocabulary for the shim, Elixir and docs. |
| Every action is an Op → REST, MCP and agent tools generated from one registry | Parity and one authz/audit path by construction. |
| In-house MCP server and OAuth 2.1 AS | Avoids LGPL and a beta dependency; the tool surface is generated anyway. |
| Dashboard as a TanStack Start SPA served by Phoenix | The server stays 100 % Elixir in production. |
| Monaco as the only code editor | One bundle, one theme and one language-service integration. |
| Standard Webhooks for every Ket-originated signature | Customers need one verifier. |
| Sentry-envelope compatibility at v1 | Mobile and every other Sentry platform get crash reporting at launch. |

## Global performance budgets

Reference node: 8 vCPU, 16 GB RAM, NVMe. Per node unless stated. Each row is a CI gate (micro benches per PR on hot paths, k6 nightly, soak weekly; 01 §11.3). Plans may tighten these but never loosen them without owner sign-off.

| # | Path | Throughput | p50 | p99 | Memory | Plan |
|---|---|---|---|---|---|---|
| P1 | Ingest accept, packed, 50 ev/req | 200k ev/s | 2 ms | 10 ms | ≤ 1 GB RSS | 02 §16 |
| P2 | Ingest accept, JSON, 1 ev/req | 30k req/s | 1.5 ms | 8 ms | — | 02 §16 |
| P3 | Ingest → queryable | — | 2 s | 5 s | — | 02 §16 |
| P5 | KPK decode | ≥ 1.5M ev/s/core | — | — | — | 02 §4 (spike S4) |
| P6 | Flag eval API, 20 flags | 50k req/s | 0.5 ms | 3 ms | snapshot ≤ 50 MB / 10k envs | 05 §15 |
| P7 | Server-SDK local flag eval | — | 2 µs/flag | 20 µs/flag (05 proposes 10 µs) | rules ≤ 256 KB gz/env | 05 §15 |
| P8 | Config propagation | — | 100 ms | 1 s | — | 01 §5.5 |
| P9 | AI proxy added latency, non-stream | 5k req/s | 2 ms | 10 ms | ≤ 64 KB/stream | 04 §19 |
| P10 | AI proxy TTFT overhead, stream | 10k concurrent | 1 ms | 5 ms | ≤ 64 KB/stream | 04 §19 |
| — | AI sync hook added (trivial, 1 prefetch) | 5k req/s | 1 ms | 6 ms | — | 03 §17 |
| P11 | Script invoke, warm | 10k inv/s (4 procs) | 0.8 ms | 5 ms | ≤ 1 GiB/proc | 03 §17 |
| P12 | Script cold load | — | 15 ms | 50 ms | — | 03 §17 |
| P13 | Bridge call | 50k calls/s | 0.2 ms | 1.5 ms | — | 03 §5.6 |
| P14 | User KV get/CAS | 100k ops/s | 20 µs local / 300 µs remote | 2 ms | ≤ 1 KB/user hot | 02 §9.5 |
| — | Computed read hit / miss | — | — | 3 ms / 15 ms | — | 02 §11 |
| P15 | Trends 30 d on 100M events, 1 CH node | 20 concurrent | 300 ms | 2 s | 4 GB CH | 02 §16 |
| P17 | Cached insight | — | 3 ms | 20 ms | ≤ 512 MB | 02 §10.8 |
| P18 | Management API | 2k req/s | 10 ms | 50 ms | — | 08 §3.5 |
| P19 | Crash ingest | 3k/s | 5 ms | 25 ms | — | 06 §6 |
| P20 | JS symbolication | 200/s | 100 ms | 2 s | map cache ≤ 1 GB | 06 §6 |
| P21 | Dashboard SPA | — | LCP ≤ 1.2 s cached / ≤ 2.5 s cold | route ≤ 100 ms | initial JS ≤ 250 KB gz | 08 §2.12 |
| P23 | Node idle footprint | — | — | — | ≤ 350 MB RSS | 01 §11 |
| P25 | Oban | PG ≥ 5k jobs/s, SQLite ≥ 500 | — | — | — | 01 §7.5 |
| P26 | Browser SDK | — | core ≤ 16 KB gz, flags +4 KB | — | — | 02 §14.4 |
| P27 | Identify/merge | ≥ 20k ops/s per env | 1 ms | 10 ms | ≤ 1M hot entries | 02 §8.3 |
| P28 | Hook dispatch at owner (dedupe + count + ctx) | 100k ev/s | 15 µs | 100 µs | — | 03 §6.3 |
| — | Durable hook backlog | — | — | ingest p99 unchanged with a 15-min-sleeping hook | hook WAL budget 2 GiB | 03 §17 |
| G2 | MCP `tools/call` overhead (no-op Op) | 3k req/s | 1 ms | 5 ms | ≤ 256 KB heap/request | 07 §9 |
| G7 | Agent TTFT overhead (excl. model) | — | 20 ms | 50 ms | — | 07 §9 |
| G9 | Concurrent agent runs | 500/node | — | — | ≤ 2 MB/run | 07 §9 |

## Open questions
- The overview inherits every open question. The deduplicated list with recommended defaults is in [10-decisions](10-decisions.md) "Owner decisions needed".

## Risks
- Scope: the matrix is a PostHog + Sentry + Statsig + Portkey + Customer.io union. Mitigation: the v1 column is the contract, and 09-roadmap gates every milestone on perf and conformance tests.
- Plan drift: mitigated by the CI jobs `plan-types` and `plan-registry` (01 §3.4), which make the plans testable artifacts.
