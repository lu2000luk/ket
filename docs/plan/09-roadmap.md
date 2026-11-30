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
| 147 | Native offload harness, profiling recipe and decision records | infra | Medium | `server/bench/native/*.exs` with fixtures exist for every 01 §11.4 candidate and `just bench native` runs them; `docs/guides/self-hosting/profiling.md` is written; each candidate has a Part 1 row "pending measurement" in 10-decisions. No benchmark run is part of this row. | 8, 24 |
| 148 | `ket_native` crate and behavior kernels (batch scoring, PCA, k-means++) | infra | Medium | Crate builds in the image and via `scripts/dmix`; forbid-unsafe, cargo-deny, clippy and fuzz targets run in the `native` CI job; kernels match their Elixir oracles on property tests; every call is chunked ≤ 100 ms; B6 holds on the reference runner. | 14 |
| 149 | Move measured-hot native candidates (GeoIP, murmur3, RowBinary encode, CH result decode) | infra | Medium | For each candidate whose harness misses its budget on the reference runner: moved to `ket_native` (RowBinary into `ket_wire`) with differential tests and a fuzz target; every other candidate is closed "no move" in 10-decisions (R-17). | 147, 148 |
| 150 | Behavior spaces and user behavior vectors | analytics | Medium | `behavior_spaces.*` Ops, REST and MCP; nightly and hourly jobs fill `ket.user_behavior_vectors` with frozen normalization, optional PCA and clusters; vectors visible on the user page and in `ket_sql`; fixture vectors match a reference computation; B1 and B2 hold on the reference runner. | 25, 30, 148 |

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
| 158 | `Ket.Git` object store and smart-HTTP server (one repo per project) | scripting | Medium | Real `git clone/fetch/push` (`git-interop` CI job, git ≥ 2.26) against `/<org>/<project>.git`; protocol v2 upload-pack, receive-pack with report-status, side-band-64k, atomic and push-options; Basic auth with the login password or a `pat`/`sat` key with the git surface, password refused when the org requires 2FA or SSO; pack fuzz target; limits enforced; R17–R19 hold on the reference runner. | 145, 52 |
| 159 | Env branches, deploy requests, branch builds and the editor branch picker | scripting | Medium | The repo is synthesized from current deployments (`env/<env>` per env, `main`); a push to `env/<env>` deploys with capability gates; to a protected env it is accepted as a pending deploy request that a second member approves, and dashboard deploys use the same request; free-branch pushes build versions deduped by tree sha; `-o ket.canary` works; dashboard saves, `scripts.deploy` and `scripts.rollback` write commits; `refs/ket/deployed/<env>` equals the live set. | 158, 58, 101 |
| 161 | Linked remotes: GitHub/Gitea/GitLab pull mirroring with auto-deploy | scripting | Medium | A webhook (three presets) or poll triggers a depth-1 fetch; the subtree is imported as a Ket commit on the mapped branch; `auto_deploy` off/canary/stable is honoured on env branches; a protected env gets a deploy request; mirrored branches reject pushes; R20 holds on the reference runner. | 159, 59, 53 |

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
| 151 | Behavior deltas: randomized and observational sources (CUPED per dim, propensity-adjusted DiD, shrinkage, SRM, min samples) | flags | Medium | `delta_source: randomized` uses only explore-arm and experiment SPLIT exposures; `observational` adds non-random switches with propensity weighting and overlap trimming and marks the model `biased`; per-dim Δ and se match a reference on fixtures, including a confounded fixture where the adjusted estimate beats the naive one; learning state below min samples; SRM failure blocks the model; B3 holds on the reference runner. | 150, 68 |
| 152 | Policies and the `policy` flag rule: weighted targets, linear scoring, batch assignment, configurable explore/holdout | flags | Medium | A multi-target weighted policy assigns fixture users as the reference solver does; `explore_bp`/`holdout_bp` are validated (0..5000, sum ≤ 5000, a comparison arm required) and settable from config, Ops, REST and scripts; `$policy.` KV is written only for changed users, with hysteresis; evaluator step 7p serves POLICY, explore SPLIT and holdout; exposures carry `policy_model`; flag-vectors conformance extended; B4 and B5 hold on the reference runner. | 151, 63, 28 |
| 153 | Policy evaluation, guardrails, scripts API, MCP and dashboard (presets, bias badge) | flags | Medium | The auto-created experiment reports policy vs explore vs holdout; injected harm halts the policy and fires `policy.halted`; `policies.target`/`policies.decide` hooks and the `behavior`/`policies` script API type-check and run; `/policies` pages offer the Conservative/Balanced/Aggressive presets and show the "possibly biased (observational)" badge. | 152, 69, 70, 49, 54, 102 |
| 154 | Behavior clusters and per-cluster deltas | flags | Medium | k-means clusters are stored per vector; per-cluster Δ is shrunk toward the global one; on a fixture with heterogeneous effects the per-cluster policy assigns better than the global-Δ baseline. | 151, 148 |
| 160 | `branch` flag type and branch-aware dispatch | flags | Medium | R-15 validation (scope selectors, unique priority, variant shapes, not client-visible, no hook or policy rule); several scoped branch flags route a user's handlers by specificity then priority, with per-script overrides and fallback to the env branch, matching the routing fixture table; changing a branch flag's env state requires `scripts:deploy` and creates branch deployments or a deploy request; exposures are logged; served branch versions are prewarmed; R16 holds on the reference runner. | 159, 63, 49 |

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
| 162 | Model variants (`:nitro`, `:floor`, `:free`, `:online`, `:thinking`, `:extended`) and request presets (`@preset/<name>`) | ai-proxy | Medium | Each variant changes target selection as 04 §25.1 specifies in routing tests; presets apply with request overrides and non-removable guardrails; `ai.presets.*` Ops. | 75, 76 |
| 163 | Plugins: web search (native + search-provider registry), file-parser (native / pdf-text / ocr) and response-healing | ai-proxy | Medium | The web plugin uses native search when supported, else a fake search provider, with normalized url_citation annotations in every format; pdf-text extracts fixture PDFs within limits and caches by sha256; malformed JSON fixtures are healed or re-asked (04 §25.2). | 74, 140 |
| 164 | Message transforms: middle-out, truncate-tool-results, strip-images-if-unsupported | ai-proxy | Medium | A prompt over the target context fits after middle-out with the system, first and last turns kept; transforms recorded and visible to hooks (04 §25.3). | 74, 75 |
| 165 | Endpoint stats and status, generation stats, usage.include, zero-completion insurance, app attribution | ai-proxy | Medium | `/ai/v1/models/{slug}/endpoints` and `/ai/v1/generation` match OpenRouter's shape on fixtures; empty-completion errors cost 0 against budgets; `app` dimension from HTTP-Referer/X-Title in rows and counters (04 §25.4). | 79, 76 |
| 166 | Batch and Files APIs, image edits/variations, audio translations, Bedrock Converse template, Gemini Interactions ingress | ai-proxy | Medium | Batch submit, poll and results against the mock provider's batch mode with reservations and per-item rows; files stored in Ket.Storage and usable by id; edits/variations/translations golden fixtures (04 §25.6). | 140, 141, 143, 139 |
| 167 | Semantic cache and moderation / prompt-injection guardrails | ai-proxy | Medium | Near-duplicate fixture prompts hit the semantic cache above the threshold and miss below; scope and opt-out rules tested; moderation and injection guardrails block fixture attacks (04 §25.8). | 83, 140 |
| 168 | AI evals: datasets, evaluators, runs, online sampled evals | ai-proxy | Medium | A run over a fixture dataset scores with every evaluator kind within its cost cap; online sampling writes eval rows (04 §25.8). | 83, 78 |
| 169 | Realtime WebSocket passthrough (OpenAI Realtime, Gemini Live) | ai-proxy | Medium | A recorded realtime session replays through the mock provider with auth, budgets reserved and settled, and no audio bytes in logs (04 §25.7). | 73, 79 |
| 170 | Multimodal chat inputs: audio, video and file parts across formats | ai-proxy | Medium | Translation golden fixtures for audio, video and file parts per target; unsupported cells rejected in strict mode or parsed via the file-parser plugin (04 §25.5). | 74, 163 |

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
| 113 | NL → insight and explain-this-chart | mcp-agent | Medium | Eval cases pass; a question InsightSpec cannot express escalates to the agent's SQL path (07 §5.10; transforms are #156). | 110, 30 |
| 114 | Agent eval suite on recorded fixtures ($0 budget) | mcp-agent | High | Eval suite runs in CI at zero model cost. | 110 |
| 115 | Anomaly detection, findings and digests | mcp-agent | Medium | Injected anomaly detected in fixtures. | 110, 30 |
| 145 | API key grants: permission/role × project/env × name pattern, creator ceiling, optional expiry, IP allowlist, surfaces | api | High | Legacy `scopes` keys behave unchanged; a `sat` with `flags:write` on staging only is denied on production; `match.flag` narrows `flags.update`; issuing a grant beyond the creator's permissions fails; a non-expiring `sat` can be created; IP allowlist and surface checks tested; P29 holds on the reference runner. | 5, 6 |
| 146 | API keys UI, rotation with grace, usage and audit; keys on MCP and git | api | Medium | `/:org/settings/api-keys` and `/account/tokens` edit grants with the matrix editor (90-day expiry suggested, "never" allowed); `keys.rotate` keeps the old token valid for the grace only; `keys.usage` lists calls by Op/surface/IP; a `sat` with `mcp:connect` lists only its tools on `/mcp` and confirmations apply; audit rows carry `key_id` and `via`. | 145, 98, 108 |
| 155 | SQL insights, transforms on the sandbox pool, view tiles and dashboard variables | dashboard | Medium | `kind: sql` insights save and cache; `insights.transform:<name>` runs capability-free on the sandbox pool within limits; view tiles render UiBlocks from transform output; transform-only scripts deploy with `insights:write` and a transform with any capability is rejected; Q15 holds on the reference runner. | 33, 49, 99 |
| 156 | Prompt → insight with SQL and transform authoring | mcp-agent | Medium | Eval cases (recorded fixtures, $0): questions outside InsightSpec produce KetQL plus a transform, rendered from result refs; save, add-to-dashboard and schedule-report are approved proposals. | 113, 155, 112 |
| 157 | Scheduled reports: frozen runs, delivery, optional AI narrative | dashboard | Medium | A weekly report runs on schedule in the project timezone, freezes tile results and delivers email/Slack/webhook without chart images; narrative numbers pass the validator; the run page is shareable by public link; Q16 holds on the reference runner. | 155, 105, 115 |
| 171 | Scratchpad server: `scripts.scratch_run` with the caller's permissions, live log stream, page context utils, promote to script | scripting | Medium | A scratch run reads with the member's permissions and is refused writes unless allowed (production needs confirm); logs stream within 1 s; `utils.scratchpad.*` load entities under the caller's permissions; nothing but an audit row persists (03 §22). | 52, 57, 98 |
| 172 | Scratchpad UI and "Open in scratchpad" on entity pages | dashboard | Medium | Run, cancel, allow-writes toggle and live console work against a mocked client; entity pages open it with their context (08 §13). | 171, 98 |
| 173 | Git repo browser: GitHub-style file list, file view, refs, commits, diffs, blame | dashboard | Medium | The project repo renders as a browsable tree with last-commit info per entry, file view, ref switcher with the deployed marker, commit diffs and blame (08 §13). | 158, 159, 98 |
| 174 | Agent helpers in the scratchpad and the script editor | mcp-agent | Medium | The agent writes, runs and iterates a scratch from a prompt using its logs; in the script editor it proposes accepted diffs and runs tests before deploy; eval cases on recorded fixtures (08 §13). | 110, 112, 171, 172 |
| 208 | `capabilities("all")`: manifest extraction, `granted_caps`, escalation diff, fine-grained grants, script-types, `@ket/script-test`, dashboard badge | scripts | Medium | `capabilities("all")` deploys only with `scripts:grant` (agent gets `confirmation_required`), the diff reads "+ all capabilities (current and future)", every `Grants` check passes for it while hook-variant allowlists still deny, `all` → object is a removal, the `.d.ts` and plan `.d.ts` agree, `@ket/script-test` honours it, the deploy page and script list show the badge (03 §9.4, R-26). | 52 |

## G · Marketing

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 116 | Messaging channels: email, in-app, webhook, push | marketing | Medium | Send through each channel in tests. | 49, 22 |
| 117 | Journeys engine and visual builder | marketing | Medium | Journey executes end-to-end in tests. | 116 |
| 118 | Broadcasts, preference center | marketing | Medium | Unsubscribe flow works. | 116 |
| 119 | Offers, referrals, tracked links and attribution | marketing | Medium | Attribution matches fixture journeys. | 28, 30 |
| 120 | CRM sync and lifecycle segments | marketing | Medium | Sync to a mock CRM. | 31 |

## H · Docs, ops & v1 release

R-30, plan 12: #230 (integrations framework) and #231 (proxy/CDN) first; then alerts (#232), external script sources (#233), OTLP (#235), imports (#243) and the Sentry/GlitchTip pull (#246) in parallel; the rest after their dependencies; #248 documents the whole set.

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 121 | Markdown docs: generated script, REST and MCP references | docs | High | docs CI green: snippets compile, links resolve. | 54, 106, 108 |
| 122 | Recipes: owner examples and identity verification guide | docs | High | Recipes tested by owner-examples job. | 121, 127 |
| 123 | llms.txt and docs MCP | docs | Medium | Docs MCP answers a search query. | 121 |
| 124 | Setup wizard, backups and restore drill | infra | High | Restore drill passes. | 10 |
| 125 | Prometheus metrics, OpenTelemetry and shipped alerts | infra | Medium | Grafana dashboards import and show data; Ket's own traces reach an OTLP collector when `KET_TELEMETRY_OTLP_ENDPOINT` is set. Scope: Ket's own process only; per-env export and the OTLP receiver are #235–#238, Ket-native alert rules mirroring the shipped Prometheus rules are #232 (R-30). | 10 |
| 126 | Helm chart, rolling upgrades, OIDC SSO and 2FA | infra | Medium | Rolling upgrade under load loses no events. | 10 |
| 127 | Owner example scripts contract tests in CI | scripting | High | owner-examples CI job green: routing, KV state and Discord request match. | 54, 50, 55, 76, 78, 88 |
| 128 | v1 soak, chaos and release | infra | High | All perf gates green 3 nights; v1 tagged. | 127, 97, 112, 122, 124, 146, 149, 153, 154, 156, 157, 160, 161, 230, 231, 232, 233, 234, 235, 236, 237, 238, 239, 240, 241, 242, 243, 244, 245, 246, 247, 248 |
| 230 | `Ket.Integrations`: kinds catalog, org/project/env installs with env overrides, vault credentials, inbound endpoints, health job, `integrations.*` Ops, `integrations` permission, settings pages | api | High | Tables, Ops and permission exist and are in REST/MCP; a fake kind with every capability passes create/test/health/delete on Postgres and SQLite; inbound endpoints reuse `Ket.Webhooks.Verify` (new schemes `bearer`, `grafana`, `cap`); `/:org/settings/integrations` and `/settings/integrations` render the catalog and forms from kind schemas against the mocked API with screenshot review (12 §2). | 6, 53, 56, 59, 104 |
| 231 | Proxy/CDN: `KET_TRUSTED_PROXIES` presets with daily range refresh, client-IP plug for the whole public listener, RFC 7239 and per-preset headers, CDN geo headers before GeoIP, `proxy_settings.*` with hot reload, `/_ket/whoami`, `/admin/network` | infra | High | Property tests: spoofed headers from untrusted peers never change the client IP; header ownership per preset holds; XFF rightmost-untrusted and `Forwarded` parsing match fixtures; geo precedence and the GeoIP country-match rule tested; API-key IP allowlists and audit see the client IP; a settings change reaches every node without restart; `KET_INGEST_TRUSTED_PROXIES` still works with a warning (12 §3). | 24, 145, 104 |
| 232 | Ops alert rules, incidents and the channel registry: metric catalog, minute evaluator on all analytics backends, routing, cooldown, quiet hours, resolves; ntfy, Gotify, Matrix, Mattermost, Telegram, Grafana IRM, Alertmanager, `script_job` channels; crash rules on integrations; `utils.notify`; `/alerts` Rules/Incidents tabs and `/admin/alerts` | infra | High | Each metric in the catalog fires and resolves on fixtures (ClickHouse and DuckDB suites, Doris goldens); state machine, flapping, quiet hours (suppress/defer) and repeat tests; every new channel tested against a local fake incl. 429 `Retry-After`; crash rules with `{integration}` actions behave as before; `utils.notify` types land in both .d.ts copies (12 §4). | 230, 88, 191, 57, 79 |
| 233 | External script sources: runtime `external`, eligibility from hooks.json, signed delivery with PII masking and ctx truncation, retries, invocation rows/logs/spans, deploy/canary/git, test runs; recipes for n8n, Node-RED, Activepieces, Windmill | scripting | High | Ineligible hooks are refused at deploy; an eligible hook delivers a Standard-Webhooks payload to a fake that verifies it; durable retries, 410/429 handling and the reply mode for `journeys.step` are tested; `script_invocations.runtime = external` with `external_ref` on all backends; the editor's test run shows the response (12 §5). | 230, 52, 57, 159, 61 |
| 234 | `@ket/n8n-nodes-ket` community node (Ket + Ket Trigger) and `@ket/piece-ket` Activepieces piece, manual publish workflow | sdk | Medium | Both packages build and lint in CI; `npx @n8n/scan-community-package` passes on the packed n8n package; the trigger nodes create, verify and delete an external script against the mocked REST API; the publish workflow is workflow_dispatch only (12 §5.5). | 233, 106 |
| 235 | OTLP/HTTP receiver: protobuf and JSON, gzip, partial success, auth, limits, edge WAL record kinds; `otel_spans`, `otel_traces`, `otel_logs`, `otel_metrics` on ClickHouse, DuckDB and Doris with retention, PII policy, DSR and user/session/crash/AI linking | analytics | High | Fixtures from the OTel Collector's exporters round-trip for all three signals in both encodings; limits produce correct `partial_success` counts; tables pass the shared suite on CH and DuckDB and goldens on Doris; DSR erase covers the tables; `ai_requests` stores the inbound trace id (12 §6.2). | 191, 193, 196, 23, 95 |
| 236 | OTLP gRPC listener on `KET_OTLP_GRPC_PORT` (Cowboy, `grpc_server`) | ingest | Medium | The OTel Collector's `otlp` exporter delivers all three signals over gRPC to the listener in a test; overload returns `RESOURCE_EXHAUSTED` with RetryInfo; an unset port starts nothing (12 §6.2). | 235 |
| 237 | OTel views: `/traces` list and waterfall, `/logs` search and live mode, `otel_metric` insight source, user Traces tab, crash/AI trace links | dashboard | Medium | Pages render against the mocked API with screenshot review per `apps/web/DESIGN.md`; `otel.*` Ops are in REST/MCP (12 §6.4). | 235, 99, 103 |
| 238 | Per-env OTLP export through `otlp` integrations: script invocation spans, AI GenAI spans, script logs; extends #125 (Ket's own telemetry stays there) | infra | Medium | A fake OTLP collector receives spans and logs with the documented attributes; retries honour `Retry-After` and drops are counted; sampling keeps errors (12 §6.3). | 230, 235, 125, 57, 79 |
| 239 | Grafana: Op `insights.frame` + Infinity provisioning and example dashboards, Grafana alert webhooks in (HMAC), annotations push for deploys, flag changes, releases and incidents | api | Medium | `insights.frame` returns tables Infinity's backend parser reads (fixture); Grafana webhook fixtures with and without the timestamp header verify and become incidents; annotations reach a fake Grafana API with the right tags (12 §7.1, §7.3, §7.4). | 230, 232, 107, 155 |
| 240 | Grafana data source plugin `packages/grafana-datasource` (query editor, KetQL with variables, annotations, Go backend for alerting), unsigned with private-signing docs | sdk | Medium | Plugin builds (frontend and Go backend with the opt-in Go pin) and its tests pass in CI; it loads in Grafana with `GF_PLUGINS_ALLOW_LOADING_UNSIGNED_PLUGINS` in a manual smoke check; queries go through `insights.frame` (12 §7.1). | 239 |
| 241 | Prometheus, Loki and Tempo connector kinds, External-query dashboard tiles, `connector_query` alert metric, typed script clients | analytics | Medium | Kind ops tested against recorded fixtures with limits enforced; a dashboard tile renders a PromQL range query against the mocked API; `ConnectorKind` and the clients land in both .d.ts copies; an alert rule on a PromQL query fires on a fixture (12 §7.2). | 230, 56, 155, 232 |
| 242 | Cap: stats import via share link or API key into `imported_aggregates`, capd webhooks (`cap` scheme), `utils.cap.verify` and Op `cap.verify`, Cap tiles | analytics | Medium | Fixtures of capd's `/share/<token>`, `/server/keys/<siteKey>` and `geo-stats` import idempotently; siteverify success/failure/expired paths tested against a fake; the `cap.event` payload is checked against the capd source and either imported live or documented as unsupported (12 §8). | 230, 243 |
| 243 | Analytics import framework and PostHog: adapters, cursors and runs, `events.source` and `imported_aggregates` on all backends, overlap modes, primary analytics source, live PostHog destination and history via batch export or HogQL; Ket as a non-collector | analytics | High | PostHog destination fixtures land as `import:posthog` events with merges and person props, reach `ctx.user` and cohorts, and dedupe on redelivery; a batch-export backfill from a fake S3 bucket resumes after interruption; `prefer_sdk` drops matching SDK duplicates; insights honour the primary source (12 §9). | 230, 23, 27, 191 |
| 244 | Umami and Matomo imports: 1 min live polling with overlap, history backfill, session/visit rebuild, Matomo Visits-Log-off fallback | analytics | Medium | Recorded API fixtures import idempotently with stable uuids; a growing Matomo visit adds only new actions; Umami Cloud rate limits are respected; the Visits-Log-off error marks the integration degraded and switches to aggregates (12 §9.2). | 243 |
| 245 | Plausible aggregates import (Stats API v2) and the aggregate-only UI states | analytics | Medium | Hourly and daily breakdowns import into `imported_aggregates` within the 600/h budget; web analytics and trends render imported metrics; user-level features show the aggregate-only notice (12 §9.5). | 243 |
| 246 | Sentry and GlitchTip crash import: history, webhooks (issue, error.created, event_alert) and polling, conversion into the crash pipeline, event_id dedupe, state write-back, forwarding out | crash | Medium | Recorded Sentry and GlitchTip API fixtures become Ket issues and occurrences linked to users with `$crash` events; `Sentry-Hook-Signature` verified; resolve in Ket issues the PUT and the echo is ignored; malformed GlitchTip Link headers fall back to time paging (12 §10.2). | 230, 87, 89 |
| 247 | Uptime Kuma (webhook in, status-page ping series, Ket health push monitor out) and Alertmanager receiver in | infra | Medium | Kuma webhook fixtures open and resolve incidents; the push job reports up/down from readiness to a fake; Alertmanager v4 payload fixtures become incidents keyed by fingerprint (12 §10.1, §10.3). | 230, 232, 243 |
| 248 | Docs: reverse proxy/CDN guide, Ket as a non-collector, alerts, OpenTelemetry, Grafana and one page per integration kind | docs | Medium | Markdown docs present and linked from the docs index; docs CI green (12 §13). | 121, 231, 232, 233, 235, 239, 243, 246 |

## I · Analytics backends & install

R-25, plan 11. #191 first; then DuckDB (#193–#195), Doris (#196–#198), the command surface (#199) and the dashboard (#205) in parallel; migrate, binaries and setup CLI after their dependencies; #207 verifies the whole track once.

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 191 | `Ket.Analytics` seam: backend behaviour, capabilities, dialect module, schema spec, ClickHouse moved behind it | analytics | High | Every former `Ket.CH` caller goes through `Ket.Analytics` and the boundary test proves a context naming `Ket.CH` fails to compile; `Ket.Ingest.Rows` is split into neutral rows + RowBinary encoder; `KET_ANALYTICS_DB` validated (default `clickhouse`); CH golden SQL of every existing compile test is byte-identical; `analytics-dialect` lint green; `Ket.CH.Repo` removed (11 §3). | 7, 30 |
| 192 | Shared analytics suite parameterized by backend, golden SQL harness per dialect | analytics | High | `Ket.AnalyticsCase` runs the 60 CH-backed test files under `backend:` tags; `mix ket.golden.update` writes `test/support/golden/{clickhouse,duckdb,doris}`; result-parity assertions between backends; Elixir funnel-fold oracle added (11 §8). | 191 |
| 193 | DuckDB backend: owner process, pools, migrations for every table, batch writer with insert tokens, writer-run exploded rollups, map table and `ket_canon` macro, Janitor TTL, backup | analytics | High | All 30 migration versions exist for DuckDB (parity test green); batcher, identity, cohorts and observe writers insert through it with exact replay dedup; rollups match CH on fixtures; Janitor expires rows; boot refuses DuckDB with more than one node (11 §6, §7.2). | 191 |
| 194 | DuckDB query dialect: every insight kind, cohorts, experiments, KetQL target and raw `duckdb` dialect, SQL editor parse-tree isolation | analytics | High | Trends, funnels (incl. correlation, `list_reduce` fold), retention, paths, stickiness, lifecycle, web, groups, revenue, experiments, release health and AI/script observability return the same results as ClickHouse on the shared suite; editor bypass cases fail on DuckDB (11 §4.3, §4.4). | 193, 192 |
| 195 | DuckDB stores: DSR erase/pseudonymize/export, retention, physical purge (rewrite), squash/unmerge, exports via `COPY` + upload | compliance | High | DSR store-registry test proves full erasure on DuckDB; retention and purge tests green; squash/unmerge tests green; batch export to file and S3 sinks works (11 §4.4). | 193 |
| 196 | Doris backend: MyXQL pools, Stream Load writer (labels, staging + labeled transaction or async-MV fallback), migrations for every table, UDAF registration, fake MySQL + fake Stream Load | analytics | High | Doris DDL goldens for all 30 versions; migrator idempotency, label replay, strict-mode bisection, 307 redirect and backoff run against `Ket.Test.FakeMySQL` and `Ket.Test.FakeStreamLoad`; the §7.5 transaction choice is recorded (11 §6, §7.4). | 191 |
| 197 | Doris query dialect, `ket_funnel` Java UDAF, editor users and row policies | analytics | High | Three-dialect goldens for every compiler case; UDAF golden runner matches the Elixir oracle on 200 generated funnels; editor DDL and query path run against the fake (11 §4.3, §7.6). | 196, 192 |
| 198 | Doris stores: DSR and retention (key-delete paging on Aggregate tables), `UPDATE`-based squash/unmerge/pseudonymize, canon join rewrite, exports `INTO OUTFILE` + paged sinks | compliance | High | DSR, retention, squash and export statements match goldens and run end to end against the fakes (11 §7.4). | 196 |
| 199 | Release command surface: `Ket.CLI`, Docker entrypoint passthrough, `ket schema`, `doctor`, `secrets`, `admin`, `analytics freeze`, `KET_SECRETS_DIR`, `KET_DATA_DIR` | infra | High | `docker run <image> <any ket command>` works (`eval`, `remote`, `migrate`, `schema status`, `doctor`); secrets load from `KET_SECRETS_DIR`; `Ket.CLI.Prompt` works with and without a TTY (11 §9). | 10 |
| 200 | Analytics write freeze and `ket migrate` for clickhouse, duckdb, doris | analytics | High | Op `analytics.freeze` holds batchers, pauses writer queues and is in REST/MCP; CH→DuckDB and DuckDB→CH migrate real data, CH/DuckDB→Doris against the fakes; interrupted runs resume from the checkpoint; counts and sampled checksums verify; rollups rebuilt or reseeded; the source is never written (11 §10). | 199, 193, 196 |
| 201 | `ket migrate` for turso, sqlite, postgres | infra | High | sqlite↔postgres migrate a fixture install with FK order, BLOB/UUID mapping and Oban jobs; turso under the `:turso` tag; refuses while a node heartbeats; resume and verify tested (11 §10). | 199 |
| 202 | Single-file binaries (Burrito) for Linux x64/arm64 and macOS arm64 with bundled workerd, esbuild, tsc, `ket-symbolizer` and native NIFs; manual workflow | infra | Medium | `binaries.yml` (workflow_dispatch) builds natively on the three runners, smoke-tests `version`, `doctor --offline` and the DuckDB self-test, and uploads the zips as artifacts; the binary runs every `ket` command (11 §11). | 199, 193 |
| 203 | Setup CLI: scriptc feasibility gate (Zig fallback), consola-like TUI kit, Docker and ghcr checks, all prompts incl. expert mode, container/network/volume creation | infra | High | The gate result is recorded in 10-decisions; on a clean Docker host `ket-setup` installs each analytics × app-DB combination (managed and existing) with nothing on the host but Docker objects; secrets only in the secrets volume (11 §12.1–§12.3). | 199 |
| 204 | Setup CLI: `bill.toml` writer and parser, `--bill` unattended install, reconcile and upgrade, status, uninstall; manual workflow for Windows x64, Linux x64/arm64, macOS arm64 | infra | High | A bill re-creates an identical install unattended; a tag change upgrades only the Ket container; uninstall removes only labeled containers and the network, volumes only with `--volumes`; `setup-cli.yml` uploads the four zips (11 §12.4–§12.6). | 203 |
| 205 | Dashboard: analytics backend in health and instance settings, freeze control, SQL editor dialect (Monaco mode, toggle, schema types, `needs_rewrite` banner) | dashboard | Medium | Pages render each backend's info and capabilities and the editor switches dialect against the mocked API; screenshot review per `apps/web/DESIGN.md` (11 §13). | 191, 98 |
| 206 | Docs: choosing a backend, DuckDB single container, Doris setup and "tested by fakes" note, `ket migrate`, binaries, setup CLI and bill reference | docs | Medium | Markdown docs present in the repo and linked from the self-hosting index; docs CI green. | 200, 201, 202, 204 |
| 207 | Track I verification: full matrix once | analytics | High | ClickHouse suite unchanged and green, DuckDB real suite green, Doris goldens and fakes green, `smoke-duckdb` single-container job green, migrate matrix green, both workflows produce artifacts (11 §8). | 194, 195, 197, 198, 200, 201, 202, 204, 205 |

## Later

| # | Issue | Area | Priority | Done when | Depends on |
|---|---|---|---|---|---|
| 43 | iOS (Swift) SDK | sdk | Low | — | 42 |
| 45 | React Native SDK | sdk | Low | — | 42 |
| 129 | Session replay (web and mobile) | crash | Low | — |  |
| 130 | Ad audience sync and ROAS import | marketing | Low | — |  |
| 131 | Semantic cache and AI evals (promoted to D as #167 and #168, R-22) | ai-proxy | Low | — |  |
| 132 | Notebooks, warehouse sources and importers | analytics | Low | — |  |
| 133 | Product tours, SMS and web push | marketing | Low | — |  |
| 134 | SAML and SCIM | infra | Low | — |  |
| 135 | Bedrock Converse API (as a custom template; promoted to D as part of #166, R-22) | ai-proxy | Low | — |  |
| 136 | Python SDK | sdk | Low | — |  |
| 137 | Flutter SDK | sdk | Low | — |  |
| 188 | Behavior policies later: tiny autoencoder embeddings (≤ 20 MB), Thompson-sampling exploration, real-time vector updates, interaction effects, group-unit policies | flags | Low | — | 153, 154 |
| 189 | Git later: SSH transport, write-back to remotes, flags/config-as-code files in the repo, LFS | scripting | Low | — | 161 |
| 190 | Report chart images and sandboxed iframe view components | dashboard | Low | — | 157 |
