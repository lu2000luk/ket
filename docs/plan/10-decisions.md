# 10 — Decisions

Status: draft v1 · 2026-11-20. Part 1 records decisions already made, in ADR style. Part 2 lists every open question from plans 01–09 that needs the owner, deduplicated, with a recommended default. Until the owner answers, the default is what the plans implement.

## Part 1 — Decision log

Fixed stack decisions (owner, not revisited): Elixir/Phoenix/OTP server; React + TanStack Start with coss ui; ClickHouse for analytics; Turso/libSQL or AlloyDB/Postgres for app data; self-hosted workerd for JS hooks with an Elixir bridge; Elixir owns script versions, activation, rollback and durable jobs.

| ID | Decision | Alternatives considered | Rationale | Where |
|---|---|---|---|---|
| ADR-01 | One Mix project / OTP app / release; `boundary` for contexts; `KET_ROLES` selects subtrees | umbrella; multiple releases | one artifact to self-host; compile-time boundaries without umbrella overhead | 01 D1–D2 |
| ADR-02 | IDs: UUIDv7, TypeID-style `prefix_` + base32 | ULID; bigint; UUIDv4 | time-ordered, 16 bytes in every store, typo-safe prefixes | 01 §4.2 |
| ADR-03 | UUIDv8 name-based ids for `usr_` and `iss_` only | UUIDv7 + lookup map in shard | zero-lookup identity at 200k ev/s, and grouping that converges | 01 §4.2, 02 §8.1, 06 §2.6 |
| ADR-04 | App DB through a `Ket.Repo` facade with two dialect families | Postgres only | fixed stack requires both; adapter-neutral schema rules keep it cheap | 01 D4, §5 |
| ADR-05 | ClickHouse via `ch` (HTTP RowBinary); `ecto_ch` only for low-volume reads | native-protocol client (none maintained); Ecto everywhere | proven in Plausible; the HTTP overhead is irrelevant at batch sizes | 01 D5 |
| ADR-06 | Ack after local WAL fsync; Ket batcher; no CH async inserts | CH async inserts; Kafka/Redpanda | p99 independent of CH; survives CH outages; no extra service | 01 D10, 02 §6.8 |
| ADR-07 | KPK v1 custom binary format; deflate-raw (browser), zstd (server), brotli reserved as codec 4 | JSON+gzip, MessagePack, Protobuf, CBOR | ~2.5× smaller than gzip JSON, no JSON parse, ≤ 2 KB encoder; brotli lacks Chromium support and an OTP decoder | 02 §4 |
| ADR-08 | Per-event `consent:u16` and `0x81 IDENTITY` section in KPK before the freeze | consent per batch; version bump later | mid-batch consent changes are exact; avoids a v2 for every SDK | 02 §4.4, §4.7 |
| ADR-09 | Events `ReplacingMergeTree` keyed `(env_id, event, date, cityHash64(distinct_id), uuid)`, Distributed sharding key `cityHash64(env_id, distinct_id)` | `user_id` in key; random sharding | exact dedup of retries after merge, shard-local per-user aggregation, squash can update `user_id` | 02 §7.2 |
| ADR-10 | Identity: override rows + query-time dictionary + daily literal-mapping squash, one mutation per partition per day | `dictGet` in mutations; per-env mutations; person table rewrites | deterministic on replicas; bounded write amplification | 02 §8.4 |
| ADR-11 | Identity owners partitioned by `phash2(anonymous_id, 32)` within an env | one owner per env | conflicts are per anonymous id; ≥ 20k identify/s per env | 02 §8.3 |
| ADR-12 | Config in per-node ETS snapshots invalidated over PubSub, with anti-entropy | DB reads with caches; Redis | no DB round trip on hot paths | 01 D6 |
| ADR-13 | `Ket.Shard` owner-routed user state on a dedicated `state` role (default: edge + scripts nodes) | ring over scripts nodes only; Redis | most hot callers are local or one hop away; serialized writes make CAS and counters exact | 01 D19, §7.3 |
| ADR-14 | **Ket user token** (HS256, customer-minted, ≤ 7 d) as the single end-user identity proof for all pk traffic, MVP; `identity_verified` on every row; verified-only per-user state by default | HMAC user hash (no expiry); JWT only for AI; no verification | public keys cannot prove identity; without this the owner's discount example could be exploited | 01 §4.7 |
| ADR-15 | Durable jobs on Oban OSS (Basic/Lite), PG notifier, in-house per-minute cron for scripts | Oban Pro; Quantum | no Pro dependency; dynamic cron is simple to own | 01 D8, §7.5 |
| ADR-16 | Durable event hooks via an **edge-local hook WAL consumer** with its own budget (2 GiB / 1 h) and Oban spill | Oban row per event; scripts nodes reading the WAL | 200k ev/s cannot write Oban rows; the WAL is node-local; a broken hook must never stall ingest | 01 D16, 03 §10.1 |
| ADR-17 | Event hooks dispatched through the user's shard owner: uuid dedupe → counter increment → ctx → invoke; KV writes carry idem keys | dispatch on the edge in parallel with the counter cast | exact `userTriggerCount`; effectively-once KV writes under at-least-once delivery | 03 §6.3 |
| ADR-18 | workerd OS processes under MuonTrap + cgroup v2; tenant code via `workerLoader`; watchdog kill/restart | V8 isolates in a NIF; Deno; Node vm | owner-fixed runtime; process boundary for runaway scripts | 01 D11, 03 R1–R3 |
| ADR-19 | Loader key `scv:<sha12>:<env8>` — one isolate per version × env | per version only | module globals and stashed handles can never cross staging ↔ production; costs 2–3× isolates | 03 §4.4 |
| ADR-20 | Capability tokens stay in the host worker; tenant code gets a per-invocation `InvocationBridge` RPC stub, revoked on completion | token passed into tenant JS | tenant code is untrusted; replay of another invocation's token is impossible | 03 §4.2 |
| ADR-21 | Bridge: HTTP/1.1 over UDS, JSON, auto-batching (fallback: one multiplexed WebSocket per process) | Cap'n Proto RPC | no maintained Elixir capnp-rpc; within the P13 budget | 03 §5.1 |
| ADR-22 | Secret refs are valid URLs `https://ket-secret.invalid/<name>`; `net.fetch` substitutes, then parses, then checks host against net grants and `allowed_hosts`, then SSRF-pins | `{{ket.secret:x}}` placeholders; plaintext secrets in JS | owner example 3 works; the host check sees the real host; plaintext never enters JS | 03 §5.5 |
| ADR-23 | Single script-API `.d.ts` in 03 §7; other plans list requested additions; CI `plan-types` type-checks every `ts` block in plans and docs | per-plan proposals | the four drafts conflicted in 20+ places | 01 D20, 03 §7 |
| ADR-24 | Wire vocabulary: effects `{"t":"<family>.<snake_verb>","v":…}`; bridge ops `<family>.<snake_verb>` (`ai.smart_decide`, `flags.set_state`); hook ids = dotted script-API paths; assignment-style registration only | camelCase effects; `onX(fn)` registration | one vocabulary for shim, Elixir, docs | 01 §15, 03 §7 |
| ADR-25 | Owner-name normalizations: `utils` only, `length`, `ctx.models(alias)`, `ctx.user` (nullable, `props`, `verified`), `setPriority(1..5)` (5 = most urgent), **`setModelReasoningEffort` kept**, `creation_date` → `props.creation_date` ?? `createdAt`, Discord `content`/`files`, `utils.file` | keep every owner spelling; rename `setReasoningEffort` | follows the owner's intent while staying consistent | 01 §15, 03 §8 |
| ADR-26 | Sync AI hooks in scripts that declare `ai:["decide"]` default to 400 ms / max 1000 ms; `smartDecide` resolves `undefined` on timeout | 50 ms everywhere; wrap in `hook({timeoutMs})` | owner example 1 works as written; the TTFT cost is shown at deploy | 03 §6.2, 04 §7.3 |
| ADR-27 | `FlagValue = JsonValue`; `flags.get` = value read; env-level change is `flags.flag(k).setState()` | `flags.get(k).setState()` | JSON flags and remote config; no name collision | 03 §7, 05 §10.3 |
| ADR-28 | Reserved user-KV namespace `$…` writable only by owning ops; reserved alias namespace `ket.*` | convention only | scripts cannot bypass `flags:override`/`offers:write` and validation | 01 §15, 02 §9.5 |
| ADR-29 | One KV read route `GET /c/v1/users/{id}/kv?keys=`; compute and fn routes in 02 §11.2 with an auth matrix | per-key path route | one route, one auth matrix, contract-tested | 02 §11.2 |
| ADR-30 | SQL editor: per-env CH users with `CONST` setting, `SQL SECURITY DEFINER` views, row policies TO the definer, no `dictGet`; CI row-policy check | single `ket_reader` with per-query setting; INVOKER views | INVOKER views would need base-table grants; dictionaries ignore row policies | 02 §10.7, 01 §6.5 |
| ADR-31 | Every Op in one registry → REST, OpenAPI, MCP tools, agent tools | hand-written API + separate MCP | parity by construction; one authz/audit path | 01 D13 |
| ADR-32 | In-house MCP server and OAuth 2.1 AS (CIMD + DCR) | `anubis_mcp` (LGPL-3.0); `boruta` (3.x beta) | license-clean, spec-current, bounded work because tools are generated | 01 D17, 07 §4 |
| ADR-33 | Agent models through Ket's own AI proxy (`ket.agent.main|quick|small`), traffic tagged `origin='ket_agent'` | direct provider SDK calls | one cost/audit/caching path; customer dashboards filter internal traffic | 07 §5.2, 04 §17.2 |
| ADR-34 | AI parameter support matrix: unsupported sampling params are dropped (header `x-ket-dropped-params`), efforts clamped, forced `tool_choice` → `auto` + strict tools in lenient mode, `400 unsupported_feature` in strict | pass through and let providers 400 | current Anthropic models reject non-default sampling params ([Opus 5.5 migration guide](https://platform.claude.com/docs/en/models/opus-5-5/migration-guide)); scripts must not break per target | 04 §5.3 |
| ADR-35 | `ReasoningEffort` superset `none|minimal|low|medium|high|xhigh|max` with per-target clamping | per-provider enums in scripts | one script works on every target | 03 §7, 04 §5.3 |
| ADR-36 | Prompt caching = OpenRouter semantics (cache_control passthrough, sticky provider routing, OpenRouter-shaped usage); cache key per provider+model | Ket-side response cache only | owner requirement | 04 §8 |
| ADR-37 | Crash transport = Sentry envelope; **Sentry-SDK compatibility at MVP** | Ket-only SDKs first | mobile and other platforms at launch for about 2 weeks of work | 06 §2.2, 01 §1 |
| ADR-38 | Symbolication in a Rust sidecar (`ket-symbolizer`, `symbolic`) over UDS | Elixir source-map parser; Sentry's symbolicator | `symbolic` covers every format; process isolation | 06 §2.5 |
| ADR-39 | Satisfaction estimation MVP slice (capture, heuristic v0, prefilled widget); learned model + judge v1 | all v1 | owner-listed feature | 01 §1, 04 §13 |
| ADR-40 | Standard Webhooks for every Ket-originated signature | Stripe-style `t=,v1=`; custom header | customers need one verifier; off-the-shelf libraries | 01 D18, 08 §3.3 |
| ADR-41 | Dashboard = TanStack Start SPA served by Phoenix; shell `_shell.html` | SSR with a Node server | the server stays 100 % Elixir | 01 D12, 08 U1 |
| ADR-42 | Monaco is the only code editor (scripts, SQL, JSON, expanded KEX) | CodeMirror for KEX | one bundle, theme and language-service path | 08 §2.4, 05 |
| ADR-43 | KEX: CEL-syntax subset compiled to KIR, the same interpreter in Elixir and every SDK | full CEL; JSONLogic | small, fast, portable, conformance-tested | 05 §3 |
| ADR-44 | Object storage: FS default, any S3-compatible; MinIO not bundled | bundled MinIO | MinIO community edition entered maintenance in Dec 2025 | 01 §7.6 |
| ADR-45 | Competitive additions with tiers: revenue analytics v1, funnel correlation v1, CRM sync v1, mobile push v1, web replay v1, notebooks/product tours/warehouse sources later | ship all at v1; skip | rationale per row in 01 §1 | 01 §1 |
| ADR-46 | Elixir hooks ("or via elixir and loaded dynamically") = operator-only trusted plugins | tenant Elixir; Luerl | the BEAM cannot sandbox tenant code | 03 §13 |
| ADR-47 | GeoIP lookup stays on `locus` (Erlang mmdb reader) — **no move** (R-17; #149 closed 2026-11-22 without a measurement run, owner ruling; re-open if `just bench native` shows the budget missed) | `maxminddb` crate in `ket_native`, DB read into memory, `ResourceArc` swap on reload | moves only if I5 geo p99 > 3 µs on the reference runner and the NIF is ≥ 3× faster in the same harness; harness `server/bench/native/geoip.exs` | 01 §11.4, 02 §3.4; #147, #149 |
| ADR-48 | RowBinary encode stays in Elixir (`Ch.RowBinary` via `Ket.Ingest.Rows`) — **no move** (R-17; #149 closed 2026-11-22 without a measurement run, owner ruling; re-open if `just bench native` shows the budget missed) | fused into the `ket_wire` decode output | moves only if encode is ≥ 15 % of edge CPU per event (I4); harness `server/bench/native/rowbinary_encode.exs` | 01 §11.4, 02 §6.4; #147, #149 |
| ADR-49 | murmur3 bucketing stays in Elixir (`Ket.Flags.Hash`) — **no move** (R-17; #149 closed 2026-11-22 without a measurement run, owner ruling; re-open if `just bench native` shows the budget missed) | 20-line NIF on the normal scheduler | moves only if F2 misses and the hash is ≥ 30 % of it; harness `server/bench/native/murmur3.exs` | 01 §11.4, 05 §4.1; #147, #149 |
| ADR-50 | ClickHouse result decode stays in Elixir (`ch` RowBinaryWithNamesAndTypes) — **no move** (R-17; #149 closed 2026-11-22 without a measurement run, owner ruling; re-open if `just bench native` shows the budget missed) | NIF decoder | moves only if a Q row returning ≥ 1M rows misses and decode dominates it; harness `server/bench/native/ch_result_decode.exs` | 01 §11.4, 02 §10.1; #147, #149 |
| ADR-51 | Git pack index / delta resolve in Elixir (`:zlib`, #158) — **no move** (R-17; #149 closed 2026-11-22 without a measurement run, owner ruling; re-open if `just bench native` shows the budget missed) | `gix-pack` (MIT/Apache-2.0) in `ket_native` | moves only if R18 misses; harness `server/bench/native/git_pack.exs` times the inflate + SHA-1 floor until `Ket.Git` exists | 01 §11.4, 03 §21; #147, #149 |
| ADR-52 | Behavior kernels (batch scoring, nearest centroid, PCA, k-means++, L2 logistic) are Rust from the start in `ket_native`; B6 **pending measurement** | Elixir/Nx kernels | new numeric kernels above ~10⁷ flops per call (R-17 exception); one call ≤ 25M multiply-adds, Elixir oracle in `test/support`; harness `server/bench/native/behavior_kernels.exs` | 01 §11.4, 02 §9.6, 05 §15; #148 |

---

## Part 2 — Owner answers (2026-11-20)

All 88 open questions were answered by the owner on 2026-11-20. These answers are binding and override any earlier default in plans 00–09. "Moot" means another answer made the question irrelevant.

### Cross-cutting rulings (override everything)

| # | Ruling |
|---|---|
| R-1 | **Self-host only, trusted.** Ket is mainly an in-house tool. Every install has one owner; every script author and dashboard member is a trusted admin. There is no hosted multi-tenant Ket Cloud: drop cloud billing, metering, Stripe, cloud cells/jurisdictions, free tiers, per-tenant quotas and tenant-isolation sandboxing. Keep resource limits (CPU, memory, timeouts) so a buggy script cannot take the server down, and keep end-user (public-key) security: end users of the customer's app are still untrusted. |
| R-2 | **No MVP tier.** Tiers are only **v1** and **later**. Everything previously MVP or v1 is v1. |
| R-3 | **App API parity.** Every feature that scripts or the dashboard can use is also available through the app API (secret-key REST), generated from the same Op registry (ADR-31). |
| R-4 | **Docs are markdown only.** No docs site and no domain. Docs live as markdown in the repo; references (script API, REST/OpenAPI, MCP) are generated to markdown. llms.txt and the docs MCP serve these files. |
| R-5 | **`.background` convention.** Hooks run synchronously (awaited; they may pull data). Appending `.background` to any hook path (e.g. `ai.conversation.newMessage.background`) registers an async variant that never blocks the request. |
| R-6 | **License: AGPL-3.0.** |
| R-7 | **Python, Flutter, Swift (iOS) and React Native SDKs move to later (2026-11-21).** React Native follows Swift/iOS (it wraps the native iOS and Android SDKs); roadmap #45 moved to Later, Linear OXU-178. The JS SDKs (`@ket/js`, `@ket/react`, Node server SDK) are written in TypeScript. Linear: iOS (Swift) SDK OXU-176 moved to Later; Python split into OXU-274 (Later); Flutter split into OXU-275 (Later); "Python, Go, Elixir, JVM SDKs and OFREP" renamed to "Go, Elixir, JVM SDKs and OFREP"; "React Native and Flutter SDKs" renamed to "React Native SDK", then React Native SDK (OXU-178) moved to Later too. |
| R-8 | **AI providers are data, not a vendor enum (2026-11-21), registered at org level or project level.** Owner choice "Org-level + project": an org provider is usable by every project of the org (key = org secret, writes need `ai:admin` at org scope); a project may override it (same slug, project wins) or disable it for itself; project providers keep per-env project secrets (04 §4.1, §11, §17.1). A provider is registered as `baseUrl` + `apiKey` + `apiType`, with `apiType` ∈ `openrouter \| anthropic \| google \| openai \| custom`; providers are basically all API-compatible, so the four built-in apiTypes cover Groq, Together, vLLM, Ollama, Azure OpenAI, Bedrock Mantle and the rest by changing `baseUrl`. `apiType: custom` **requires an attached script** (Ket JS hook scripts, 03) that converts both directions: the request from the selected client format into the provider's format, and the response (stream chunks and usage for accounting included) back into the selected format. 04 §4; roadmap #138, #139, #84. |
| R-9 | **The AI proxy supports more model kinds than chat (2026-11-21).** Supported kinds: chat, embeddings, rerank, image generation, video generation (async jobs), text-to-speech, speech-to-text (transcription), and decision models. "Decision model" = a model that returns a typed answer with probabilities instead of text, as TypeSafe's Jev does on OpenRouter's Decisions API (research in `docs/plan/research/ai-modalities.md`). All v1 (R-2), through the same keys, routing, budgets, hooks, logging and Ops as chat (R-3). 04 §24; roadmap #140 to #144. |
| R-10 | **Feedback sentiment options are configurable (2026-11-21).** Sentiment/rating choices are an ordered list set per project (the project default) that an environment may override as a whole (resolution: env override ?? project default ?? built-in default; owner, 2026-11-21), with an optional per-survey-question override on top of `{value, label, icon?, score}`: `value` is a stable key, `score` is a number in [0, 1] used for aggregation. Default set `negative` (0), `neutral` (0.5), `positive` (1). Configured in the dashboard and Op `feedback_settings.update` (R-3), delivered to widgets by `GET /i/v1/feedback/config`, exposed to scripts (`sentimentOptions`, `setSentiment(value)`); `score` stays in [0, 1] (owner confirmed); feedback rows freeze the chosen value, label and score at submit time; the satisfaction estimator and AI triage map to the configured options. 06 §3.6; roadmap #81, #90, #91. |
| R-11 | **Source ids and device types are registries, not enums (2026-11-21).** Platform (client source), device type and feedback source are project registries: built-in defaults plus project-defined entries (stable key, label, optional icon/category), stored as strings (`LowCardinality(String)`, no `Enum8`/`CHECK`). Config is validated strictly; unknown values in telemetry are kept as-is with an `unknown_registry_value` ingestion warning, never rejected. Exposed through Ops `registries.*`, REST, dashboard and script types (`Open<...>`, no closed unions). 01 §4.8; roadmap #4, #24. |
| R-12 | **Time windows cover minute, hour, day, week, month and year (2026-11-21).** Budgets, spend counters, `ctx.spending`, frequency caps, digests and insight intervals are no longer limited to day/month. One definition (01 §4.9): calendar-aligned windows in the project timezone (UTC default; day/week/month/year start at local midnight, week is ISO Monday, minute/hour are epoch-aligned) or rolling windows for rate limits and caps; counters are keyed by window start and reset by rollover. Roadmap #79, #82. |
| R-13 | **Slack attachments are `KetFile`s (2026-11-21).** `SlackMessage.attachments` takes `KetFile[]` like Discord `files`, uploaded via Slack's external file-upload API; that needs `botToken` (files:write) and `channel`, since incoming-webhook URLs cannot carry files. |
| R-14 | **Integer and enum flag types (2026-11-21).** Flags gain `value_type` `integer` (whole numbers in the JS-safe range) and `enum` (one of a declared, ordered member list), next to boolean, string, number and JSON. Variant values, overrides, hooks and script `setState` are validated against the type; enum members in use cannot be removed. SDKs add typed `getInt`/`getEnum` (wrong type → default with `TYPE_MISMATCH`), payloads carry the member list, OFREP serves integers as integers. Built in roadmap #63 (05 §2.1, §4.3, §19). |
| R-15 | **Branch flags (2026-11-21).** Flags gain `value_type` `branch`, next to the R-14 types. A project may have **any number** of branch flags; each is scoped to a set of scripts/hooks (`branch_scope` selectors `<script-glob>` or `<script-glob>#<hook-glob>`) and has a unique `branch_priority`. A variant names a base branch, optional per-script overrides from other branches, or no routing. For each handler the most specific matching scope wins (literal script + literal hook > literal script > glob script + literal hook > glob), then the lower priority number; a flag whose branch lacks that script falls through to the next flag and finally to the env's own branch (the owner's "a missing script comes from main"). Flags are evaluated only when in scope and once per invocation, so routing is cheap and deterministic, and branch versions use the normal version-affinity routing. Branch flags are never client-visible and cannot use a `flags.evaluate` hook or a `policy` rule; changing their env state is a deploy (`scripts:deploy`, capability and approval gates). Owner answer to OXU-287 Q6. 05 §2.1, 03 §21.7; roadmap #160. |
| R-16 | **Behavior policies (2026-11-21).** Per-user personalization by behavior vectors is a `policy` flag rule (any value type except `branch`): a policy has any number of weighted targets in a behavior space, per-variant delta vectors, and serves each user the variants that move them closest to the targets, with exploration, a holdout and guardrails that halt it on harm. `delta_source` is configurable per policy: `randomized` (default; only explore-arm and experiment exposures) or `observational` (also non-random switches, with propensity adjustment; such models are flagged "possibly biased" in the UI, API, MCP and scripts). Explore and holdout shares are configurable per policy through config, Ops/API and scripts; the dashboard offers presets Conservative (5 % explore / 10 % holdout), **Balanced** (10 % / 5 %, default) and Aggressive (20 % / 2 %). Behavior vectors are cheap normalized rates (no embeddings model); per-cluster deltas are v1; a tiny autoencoder (≤ 20 MB) is later. Owner answers to OXU-287 Q1–Q2. 05 §8.6, 02 §9.6; roadmap #150–#154. |
| R-17 | **Native offload rule (2026-11-21).** Rust only for measured-hot pure functions (a budget miss or ≥ 10 % of node CPU on the reference runner, ≥ 3× gain including NIF overhead, the Elixir version kept as the differential-test oracle) and for new numeric kernels. New native code goes in a second crate `ket_native`; `ket_wire` keeps its audited dependency set; untrusted complex formats go to sidecars. Harnesses are built now and run only when a developer asks. 01 §11.4; roadmap #147–#149. |
| R-18 | **Git-backed scripts (2026-11-21).** One repository **per project** at `https://<host>/<org>/<project>.git`, smart HTTP only (SSH later), implemented in Elixir as a view over Ket's storage. Environments are protected branches `env/<env-slug>` (e.g. `env/production`): a push there is a deploy to that env with the same gates as a dashboard deploy; when the env requires approval the push is **accepted** as a pending deploy request (`dpr_`) that a second member approves, exactly like a dashboard deploy. Other branches (`main` is the default) are free and reach users only through branch flags (R-15). Git auth: email + login password, except when the org requires 2FA or SSO, then only API keys (R-19). GitHub/Gitea/GitLab remotes are pull-mirrored with auto-deploy; write-back to remotes is later. Owner answers to OXU-287 Q3–Q5. 03 §21; roadmap #158, #159, #161. |
| R-19 | **Fine-grained API keys (2026-11-21).** Keys carry explicit grants (permission or role × projects/envs × an optional name pattern for flags, scripts, git branches, insights and dashboards), an IP allowlist and surfaces (REST, MCP, git), and never exceed their creator's permissions at issue. Expiry is **optional**: admins may create non-expiring keys; the UI suggests 90 days; rotation keeps the old token for a grace period. Usable in the app API, MCP and git. Owner answer to OXU-287 Q7. 01 §4.3–§4.6; roadmap #145, #146. |
| R-20 | **Prompt → insight, SQL insights and transforms (2026-11-21).** A dashboard prompt is answered with an InsightSpec or a KetQL query plus an optional transform script; saved SQL insights, view tiles, dashboard variables and scheduled reports build on it. Transforms run on the sandbox pool with zero capabilities, and anyone with `insights:write` may deploy transform-only scripts. Views use the closed UiBlock catalog; no custom HTML in the dashboard origin. Reports carry no chart images in v1 (later). Owner answers to OXU-287 Q8–Q9. 02 §10.9, 07 §5.10; roadmap #155–#157. |
| R-21 | **Browser SDK size budgets raised (2026-11-22).** `@ket/js` core ≤ 14 KB gz (was 12 KB), lazy computed chunk ≤ 1.25 KB (was 1 KB), lazy crash chunk ≤ 4.5 KB (was 4 KB); the other rows of 02 §14.4 are unchanged. Enforced by `scripts/ci/sdk-size.mjs`. Raised again on 2026-11-24 after Milestone E (consent #92, feedback #90): core ≤ 16 KB gz, lazy feedback send chunk ≤ 2 KB gz (was 1.5 KB). |
| R-22 | **AI proxy at OpenRouter parity (2026-11-22).** Milestone D covers everything a modern AI proxy offers: model variants and presets, plugins (web search, file parsing, response healing), message transforms, endpoint stats and status, multimodal inputs, batch/files/edits/translations, realtime, semantic cache, moderation guardrails and evals; the "later" rows of 04 §1 are promoted to v1 (04 §25, roadmap #162–#170). |
| R-23 | **Scratchpad (2026-11-22).** A one-off script runner in the dashboard and API: runs with the caller's own permissions, read-only by default with a per-run "allow writes" toggle (production needs confirmation), live logs, page context via `utils.scratchpad.*`, nothing saved but an audit row. Agent helpers in the scratchpad and the script editor come with track F; a GitHub-style git repo browser is added to the git page (03 §22, 08 §13, roadmap #171–#174). |
| R-24 | **Dashboard redesign (2026-11-24).** Milestone F redesigns every dashboard page, not only the shell: Linear/Vercel-like (neutral greys, one accent, hairline borders over shadows, dense 13px body, tabular numbers, quiet motion), one token set and shared building blocks, and screenshot reviews (Playwright with the mocked API, light and dark) before a page is done. The binding guide is `apps/web/DESIGN.md`. |
| R-25 | **Selectable analytics DB, `ket migrate`, single-file binaries and a setup CLI (2026-11-25).** (1) `KET_ANALYTICS_DB` = `clickhouse` (default, unchanged) \| `duckdb` (embedded via Hex `duckdbex` 0.7.1, MIT, dirty NIFs; the whole system in one container, mainly for testing) \| `doris` (MySQL wire protocol for queries via MyXQL, HTTP Stream Load for ingest), with **full parity** on both new backends: ingest writers, every insight kind, rollups, retention TTLs, DSAR erasure, cohort materialization, user/group/property stores, crash/feedback/AI/script-log tables, and SQL insights in each backend's own dialect (KetQL compiles per dialect; raw SQL uses the active backend's). Cluster mode stays ClickHouse/Doris only. Doris is tested only with golden SQL per dialect, a fake MySQL-protocol server and a fake Stream Load endpoint (no Doris container); DuckDB runs the real analytics suite. (2) `ket migrate <from> <to>` for app-DB kinds `turso \| sqlite \| postgres` and analytics kinds `clickhouse \| duckdb \| doris`: interactive prompts for both sides (prefilled from the env when they match) or flags, per-table progress (rows/s, ETA), batches, resumable checkpoints, row-count verification, server stopped or write freeze, the source never deleted. (3) Releases also ship as single-file Burrito (Zig) binaries for Linux x64, Linux arm64 and macOS arm64 bundling workerd, esbuild, tsc, `ket-symbolizer` and every NIF built natively per runner, from a manually triggered workflow that uploads zips as artifacts; the Docker image accepts any ket command. This amends OD-85 ("no single binary"); Docker stays the main distribution and Windows runs Ket through Docker. (4) A downloadable setup CLI (`ket-setup`) checks Docker and ghcr.io auth (asks for a `read:packages` token and logs in), pulls the image, asks every choice in a consola-like TUI (analytics DB, running or containerized, app DB, secret key, storage, ports, public URL, an expert path over every 01 §10.4 var), creates only Docker containers, one network and volumes, writes an optional secret-free `bill.toml` (secrets live in a Docker volume Ket reads) and re-runs unattended with `--bill` (also upgrades); uninstall removes containers and the network, volumes only on request. Written in zero-dependency TypeScript compiled by `scriptc` 0.4.16 (Apache-2.0), or in Zig with the same TUI if scriptc cannot produce a working binary; a manually triggered workflow builds Windows x64, Linux x64/arm64 and macOS arm64. Plan 11; roadmap #191–#207. |
| R-26 | **`capabilities("all")` (2026-11-25).** A script may declare `capabilities("all")` instead of a capability object: every capability at its widest level (`kv`, `users`, `computed`, `experiments`, `policies`: `"write"`; `events: "*"`; every connector `"write"`; `flags: "write"`; `ai: ["decide", "complete"]`; `jobs`, `offers`, `journeys`, `pii`: `true`), including capabilities a later Ket version adds. It is stored as `{"all": true}` in the manifest and in `granted_caps`, so deploying it is an escalation like any other (needs `scripts:grant`; agent/MCP actors get `confirmation_required`), the deploy diff shows "+ all capabilities (current and future)", and the dashboard marks such scripts with an "all capabilities" badge. Hook-variant allowlists still apply (a request-path sync hook still cannot `flags.set_state`), and the AI decision hook gets the `ai: ["decide"]` deadline. 03 §7, §9.2, §9.4; roadmap #208. |
| R-27 | **Hook output cache (`deps`) and late-bound model aliases (2026-11-25).** (1) A sync hook with a return value may declare `hook({deps: ["user.flags"], cacheTtlMs?}, fn)`: its result (return value plus returned effects) is cached under `sha1(script version sha1, hook id, registration index, env, fingerprint of the declared ctx paths)` and reused until a dependency's value changes, the script is redeployed (new sha1) or the TTL ends (default 24 h, max 7 d). Paths name ctx data (`user`, `user.props[.k]`, `user.flags[.key]`, `user.kv[.k]`, `user.cohorts`, `user.counts`, `conversation[.field]`, `request.<field>`, `input.<field>`, `config[.k]`, `env`). A hook that declares `deps` runs with a read-only bridge (no KV/user/flag/AppDB writes, `events.trigger`, `jobs`, `offers`, `journeys`; `net.fetch` GET/HEAD only), so a cache hit never skips a side effect; tests, replays and dry runs bypass the cache. (2) `ctx.models("<alias>")` returns a ModelRef whose `id` is the placeholder `$$ket:alias=<alias>` (metadata still readable; `resolvedId` is the current target, informational), so cached and stored results survive alias retargeting. The AI proxy resolves placeholders at use time (new stage 4b), first through the optional sync hook `ai.onRequest.resolveAlias`, else through the alias table and env routing rules. 03 §6.4, §7; 04 §7.1, §7.3b; roadmap #209, #210 (track I). |

### Answers

| # | Question | Answer |
|---|---|---|
| OD-01 | License | AGPL-3.0 (R-6) |
| OD-02 | Example 1 direction | Owner typo: meant `>`. **Newer** users (created within the last day) get the smarter model. Fix the recipe. |
| OD-03 | Example 2 cap | `Math.min` |
| OD-04 | `ctx.spending` scope | Always the **environment**. All user data, including per-user spending, lives under `ctx.user` (e.g. `ctx.user.spending`). |
| OD-05 | `ai.conversation.newMessage` | **Sync always** (awaited; may pull data). Async via `ai.conversation.newMessage.background` (R-5). |
| OD-06 | Priority scale | 5 = most urgent |
| OD-07 | `utils.today()` timezone | Project timezone |
| OD-08 | Elixir hooks | All code is trusted (R-1). Admins load Elixir hook modules dynamically, no sandbox. |
| OD-09 | Marketing messaging | v1 |
| OD-10 | Session replay | Later (web and mobile) |
| OD-11 | Mobile | Sentry-SDK compatibility in v1; **Android (Kotlin) first** native SDK, then iOS |
| OD-12 | Satisfaction estimation | Capture, heuristic, prefilled widget and learned model, all v1 (R-2) |
| OD-13 | Autocapture | Pageviews, clicks and heatmaps all v1 |
| OD-14 | Prompts/playground | v1 (R-2) |
| OD-15 | Public links and embeds | v1 (R-2) |
| OD-16 | Responsive dashboard | **Desktop only** |
| OD-17 | MCP vs agent order | In parallel |
| OD-18 | User KV product name | "User Store" (code name `UserKV`) |
| OD-19 | Verified identity default | On |
| OD-20 | Consent default | Auto by region |
| OD-21 | Cookieless EU default | No; auto opt-in for EEA |
| OD-22 | Consent proof after erasure | Keep pseudonymized 5 years |
| OD-23 | Per-subject backup crypto-shred (cloud) | Moot (R-1) |
| OD-24 | Cloud jurisdictions / HIPAA | Moot (R-1) |
| OD-25 | Key management | Env-var keyring default, KMS/Vault option, both v1 |
| OD-26 | No `pii:read` | Mask |
| OD-27 | Agent transcripts | 90 days, DSR-covered |
| OD-28 | AI feedback triage default | Off |
| OD-29 | Connectors to private networks | Allowed by default |
| OD-30 | Ctx capture rate | 1 % non-production, off in production (failures always captured) |
| OD-31 | Envs sharing end-user identity | **Opt-in link**: an env can be linked read-only to another env's users |
| OD-32 | ClickHouse floor | 25.8 LTS |
| OD-33 | ClickHouse Cloud | Best-effort |
| OD-34 | Packed-format decoder | **Rust NIF from the start** |
| OD-35 | Geo-IP | DB-IP Lite bundled, MaxMind optional |
| OD-36 | `user_set` column | Keep |
| OD-37 | User KV in insights | v1 (R-2) |
| OD-38 | Benchmark topology | Both; 1 node headline |
| OD-39 | Reference hardware | **4 vCPU / 8 GB / NVMe**; all published perf numbers re-based on it |
| OD-40 | WAL replication | No; document durable storage |
| OD-41 | Server auto-reset | No; SDK `reset()` required |
| OD-42 | HogQL-style SQL sugar | **Yes** |
| OD-43 | Computed value updates | **All four**: SSE, WebSocket, ETag polling and outbound webhooks |
| OD-44 | Valkey | Optional |
| OD-45 | Expression language | KEX subset |
| OD-46 | Default `bucket_by` | User |
| OD-47 | Rule type error | Rule does not match |
| OD-48 | Stats engine | Frequentist + sequential + CUPED; Bayesian available |
| OD-49 | Archived flags | Last value for 30 days |
| OD-50 | SDK local-eval p99 | 10 µs/flag (40 µs Python/Ruby) |
| OD-51 | Preference center | Ket-hosted |
| OD-52 | Ad audience sync / ROAS | Later |
| OD-53 | Per-user overrides on user page | Visible + editable, audit-logged |
| OD-54 | Flags build order | Stats module first, guards on top |
| OD-55 | AI log level | **Admin-configurable default** (metadata out of the box) and **per-request from scripts**, e.g. `ctx.logMode("full")` |
| OD-56 | Budget enforcement timing | v1 (R-2) |
| OD-57 | Raw provider/model passthrough | **Per-model setting**: a dashboard toggle allows direct access per model |
| OD-58 | Managed-key pricing on cloud | Moot (R-1) |
| OD-59 | 10k streams/node claim | Yes, LB TLS termination stated; re-measured on the 4 vCPU reference |
| OD-60 | LLM judge / estimate access | Opt-in; secret key only |
| OD-61 | Client abort | **Configurable per model and per request** (scripts or a KEX expression); default cancel |
| OD-62 | Bedrock | Mantle first, Converse later |
| OD-63 | `ket.auto` sticky pin | **Configurable TTL** (default 60 min) |
| OD-64 | Lenient translation | Lenient for `ket.auto` only; not the project default |
| OD-65 | Null keys in CH sort keys | Zero-UUID sentinel in sort keys |
| OD-66 | Agent model | Admin always picks **Fast** or **Smart** mode; settings define what each maps to. Defaults by available provider: Anthropic Smart `claude-opus-5-5` / Fast `claude-sonnet-5-5`; OpenAI Smart `sol 6.2` / Fast `terra 6.1`; Gemini Smart `gemini 4 neon` / Fast `gemini 3.8 flash`; OpenRouter Smart `gemini 4 neon` / Fast `terra 6.1`. Non-Anthropic names as given by the owner; confirm exact API ids at implementation. |
| OD-67 | MCP/agent confirmation | Standard |
| OD-68 | Agent provider on cloud | Moot (R-1) |
| OD-69 | Anomaly detection | On for production, findings only, no notifications until enabled |
| OD-70 | `connectors.query` via MCP/agent | Off, per-project opt-in, read-only |
| OD-71 | Docs MCP | Yes, v1; serves the markdown docs (R-4) |
| OD-72 | Agent eval budget | **$0/month**: CI evals run on recorded model fixtures / replayed responses; live-model evals only when a developer runs them by hand with their own key |
| OD-73 | Viewer read-only agent | Yes |
| OD-74 | workerd process count | **Very flexible; default 1** process, configurable |
| OD-75 | Domains | None for now; docs are markdown only (R-4); SDKs require an explicit host |
| OD-76 | npm imports in scripts | **Imports via esm.sh, any package allowed** (resolved and pinned at deploy) |
| OD-77 | Cloud free tier / dedicated pools | Moot (R-1) |
| OD-78 | Docs versions | Latest only |
| OD-79 | CH backup target | Local disk, S3 documented |
| OD-80 | Support window | No formal policy; in-house tool, security fixes ship when they ship |
| OD-81 | Cloud quota policy / meters | Moot (R-1) |
| OD-82 | Billing provider | Moot (R-1) |
| OD-83 | Image registry | `ghcr.io/<org>/ket` |
| OD-84 | Org-level outbound webhooks | v1 |
| OD-85 | Single binary | No, Docker only |
| OD-86 | One hostname for ingest + AI proxy | **Yes**, routed by path |
| OD-87 | Workspace above org | No |
| OD-88 | Roadmap shape | Parallel tracks toward one v1 release, no date |

## Risks
- Trusted-code mode (R-1) means a compromised admin account can run arbitrary code on the server. Mitigation: SSO/2FA for admins and an audit log of every script deploy.
