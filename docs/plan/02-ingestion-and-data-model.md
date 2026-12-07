# 02: Ingestion pipeline and analytics data model

Status: draft v1, 2026-11-20, updated for the owner answers in `10-decisions.md` Part 2 (R-1..R-6, OD-01..OD-88). Owner: principal engineer (ingest and data).
Deployment model (R-1): self-host only, one owner per install, every dashboard member and script author is a trusted admin. Environments still isolate staging from production, RBAC still applies to members, and end users of the customer's app (public keys) stay untrusted. Tiers are **v1** and **later** only (R-2).
Scope: the event model, capture and enrichment, the **KPK packed wire format**, the JSON and compatibility endpoints, the ingest edge, the full ClickHouse data model, identity resolution, the user data store (including where User KV lives), the query layer (insights, cohorts, SQL editor, caching), the computed-data read API, export and import, and the SDK plan.
Out of scope, used only through interfaces (see §17): flag evaluation semantics, script runtime, crash grouping and symbolication, AI proxy internals, messaging, the UI, and the compliance workflows.

Binding conventions: `01-architecture.md` (§15 naming, §16 glossary, §11 budgets). Where this plan needs something new from 01 (one ID-scheme exception, a few env vars), §17.1 says so explicitly.
Markers: **[added]** means a feature the owner did not list, **[verify]** means a fact to re-check at kickoff, **[spike]** means a time-boxed experiment with a fallback.

---

## 0. Decisions at a glance

| # | Decision | Choice | Why |
|---|---|---|---|
| I1 | Wire format | **KPK v1**: a custom, self-contained binary batch. It has a 36-byte uncompressed frame header, a compressed body, a per-batch string table, a shared-context table, per-event-name schemas (positional typed fields plus a presence bitmap), and LEB128 varints. | On the synthetic web batch in §4.12 it is about 2.5× smaller than JSON+gzip. Decoding it needs no JSON parse, and the browser encoder is ≤ 2 KB gz. |
| I2 | Compression | `deflate-raw` (browser via `CompressionStream`, mobile via zlib) and `zstd` (server SDKs). `gzip` is accepted. Codec id 4 = brotli is **reserved** (not accepted in v1). | `CompressionStream` has no zstd in any browser. `CompressionStream('brotli')` exists in Safari 18.4+ and Firefox 147+ but not in Chromium ([caniuse zstd](https://caniuse.com/mdn-api_compressionstream_compressionstream_zstd), [caniuse brotli](https://caniuse.com/mdn-api_compressionstream_compressionstream_brotli)), so deflate-raw stays the browser default. OTP 28+ ships `zstd` and `zlib`, so decompression stays in OTP. OTP has **no brotli decoder**; enabling codec 4 means adding the Rust `brotli` crate to the `ket_wire` NIF (§4.14), and only if `bench/wire_size` shows a worthwhile size win on the fixture corpora. SDKs feature-detect brotli only once the server advertises it in `/i/v1/capabilities`. |
| I3 | Durability | Ack after the local WAL fsync (01 D10). App-side batching to ClickHouse; **no CH async inserts**. | p99 stays independent of CH health, and the edge survives CH downtime. |
| I4 | Dedup | Three layers: (a) an edge `batch_id` cache (5 min), (b) WAL replay with `insert_deduplication_token`, (c) `events` is a `ReplacingMergeTree` whose sort key ends in `uuid`, with Distributed sharding key `cityHash64(env_id, distinct_id)` so retried copies co-locate on one shard. Script hooks dedupe separately by event uuid at the user's shard owner (03 §6.3). Event uuids are client-generated or derived from `batch_id` plus the event index. | At-least-once delivery with exactly-once results after merges, and no lookups on the hot path. |
| I5 | User ids | **`usr_` ids are derived deterministically**: `user_id = UUIDv8(SHA-256(env_id ‖ kind ‖ distinct_id))`. Merges are recorded as overrides, applied at query time through a CH dictionary, and later "squashed" into `events`. | The edge needs zero identity lookups at 200k ev/s, and the edge stays stateless. This is the same override-plus-squash idea PostHog uses ([handbook](https://posthog.com/handbook/engineering/person-processing)). Registered as a UUIDv8 exception in 01 §4.2. |
| I6 | User properties | CH `user_properties`: one row per (env, user, key), `ReplacingMergeTree(version, is_deleted)`. The version encoding makes `$set` beat `$set_once`, makes the latest `$set` win, and makes the earliest `$set_once` win. | The design is order-independent, idempotent, rebuildable from events, and needs no read-modify-write anywhere. |
| I7 | User KV | **Hot store**: the `Ket.Shard` owner ETS, durable in the app DB `user_kv_entries`. CH gets only an optional change log (v1). | CAS semantics, read-after-write, and a 2 ms p99 are impossible on CH. |
| I8 | Properties column | CH native `JSON` (production-ready since 25.3 ([docs](https://clickhouse.com/docs/sql-reference/data-types/newjson))). It is inserted as a JSON string in RowBinary with `input_format_binary_read_json_as_string=1` ([RowBinary settings](https://clickhouse.com/docs/interfaces/formats/RowBinary)). Hot properties are promoted to real columns at ingest. | Typed subcolumns, without hand-maintained materialized columns for the long tail. |
| I9 | Events sort key | `(env_id, event, toDate(ts), cityHash64(distinct_id), uuid)`, `SAMPLE BY cityHash64(distinct_id)`. | Prunes on env+event+date and supports sampling. `user_id` stays out of the key so the squash can `UPDATE` it. |
| I10 | Query layer | An insight AST (JSON) is compiled by `Ket.Query` into parameterized CH SQL that uses `windowFunnel`, `retention`, and array functions. Pre-aggregated MVs serve the cheap cases. | One AST serves the UI, REST, MCP, and the agent. |
| I11 | SQL editor | **KetQL** (HogQL-style sugar over ClickHouse SQL, OD-42) is translated in Elixir to plain CH SQL (§10.7). The result runs as a per-environment CH user (`ket_sql_<env>`) that carries a **CONST** custom setting `SQL_ket_env_id`. That user gets `SELECT` only on `ket_sql.*` views defined **`SQL SECURITY DEFINER`** (definer `ket_sql_definer` holds base-table SELECT); row policies keyed on `getSetting('SQL_ket_env_id')` apply to the definer's reads; no `dictGet`, no `CREATE TEMPORARY TABLE` or source grants, so table functions are impossible. | Environment scoping (staging vs production, per-env RBAC, env-scoped `ket_sk_` keys) is enforced by CH itself. The KetQL translator is never the boundary, so a translator bug can produce a wrong query but not a cross-env read. Spike S3 picks shared vs per-env views. |
| I12 | SDK core | One reference implementation (`@ket/js`) and a written SDK contract (`packages/wire/SDK_SPEC.md`). Every SDK passes the golden-vector conformance suite. | Consistent behavior across 11 SDKs. |
| I13 | KPK decoder | **Rust NIF from the start** (OD-34): crate `native/ket_wire` via `rustler`, built into the Docker image (OD-85). It decodes the decompressed body, merges contexts, extracts promoted keys, applies PII drop/hash and writes the `properties` JSON text in one pass (§4.14). Large batches run on dirty CPU schedulers; the crate forbids `unsafe` and is fuzzed in CI. | Decoding plus JSON text encoding is the largest per-event CPU cost on the edge; doing it in one native pass keeps the 4 vCPU reference node (OD-39) within budget. |
| I14 | Computed-data updates | Four delivery paths, all v1 (OD-43): SSE and WebSocket push on `/c/v1`, ETag polling, and outbound webhooks (`computed.updated`) (§11.3). | Apps choose push, poll or server-to-server without Ket inventing a client protocol per platform. |
| I15 | App API parity | Every capability in this plan (ingest, user data store, User Store KV, computed data, insights, KetQL, cohorts, exports, tail) is reachable with an env `ket_sk_` key through the app REST API, generated from the same Op registry as the dashboard, MCP and script bridge (R-3, §15). Nothing here is script-only or dashboard-only. | One contract to test; customers automate anything they can click. |

---

## 1. Feature inventory (this plan's scope)

Owner-listed features are unmarked. Tiers (R-2): v1 = the one release all tracks build toward (OD-88), later = backlog.

| Area | Feature | Tier | Notes / competitive reference |
|---|---|---|---|
| Events | `track`, `identify`, `alias`, `group`, `page`, `screen` | v1 | Segment/PostHog call shapes |
| | Super properties / `register` (props attached to every event) **[added]** | v1 | Mixpanel, PostHog |
| | Server-side event API with trusted timestamps (`ket_sk_`) **[added]** | v1 | |
| | Historical import endpoint (`/i/v1/import`, no hooks, no skew correction) **[added]** | v1 | Mixpanel import API |
| | Drop-in compat endpoints (PostHog `/e`, `/batch`; Segment `/v1/*`) **[added]** | v1 | migration path |
| Packed format | KPK v1 binary batches + JSON fallback; Rust NIF decoder (OD-34) | v1 | — |
| | zstd trained dictionaries per SDK family **[added]** | later | only if `bench/wire_size` shows ≥ 20 % gain |
| Capture | Auto pageview / screen + SPA history tracking, `$pageleave` **[added]** | v1 | PostHog, GA |
| | Mobile lifecycle events (`$app_installed/updated/opened/backgrounded`, deep links) **[added]** | v1 | Amplitude, Firebase |
| | Click / form / change autocapture with element chains **[added]** | v1 (OD-13) | PostHog autocapture |
| | Rage clicks **[added]** | v1 | PostHog, Hotjar |
| | Dead clicks **[added]** | later | PostHog, Hotjar |
| | Web vitals (`$web_vitals`: LCP, INP, CLS, TTFB) **[added]** | v1 | PostHog web analytics |
| | Heatmaps (click maps from all clicks, scroll maps from `$pageleave` depth) **[added]** | v1 (OD-13) | PostHog heatmaps, Hotjar; §3.1, §7.6 `heatmap_points` |
| | AI interaction capture (`$ai_interaction`: copy, regenerate, edit, dwell, abandon, thumbs) **[added]** | v1 | feeds owner's "user message satisfaction estimation" (capture, heuristic, widget and learned model all v1, OD-12) |
| Sessions | Client session ids (30 min idle / 24 h max), server `sessions` aggregate | v1 | |
| Devices | Device id, OS, versions, model, app version/build, screen, locale, timezone | v1 | owner's "Devices and OSes" |
| Enrichment | Geo-IP (country, region, city) from a bundled DB-IP Lite mmdb; MaxMind optional (OD-35) **[added]** | v1 | |
| | UA parsing + bot filtering (UA list, `webdriver`, datacenter ASN, tag-or-drop policy) **[added]** | v1 (behavioral bot signals later) | |
| | UTM / click-id / referrer parsing into columns **[added]** | v1 | attribution basis |
| | Clock-skew correction | v1 | |
| Privacy | IP not stored by default; IP truncation; property PII hashing/drop | v1 | owner's "Legal compliance" (ingest side) |
| | Cookieless mode (daily-salted hashed id, no client storage) **[added]** | v1 (opt-in, not a regional default, OD-21) | Plausible, PostHog cookieless |
| | Consent gating in SDKs (opt-in/opt-out, GPC/DNT respect option; default `auto` by region, OD-20) **[added]** | v1 | |
| Identity | Anonymous → identified merge, alias, conflict guard, unmerge | v1 | PostHog persons |
| | Group (account) profiles, ≤ 5 group types per project **[added]** | v1 | PostHog groups, Amplitude accounts |
| | Opt-in read-only identity link from one env to another env's users (OD-31) | v1 | §8.6 |
| User data store | Profile (props), triggered events, devices & OSes, interaction behavior, timeline | v1 | owner-listed |
| | User Store: per-user KV (code name `UserKV`, OD-18), script/server/app-API writable | v1 | owner-listed |
| | Behavior metrics materialized per user (engagement score, RFM) **[added]** | v1 | Amplitude user lookup |
| Query | Trends (total, DAU/WAU/MAU, sum/avg/percentiles of a property, formulas) | v1 | |
| | Funnels (ordered/strict/unordered, conversion window, breakdown, time-to-convert) | v1 | |
| | Retention (first-time / recurring) | v1 | |
| | Paths, stickiness, lifecycle | v1 | |
| | Cohorts (dynamic behavioral + property, static CSV) | v1 | |
| | Breakdowns, comparisons to previous period, test-account filter **[added]** | v1 | |
| | Sampling (10 % / 1 % via `SAMPLE BY`) **[added]** | v1 | Amplitude, PostHog |
| | SQL editor: KetQL (HogQL-style sugar) and raw CH SQL, CH-enforced env scoping **[added]** | v1 (OD-42) | PostHog HogQL |
| | User Store values in insights and KetQL (OD-37) | v1 | via `user_kv_changes` |
| | Web analytics rollups (pages, referrers, UTM, devices, geo) **[added]** | v1 | Plausible, PostHog web |
| | Result caching + singleflight; incremental refresh **[added]** | v1 | |
| | Live events tail / debugger **[added]** | v1 | PostHog activity |
| Computed | Request computed data (`/c/v1`), public vs secret values, identity verification (Ket user token, `require_verified_identity` default on, OD-19) **[added]** | v1 | owner-listed; Statsig ID lists |
| | Change delivery: SSE, WebSocket, ETag polling, outbound webhooks (OD-43) | v1 | §11.3 |
| Export | S3/GCS/Azure Parquet batch export **[added]** | v1 | PostHog batch exports |
| | BigQuery / Snowflake load **[added]** | v1 / later | Amplitude, Mixpanel |
| | CSV / Parquet download of any insight or SQL result **[added]** | v1 | |
| | Importers (PostHog, Mixpanel, Amplitude, Segment exports) **[added]** | later | |
| Governance | Ingestion warnings table + UI **[added]** | v1 | PostHog ingestion warnings |
| | Event & property definitions auto-discovered, types, descriptions, verified/hidden **[added]** | v1 | Mixpanel Lexicon |
| | Block events / drop properties / PII tags at edge **[added]** | v1 | Amplitude Govern |
| SDKs | JS (browser + Node + workers), React | v1 | |
| | Next.js, Python, Go, Elixir **[added: Elixir]** | v1 | |
| | Android (Kotlin), the first native SDK, then iOS (Swift) (OD-11) | v1 | mobile crashes before the native SDKs land: Sentry SDK compatibility (06) |
| | React Native, Flutter, Rust **[added]** | later | |
| | Unity, .NET, Java (server), PHP, Ruby **[added]** | later | community-tier |

Open questions: none. Decided here: app databases reached through connectors (03) are not an analytics query source; there are no warehouse-style joins against them.

Risks
- The SDK count (11+) is a large maintenance surface. Mitigation: the written contract, golden vectors, and conformance CI. Community-tier SDKs ship only events and remote flags.

---

## 2. Event model

### 2.1 Logical event (the normalized form every endpoint produces)

| Field | Type | Required | Source | Notes |
|---|---|---|---|---|
| `uuid` | UUID (v7 client, or derived §4.9) | yes (derived if absent) | SDK | dedup key |
| `event` | string ≤ 200 B UTF-8 | yes | SDK | `$`-prefix reserved for built-ins |
| `ts` | epoch ms | yes | SDK clock, corrected §6.5 | |
| `distinct_id` | string ≤ 200 B | derived | `app_user_id` if present, else `anonymous_id` | basis of `user_id` |
| `anonymous_id` | string ≤ 200 B | one of anon/app | SDK | |
| `app_user_id` | string ≤ 200 B | one of anon/app | customer | spec's `ctx.user.appId` |
| `session_id` | UUID (`ses_`) | no | SDK | UUIDv7, so start time is embedded |
| `device_id` | UUID (`dev_`) | no | SDK (context) | non-UUID strings are hashed to UUIDv8 |
| `client_id` | UUID (`cli_`) | derived | key binding or `$client` context | spec's `ctx.clients("server")` |
| `context` | map | no | SDK | device/app/lib/locale; promoted to columns |
| `properties` | map (depth ≤ 8, ≤ 512 keys) | no | caller | free-form |
| `set` / `set_once` / `unset` | map / map / list | no | caller | user-property ops; allowed on any event |
| `groups` | map type→key | no | caller | v1 |

Built-in event names (all `$`-prefixed snake_case; registry in `Ket.Events.Builtin`): `$pageview`, `$pageleave`, `$screen`, `$identify`, `$create_alias`, `$groupidentify`, `$set` (property-only event), `$autocapture`, `$rageclick`, `$heatmap` (stored in `heatmap_points`, not `events`; §3.1), `$web_vitals`, `$app_installed`, `$app_updated`, `$app_opened`, `$app_backgrounded`, `$deep_link_opened`, `$session_start` (synthetic, never stored, query-time only), `$crash` (crash plan), `$feedback` (feedback plan), `$ai_request` / `$ai_interaction` (AI plan / §3.7), `$flag_exposure` (flags plan; stored in `flag_exposures`, not `events`), `$survey_shown` / `$survey_response`, `$message_shown` / `$message_clicked` / `$message_dismissed` (in-app messages, 05 §11.6; `$message_key` required), `$opt_in`, `$consent`.

Call → normalized event mapping:

| SDK call | `event` | Payload |
|---|---|---|
| `track(name, props)` | `name` | `properties = props` |
| `identify(appUserId, set?, setOnce?)` | `$identify` | `app_user_id` set; previous `anonymous_id` kept; `set`/`set_once` |
| `alias(newId, previousId)` | `$create_alias` | `properties.$previous_id` (sk only when both are identified ids, §8.3) |
| `group(type, key, props)` | `$groupidentify` | `properties.$group_type`, `$group_key`, `set = props` |
| `page(name?, props)` | `$pageview` | `$current_url`, `$title`, `$referrer` |
| `screen(name, props)` | `$screen` | `$screen_name` |
| `setUserProperties(set, setOnce)` | `$set` | |

### 2.2 Limits (enforced at edge; violations become ingestion warnings, never a whole-batch failure)

| Limit | Value | On violation |
|---|---|---|
| Compressed request body | 1 MiB | 413 (SDK splits batch) |
| Uncompressed body | 4 MiB | 413 |
| Events per batch | 1000 | 400 `batch_too_large` |
| Event name / distinct id / property key | 200 B | event rejected (`name_too_long`) / key dropped |
| String value | 64 KiB | truncated + warning |
| Properties per event | 512 | extra dropped + warning |
| Nesting depth | 8 | subtree stringified + warning |
| Single event encoded | 256 KiB | rejected |
| Event age | ≤ env `retention_days` | older dropped + warning; > 7 d → warning only |
| Future ts | > received + 1 h after correction | `ts := received_at`, `$ts_adjusted=true` |

KPK: nesting depth and the 256 KiB event size are wire rules (packages/wire/SPEC.md §5, §9): conforming SDK encoders stringify deeper subtrees and drop oversized events, so a KPK frame that breaks them is `invalid_frame`. Every other limit is applied to KPK events as on JSON.

Open questions: none. Decided here: there is no PostHog-style `$merge_dangerously` from clients; merging two identified users needs `alias` with `ket_sk_` or `users.merge` (§8.2), because public keys are held by untrusted end users.

Risks
- The `$` namespace is shared with PostHog-compat payloads. Unknown `$` events from compat endpoints are stored as-is with a warning, not rejected.

---

## 3. Capture and enrichment

### 3.1 Autocapture (browser, `@ket/js`)

| Capture | Tier | Mechanism | Privacy default |
|---|---|---|---|
| `$pageview` on load + `history.pushState/replaceState/popstate` | v1 | patched history + `popstate` listener | URL query params in `KET_SDK` denylist stripped (`token`, `code`, `password`, `email`) |
| `$pageleave` with `$prev_pageview_duration_ms`, `$prev_pageview_max_scroll_pct`, `$doc_height` | v1 | `visibilitychange` / `pagehide` | — |
| Clicks on `a, button, input[type=submit], [role=button], [data-ket-capture]` | v1 | one delegated `click` listener (capture phase) | no input values ever; text truncated to 255 chars; `data-ket-no-capture` and `.ket-no-capture` opt out a subtree; `[data-ket-mask]` masks text |
| `submit`, `change` on forms | v1 | delegated listeners | field names only |
| Rage clicks (≥ 3 clicks within 1 s within 30 px) | v1 | in-memory ring | — |
| Heatmap points: **every** click (interactive or not), plus rage clicks | v1 | the same delegated listener records `(x_pct, y_px, type)`; points are buffered per pageview and sent as one `$heatmap` event every 10 s and at `pagehide` (≤ 200 points per event) | coordinates only: no text, no element chain, no selector. `data-ket-no-capture` subtrees are excluded |
| Dead clicks (no DOM mutation/navigation within 2.5 s) | v1 (built early) | `MutationObserver`; `$dead_click` with `$elements_chain` | — |
| `$web_vitals` | v1 | `PerformanceObserver` (LCP, INP, CLS, TTFB, FCP), 1 event per pageview at `pagehide`; R-43 adds attribution properties from the `web-vitals` attribution build (24 §9, #479) | — |
| Exceptions | v1 | owned by crash plan (`window.onerror`, `unhandledrejection`) | — |

Browser autocapture beyond the table **[added]**: `$outbound_click` (`$href`, `$link_domain`) for links to another host; `$file_download` (`$href`, `$file_name`, `$file_ext`) for links with `download` or a file extension; `$scroll_depth` (`$scroll_pct` 25/50/75/100, once per page, on scroll); `data-ket-event="Name"` plus `data-ket-prop-<k>` attributes send an app event on click or submit; `data-ket-capture-value` opts one field's value into the submit's `$form_values` (never passwords or masked fields). `$web_vitals` is one event per page view including SPA views (the load's view has LCP/FCP/TTFB; each SPA view its own CLS and INP). Each has its own `autocapture` switch (`outboundLinks`, `downloads`, `scrollDepth`, `deadClicks`), on by default.

Element chain: `$elements_chain` string. Each element is `tag.class1.class2:attr="v"nth-child="n"`, elements are joined with `;`, innermost first, depth ≤ 10, ≤ 1 KiB. It is stored as a normal property, and the query layer exposes `elements_chain` matching via `match()` on a `tokenbf_v1` index (§7.2). Actions match element chains by selector, text, href and URL (23 §3.2, R-42); the chain encoder shares its fixtures with the action matchers.

Heatmaps (OD-13):
- `$heatmap` properties: `$viewport_width` (px), `$doc_height` (px), `$heatmap_points` = array of `[x_pct_x10 (0..1000, x as ‰ of viewport width), y_px (document y), type (1 click, 2 rageclick)]`. Points are relative to the document, so scrolling does not move them.
- The edge does **not** store `$heatmap` in `events`. It explodes each event into rows of `ket.heatmap_points` (§7.6) during enrichment, with `viewport_bucket = $viewport_width` rounded down to one of 320/375/414/768/1024/1280/1440/1920 so maps of the same breakpoint overlay.
- Scroll maps need no new data: they are a histogram of `$prev_pageview_max_scroll_pct` from `$pageleave` per `pathname`.
- Queries: insight kind `heatmap` (§10.3). The UI overlay (screenshot or live iframe of the customer page) belongs to the UI plan.
- Mobile heatmaps are later. **R-43 (24 §8):** mobile heatmaps per screen are built in Milestone M (#473, #474, #478), with dead clicks as point type 3, the `screen` and `viewport_height` columns, and per-page clickmaps and scroll maps over recording snapshots.

Mobile (v1): `$screen` from UIKit/SwiftUI view controllers and Android `Activity`/`Fragment` lifecycle (opt-in, because automatic names are often ugly), app lifecycle events, `$deep_link_opened`, and install/update detection from a stored previous version/build.

### 3.2 Sessions

- The SDK owns `session_id` (UUIDv7). It rotates after 30 min with no event (configurable 5–240 min), at 24 h, or on `reset()`. It is persisted in `sessionStorage` + a cookie for cross-subdomain use (browser), or in memory + preferences (mobile).
- Server SDKs send no session unless the caller passes one. A `ket.sessionId` can be forwarded from browser to backend through the `x-ket-session` header helper, so backend events join the browser session.
- The server never creates sessions. `ket.sessions` (§7.4) is an aggregate keyed by `session_id`, fed by an MV. Because ids are UUIDv7, `UUIDv7ToDateTime(session_id)` gives the start time for partitioning without any lookup **[verify availability on the 25.8 LTS floor, OD-32]**.
- Synthetic `$session_start` and the session properties `$session_duration`, `$entry_url`, `$exit_url`, `$bounce` (one pageview and < 10 s) are query-time constructs over `sessions`.

### 3.3 Devices, OS, app versions

The context keys below are promoted to `events` columns. All other context keys go into `properties` under their own names.

| Context key | Column | Browser source | Mobile/native source |
|---|---|---|---|
| `$device_id` | `device_id` | localStorage UUIDv7 | Keychain / EncryptedSharedPreferences UUIDv7 |
| `$os`, `$os_version` | `os`, `os_version` | server UA parse (or UA-CH high-entropy if allowed) | SDK (`UIDevice`, `Build.VERSION`) |
| `$browser`, `$browser_version` | same | server UA parse | — |
| `$device_type` | `device_type` | UA parse, lowercased to a `device_type` registry key (`desktop`, `mobile`, `tablet`, `bot` by default; project-defined entries and unknown values per 01 §4.8) | SDK |
| `$device_model`, `$device_manufacturer` | same | UA parse | SDK (`utsname.machine`, `Build.MODEL`) |
| `$app_version`, `$app_build`, `$app_namespace` | same | `init({appVersion})` | bundle info |
| `$lib`, `$lib_version` | same | SDK constant | SDK constant |
| `$locale`, `$timezone` | same | `navigator.language`, `Intl` | system |
| `$screen_width/height`, `$viewport_width/height` | properties | `screen`, `innerWidth` | display metrics |
| `$user_agent` | not stored (parsed then dropped) | `navigator.userAgent` (sent once per batch in the context table) | — |

`app_version` is the join key to crash **releases**. The query layer offers a "release adoption" insight **[added]**: share of active users per `app_version` per day.
Release adoption (Op `insights.release_adoption`): each canonical user counts once per bucket with the `app_version` of their last event in it (users without a version are left out); the top `limit` versions by user-buckets are listed, the rest are `$other`, and each version gets `users` and `share` of the bucket.

### 3.4 Geo-IP

- DB (OD-35): bundled **DB-IP IP to City Lite** mmdb, CC BY 4.0 with attribution ([db-ip.com](https://db-ip.com/db/download/ip-to-city-lite)). Attribution goes in the repo `NOTICE`, the markdown docs (`docs/`) and the dashboard "About" page. MaxMind GeoLite2 or GeoIP2 is optional through `KET_GEOIP_DB` (the operator supplies a license key; we do not redistribute it). The docs state that DB-IP Lite is a reduced-accuracy subset at city level and point to MaxMind for operators who need better city accuracy.
- Reader: `locus` (Erlang MMDB reader, loads into memory, auto-reload) **[verify current maintenance and lookup speed; fallback `geolix` + `geolix_adapter_mmdb2`]**. Target lookup ≤ 3 µs (§16). A measured candidate for `ket_native` (`maxminddb` crate, in-memory, no mmap) under the offload rule (R-17, 01 §11.4); it moves only if I5 misses on the reference runner.
- Client IP comes from the socket peer. `x-forwarded-for` / `forwarded` are honored only from `KET_INGEST_TRUSTED_PROXIES` CIDRs (default: none). Cloudflare `cf-connecting-ip` is honored only if its CIDR list is configured.
- Superseded by 12 §3 (R-30): one client-IP plug for the whole public listener, `KET_TRUSTED_PROXIES` with CDN presets (Cloudflare, Fastly, CloudFront ranges refreshed daily), per-preset dedicated headers (`CF-Connecting-IP`, `True-Client-IP`, `Fastly-Client-IP`, `CloudFront-Viewer-Address`), RFC 7239 `Forwarded`, and CDN geo headers (`cf-ipcountry`, `cf-ipcity`, `x-vercel-ip-*`, `CloudFront-Viewer-*`) taking precedence over the GeoIP file per field (`KET_GEO_SOURCE`).
- `$ip` override is accepted only with `ket_sk_` (server SDK forwarding the end-user IP).
- Output columns: `country_code` (ISO 3166-1 alpha-2), `region` (ISO 3166-2 subdivision name), `city`. The IP itself is **not stored** unless `env.settings.store_ip = "full" | "truncated"` (truncated = /24 IPv4, /48 IPv6).
- DB updates: a monthly Oban job (`Ket.Ingest.Jobs.RefreshGeoIP`) downloads the DB if `KET_GEOIP_AUTO_UPDATE=true`. Air-gapped installs mount the file.

### 3.5 UA parsing and bot filtering

- Parser: `ua_inspector` 3.x (Matomo device-detector data, Apache-2.0, includes `bot?/1`) ([hex](https://hex.pm/packages/ua_inspector)). It is regex-heavy, so it is wrapped in `Ket.Ingest.UA`: an ETS LRU keyed by `:erlang.phash2(ua)` that verifies the full string, capped at 50k entries with a 1 h TTL. UA cardinality per hour is small, so the expected hit rate is > 99 %. Misses are parsed inline (bounded ≤ 500 µs, benchmarked). If p99 misses exceed that, they move to a 4-process parse pool with a 2 ms deadline, and on timeout the event is stored with `os=''` and fixed later by nobody (acceptable).
- Bot signals, combined into `is_bot UInt8` (0 = human, 1 = known bot UA, 2 = automation flag, 3 = datacenter ASN, 4 = behavioral):
  1. UA bot list (v1).
  2. SDK context `$webdriver = navigator.webdriver` and `$headless` heuristics (v1).
  3. DB-IP ASN Lite (CC BY 4.0) datacenter ASN list (v1). Built: DB-IP ASN Lite gives the ASN; which ASNs are datacenters is a curated list in `Ket.Ingest.Bots` (~50 cloud/VPS/hosting networks, no CDNs or consumer VPN relays), since no maintained hosting-ASN classification is published under a bundleable licence; operators add their own with `config :ket, :ingest, datacenter_asns:`.
  4. Behavioral (later): a session with > 300 events/min, or zero interaction with > 50 pageviews.
- Env policy `bot_policy`: `tag` (default: stored with `is_bot>0`; insights filter `is_bot = 0` by default with a toggle) or `drop` (counted in `ingest_warnings`, not stored). Script hooks do not fire for `is_bot>0` unless the hook opts in.

### 3.6 URL, UTM, and referrer parsing (v1, at edge)

Taken from `$current_url`: `host`, `pathname`, and the UTM params `utm_source/medium/campaign/content/term`, plus click ids `gclid, gbraid, wbraid, fbclid, msclkid, ttclid, li_fat_id, twclid` (stored in properties as `$gclid` etc.). From `$referrer`: `referring_domain`. Channel classification (`$channel_type`: direct/organic search/paid search/social/email/referral) is computed at query time from a versioned list in `Ket.Query.Channels` (v1), so reclassification never needs a backfill. The SDK sets first-touch user properties via `set_once`: `$initial_referrer`, `$initial_referring_domain`, `$initial_utm_*`, `$initial_current_url`.

Channel rules (v1, `Ket.Query.Channels`, after the GA4 default channel group, first match wins): Direct (no referrer, source, medium or click id), Paid Shopping, Paid Search (`gclid`/`gbraid`/`wbraid`/`msclkid`, or a search source with a paid medium `^(.*cp.*|ppc|retargeting|paid.*)$`), Paid Social (`ttclid`/`li_fat_id`/`twclid`, or social and paid), Paid Video, Display, Paid Other, Organic Shopping, Organic Social (also an `fbclid`), Organic Video, Organic Search, Email, Affiliate, SMS, Push, Referral, Unknown. Sources match by brand (first domain label after `www.`/`m.`/`l.`/... of `utm_source` or `referring_domain`) against built-in lists. `$channel_type` is also an event property for filters and breakdowns (the event's own touch).

### 3.7 AI interaction capture **[added]** (feeds satisfaction estimation)

`$ai_interaction` events carry the props of the AI plan (04 §13.2, the single source): `$ai_conversation_id` (`cnv_` or the app's id), `$ai_message_id`, `signal` ∈ `thumbs | rating | sentiment | copy | share | regenerate | edit | stop | abandon | dwell`, and per signal `value`, `comment`, `chars`, `ms` or `ms_after_end`. Sources: `ket.ai` message handles (`@ket/js/ai`), `useAIMessage` and the React `<KetAIMessage>` wrapper (v1), which captures dwell, copy and abandon automatically. The AI plan's satisfaction model consumes these. This plan only guarantees capture and storage (`events` table, `event` in sort key, so reads by conversation are cheap through the `ai_conversation_id` bloom index, §7.2).

### 3.8 Privacy modes at ingest

| Mode | Behavior |
|---|---|
| Default | anonymous id in first-party storage, IP → geo then discarded |
| `cookieless` **[added, v1]** | SDK stores nothing; edge sets `anonymous_id = base32(SHA-256(daily_salt ‖ env_id ‖ ip ‖ ua))[0..26]`; daily salt in ETS rotated at 00:00 UTC, never persisted beyond 48 h (so ids cannot be recomputed later); `identify` disabled |
| Consent pending | SDK queues in memory only, sends nothing until `optIn()`; `optOut()` drops queue and persists flag |
| PII policy (v1) | property definitions tagged `pii: hash | drop` are hashed (`HMAC-SHA256(env_pii_key, value)`, hex) or dropped at the edge before WAL |

Open questions: none. Answered: DB-IP Lite is the bundled default and MaxMind is optional (OD-35, §3.4). Cookieless mode is not a regional default; EEA visitors instead get opt-in consent automatically under the `auto` consent mode (OD-20, OD-21; mode semantics owned by 06 §5.3).

Risks
- The `ua_inspector` miss cost under UA-diverse bot floods. Mitigation: bounded cache, a pool fallback, and a per-IP rate limit before parsing.
- Autocapture can capture PII in element text. Mitigation: text is masked by default for `input`, `textarea`, and `[contenteditable]`, and the docs carry a privacy checklist.

---

## 4. KPK v1: packed wire format (byte-level spec)

Authoritative copy: `packages/wire/SPEC.md` and golden vectors in `packages/wire/vectors/` (generated from this section). The spec is frozen only after spike **S4** confirms the NIF decoder meets I3 on the web fixture and `bench/wire_size` meets I10 (§16).

### 4.1 Goals and non-goals

- Self-contained per batch. No cross-batch state, so any batch can be retried on any node and decoded alone.
- Cheap to encode in ≤ 2 KB gz of browser JS. Cheap to decode in one forward pass of the Rust NIF (§4.14), with no per-field allocation beyond the output terms.
- Dedups the redundancy in event streams: repeated strings (keys, names, URLs), repeated context (device/OS/lib per batch), and repeated key sets per event name.
- Not a general serialization format: there is no schema evolution across batches and no streaming.

### 4.2 Primitive encodings

| Name | Encoding |
|---|---|
| `u8`, `u16le`, `u32le`, `u64le` | fixed little-endian |
| `uvarint` | unsigned LEB128, 7 bits per byte, low group first, MSB = continuation; max 10 bytes; the 10th byte must be ≤ 0x01; non-minimal encodings are accepted (no canonical check, for speed) |
| `svarint` | zigzag (`(n << 1) ^ (n >> 63)`) then `uvarint`; i64 range |
| `uuid` | 16 raw bytes, RFC 9562 network byte order |
| `bytes(n)` | n raw bytes |
| `ref` | `uvarint` index; **0 = absent, k = table[k-1]** (optional refs only); required refs (schema index, key refs) are 0-based without the offset |

### 4.3 Request framing

HTTP: `POST /i/v1/batch`, `Content-Type: application/vnd.ket.kpk`. Auth is `Authorization: Bearer ket_pk_…` or, for `sendBeacon` (which cannot set headers), query `?k=ket_pk_…`. No `Content-Encoding` header is used. Compression is declared in the frame, so beacons work.

Frame header (uncompressed, little-endian):

| Offset | Size | Field | Rules |
|---|---|---|---|
| 0 | 3 | magic | `0x4B 0x50 0x4B` ("KPK") |
| 3 | 1 | version | `0x01` |
| 4 | 1 | codec | `0` none, `1` deflate-raw (RFC 1951), `2` gzip (RFC 1952), `3` zstd (RFC 8878), `4` brotli (RFC 7932, **reserved**: 415 until the server advertises it); others → 415 `unsupported_codec` |
| 5 | 1 | flags | bit0 `DICT` (u32 dict id follows header), bit1 `CRC` (u32 CRC-32C of uncompressed body follows), bit2 `RETRY` (resend; informational, for metrics), bits 3–7 must be 0 |
| 6 | 2 | event_count | u16le, 1..1000; must equal the EVENTS section count |
| 8 | 16 | batch_id | UUIDv7, generated once per batch, **never changed on retry** |
| 24 | 8 | sent_at_ms | u64le client wall clock at this send attempt; patched in place on each retry (it lives outside the compressed body so the SDK never recompresses) |
| 32 | 4 | body_len | u32le uncompressed body length, ≤ 4 MiB; the decompressor stops at exactly this many bytes (bomb guard) |
| 36 | 4 | dict_id | present iff `DICT` |
| 36/40 | 4 | crc32c | present iff `CRC` |
| … | … | body | compressed with `codec`, until end of HTTP body |

The server can reject duplicates (`batch_id`) and check rate limits **before** decompressing.

### 4.4 Body layout

```
Body      := base_ts:u64le  Section+
Section   := type:u8  len:uvarint  payload:bytes(len)
```

| Type | Name | Criticality | Payload |
|---|---|---|---|
| `0x01` | STRINGS | required | `count:uvarint` then `count × (len:uvarint, utf8:bytes(len))` |
| `0x02` | UUIDS | optional | `count:uvarint` then `count × uuid` |
| `0x03` | CONTEXTS | optional | `count:uvarint` then `count × Map` |
| `0x04` | SCHEMAS | required | `count:uvarint` then `count × Schema` |
| `0x05` | EVENTS | required | `count:uvarint` then `count × Event` |
| `0x80–0xFF` | extension | skippable | unknown → skipped by `len` |
| `0x06–0x7F` | reserved | critical | unknown → 400 `unsupported_section` |

Sections appear in ascending type order, each at most once. `base_ts` is the minimum event `ts` in the batch (client clock, ms). Defined extensions:
- `0x80 SDK_STATS` = Map with `dropped`, `queue_len`, `retries`, `oldest_ms` (feeds `ket_ingest_sdk_dropped_total`).
- `0x81 IDENTITY` = `count:uvarint`, then `count × (app_user:uvarint /* 0-based STRINGS */, token_len:uvarint, token:bytes(token_len) /* Ket user token, 01 §4.7 */)`. The edge verifies each token once per batch and marks every event whose `app_user` matches as `identity_verified = 1`. Skippable: an old server ignores it and treats the batch as unverified, which is the safe default.

### 4.5 Values

`Value := tag:u8 payload`

| Tag | Type | Payload | JSON projection |
|---|---|---|---|
| `0x00` | null | — | `null` |
| `0x01` / `0x02` | false / true | — | bool |
| `0x03` | int | `svarint` (i64) | number |
| `0x04` | float | f64 LE (8) | number (NaN/Inf → null + warning) |
| `0x05` | string ref | `uvarint` 0-based into STRINGS | string |
| `0x06` | inline string | `len:uvarint`, utf8 | string (for unique long values, so the table stays small) |
| `0x07` | array | `n:uvarint`, `n × Value` | array |
| `0x08` | object | Map | object |
| `0x09` | timestamp | `svarint` ms delta from `base_ts` | RFC 3339 string |
| `0x0A` | uuid ref | `uvarint` 0-based into UUIDS | canonical uuid string |
| `0x0B–0xFF` | reserved | — | 400 `unsupported_value` (needs a version bump) |

`Map := count:uvarint, count × (key:uvarint /* 0-based STRINGS */, Value)`

Typed schema fields use **the same tag numbers as types** but omit the tag byte, plus `0x10` = bool (1 byte, 0/1) and `0xFF` = any (a tagged `Value` follows). Null is never written in a typed field; the encoder clears the presence bit instead.

### 4.6 Schemas (schema-per-event-name)

```
Schema := name:uvarint /* STRINGS, the event name */  nf:uvarint (≤ 64)  nf × (key:uvarint, type:u8)
```

The encoder builds one schema per distinct `(event name, ordered key set, value types)` seen in the batch. Several schemas may share a name (for example `$pageview` with and without `$referrer`). The rule for encoders: a schema field's type must match the value. If the type differs from the first occurrence, the encoder either adds a new schema or moves that property to `extra`. Both are valid; the reference encoder caps schemas at 64 per batch and spills to `extra` after that.

### 4.7 Event record

```
Event :=
  head:u8            bit0 HAS_UUID  bit1 HAS_EXTRA  bit2 HAS_SET  bit3 HAS_SET_ONCE
                     bit4 HAS_UNSET bit5 HAS_GROUPS bit6-7 = 0
  schema:uvarint     0-based SCHEMAS index (gives event name + field layout)
  ts_delta:uvarint   ms since base_ts (≥ 0 by construction)
  anon:ref           STRINGS (anonymous_id)
  app_user:ref       STRINGS (app_user_id)
  session:ref        UUIDS
  context:ref        CONTEXTS
  consent:u16le      consent bitmask at capture time (fixed position, always present; bit meanings owned by 06 §5.3.1):
                     bit0 analytics, bit1 marketing, bit2 personalization, bit3 replay, bit4 ai_logging,
                     bits 5–13 reserved (0), bit14 PRESENT (1 = the SDK recorded a consent state;
                     0 = no state, the edge derives it from the env consent mode, 06 §5.3.3 step 1),
                     bit15 cookieless (SDK stores no persistent identifiers, 06 §5.3.4)
  [uuid:uvarint]     iff HAS_UUID: 0-based UUIDS index; else derived (§4.9)
  presence:bytes(ceil(nf/8))   bit i (LSB-first within byte i/8) ⇒ field i present
  values             for each present field i in order: typed payload per schema
  [extra:Map]        iff HAS_EXTRA (properties not in schema)
  [set:Map] [set_once:Map]
  [unset: n:uvarint, n × key:uvarint]
  [groups: n:uvarint, n × (type:uvarint, key:uvarint)]   STRINGS refs
```

At least one of `anon` or `app_user` must be present, otherwise the event is rejected with `missing_distinct_id`. The context map is merged under event properties for unpromoted keys (event wins on conflict). `consent` is per event (not per context) so a mid-batch opt-in or opt-out applies exactly from the next event; the edge re-enforces it (`Ket.Compliance.Consent.enforce/3`, 06 §5.3.3) and stores it in `events.consent UInt16`. Its offset within the record is after `context` and before the optional `uuid`; 06 references this layout.

### 4.8 Versioning and negotiation

- `GET /i/v1/capabilities` (unauthenticated, cacheable 24 h) → `{"kpk_versions":[1],"codecs":["none","deflate-raw","gzip","zstd"],"max_body_bytes":1048576,"max_events":1000,"dict_ids":[]}`.
- Additive changes such as a new skippable section or a new Map key need no version bump. A new value tag, critical section, or head bit means KPK v2. The server supports N and N-1 for ≥ 12 months.
- Unknown `version` → 400 `unsupported_wire_version`. The SDK then permanently switches that client to JSON until its next capabilities refresh.

### 4.9 Idempotency and dedup keys

- `batch_id` (UUIDv7) identifies a send unit. The SDK persists the **encoded body bytes** with the batch and retries them byte-identically. Only `sent_at_ms` and the `RETRY` flag change.
- An event uuid that is not explicit is derived deterministically (no hashing, about 20 ns):

```
T  = base_ts + ts_delta            (client ms, uncorrected)
B  = batch_id bytes, i = 0-based event index in EVENTS
u[0..5]  = T as 48-bit big-endian
u[6]     = 0x70 | (B[6] & 0x0F)    version 7
u[7]     = B[7]
u[8]     = 0x80 | (B[8] & 0x3F)    RFC variant
u[9..15] = B[9..15] XOR (i as 56-bit big-endian)
```

  The result is unique within a batch, stable across retries, and still a valid time-ordered UUIDv7. Cross-batch collisions need equal 74 random bits, which is negligible.
- SDKs that persist events individually (mobile, possibly re-batching after a crash) MUST send explicit uuids (`HAS_UUID`), at a cost of +16 B/event before compression. The browser SDK uses derived uuids.

### 4.10 Clock-skew inputs

`sent_at_ms` vs. server `received_at` gives `offset`. The correction rules are in §6.5. They live in the edge, not the format.

### 4.11 Worked example (codec none, 2 events)

Batch: a `$pageview` (`$current_url`) and a `signup_clicked` (`plan="pro"` in schema, `seats=3` in extra), the same anonymous id and session, and one context `{$os:"macOS",$lib:"web"}`.

```
Frame header (36 B):
4b 50 4b | 01 | 00 | 00 | 02 00 | 01 9a a0 f1 2c 3d 7a 11 9b 22 33 44 55 66 77 88
  magic    ver  codec flags count   batch_id
82 21 66 f8 a1 01 00 00 | bb 00 00 00
  sent_at_ms=1795168805250   body_len=187

Body:
00 0d 66 f8 a1 01 00 00                      base_ts = 1795168800000 (2026-11-20T10:00:00Z)
01 6b  0c 09 "$pageview" 0c "$current_url" 17 "https://ket.dev/pricing" 09 "anon_7f3a"
       0e "signup_clicked" 04 "plan" 03 "pro" 05 "seats" 03 "$os" 05 "macOS" 04 "$lib" 03 "web"
                                              STRINGS: 12 entries (len 107)
02 11  01 01 9a a0 f1 2c 3d 7e 4f 8a 5b 6c 7d 8e 9f a0 b1      UUIDS: [session]
03 08  01 02 08 05 09 0a 05 0b               CONTEXTS: 1 map {s8:$os → ref s9, s10:$lib → ref s11}
04 09  02 00 01 01 05  04 01 05 05           SCHEMAS: [$pageview{$current_url:strref}, signup_clicked{plan:strref}]
05 1c  02
       00 00 00 04 00 01 01 01 40 01 02      e0: head=0 sch=0 Δ=0 anon=s3 app=∅ ses=u0 ctx=c0 consent=0x4001 pres=1 url=s2
       02 01 dc 0b 04 00 01 01 01 40 01 06 01 07 03 06
                                             e1: head=EXTRA sch=1 Δ=1500 … consent=0x4001 plan=s6, extra{seats:int 3}
                                             (consent 0x4001 = PRESENT | analytics)
```

Total 223 B vs. 542 B for the equivalent minified JSON (the per-event consent field costs 2 B/event before compression). Byte counts in this example are regenerated by `packages/wire/scripts/gen_vectors` and the golden vector is authoritative if they differ. The derived uuid of e1 is `01a1f866-12dc-7a11-9b22-334455667789`. This example becomes `vectors/0001-basic.kpk` plus `.json`; `vectors/0002-identity.kpk` adds a `0x81 IDENTITY` section and `vectors/0003-consent-midbatch.kpk` flips `consent` between events.

### 4.12 Size and CPU comparison

Measured with a throwaway script on a synthetic 50-event single-session web batch (pageviews, autocapture with element chains, custom events; 12-key context): **JSON 30,466 B, JSON+gzip-6 2,618 B, KPK raw ≈ 1,610 B, KPK+deflate-raw-6 ≈ 1,041 B** (±1 B: the throwaway script left out the EVENTS count varint). The JSON side carried random v4 uuids per event, while KPK used derived ones, which accounts for about 1 KB of the gzip difference. This is one synthetic sample. `bench/wire_size` (§16) replaces it with three fixture corpora (web, mobile, server) before the format is frozen.

| Option | Bytes (50 ev web) | Client encode cost | Server decode cost | Browser code | Why not chosen |
|---|---|---|---|---|---|
| JSON | ~30 KB | `JSON.stringify` (fast, native) | JSON parse + key strings per event | 0 KB | 15–30× larger on the wire; mobile data and battery cost |
| JSON + gzip | ~2.6 KB | stringify + gzip 30 KB (`CompressionStream`, async) | gunzip 30 KB + full JSON parse | 0 KB | ≈ 2.5× larger than KPK+deflate; decode ~5–10× slower (estimate, `bench/wire_decode` measures) |
| MessagePack (+gzip) | between JSON and JSON+gzip (keys still repeated per event) | JS lib ~3–5 KB gz | per-key allocation | 3–5 KB | no batch-level string/context dedup; size advantage over gzip JSON disappears after compression |
| Protobuf (+gzip) | ~ KPK raw for typed fields; `map<string,Value>` props repeat keys | codegen'd encoder, protobuf-es runtime ≥ 10 KB gz **[verify]** | fast, but `Value` oneof boxing per prop | 10+ KB | blows the 12 KB SDK budget; dynamic properties fit poorly; codegen in 11 languages |
| CBOR + stringref (tag 25) | close to KPK raw | small libs, stringref rarely implemented | — | 2–4 KB | stringref support is rare across target languages; no schema/presence-bitmap compaction |
| **KPK v1** | **~1.6 KB raw, ~1.0 KB deflate** | one pass, typed arrays, ≤ 2 KB gz encoder | binary pattern match, no JSON parse | ≤ 2 KB | — |

Two consequences matter. First, uncompressed KPK is already smaller than gzipped JSON, so low-end devices may skip compression (codec 0) when the batch is < 4 KB. Second, the server decodes straight into RowBinary column values, so there is no intermediate JSON parse (the `properties` column still needs JSON text encoding, §6.4).

### 4.13 Offline queue and retry (normative for all SDKs; details in §14.2)

- Persist events on `track` into a durable queue (IndexedDB → localStorage fallback in the browser; a SQLite or append-only file on mobile; memory on server, optional file).
- Batch triggers: 20 events or 10 s (browser), 50 events or 30 s (mobile), 500 events or 1 s (server); also `flush()`, `pagehide` / app background.
- Once a batch is formed, it is encoded and persisted as bytes with `batch_id`, and it is never re-batched.
- Retry: full-jitter exponential backoff, base 1 s, cap 5 min, forever while the batch is younger than 7 days, then drop with an `SDK_STATS.dropped` count. `Retry-After` is honored. 408/429/5xx/network errors retry. 413 splits the batch in two (each half gets a new `batch_id`, explicit uuids so dedup is preserved). Other 4xx: drop and log. 401/403: pause sending for 1 h.
- Caps: 10k events / 5 MB persisted (browser), 50k / 20 MB (mobile). Overflow drops the **oldest** and counts them.
- Page unload: `fetch(…, {keepalive: true})`, which has a 64 KiB in-flight cap, so beacon batches are capped at 60 KB compressed; `navigator.sendBeacon` is the fallback. Unsent batches stay persisted for the next page load.

### 4.14 Decoder implementation: Rust NIF (OD-34)

The owner approved a native decoder from the start, as the one exception to "server fully made in Elixir" in the ingest path. There is no pure-Elixir production decoder and no fallback path to maintain.

- **Crate**: `native/ket_wire` (Rust stable, `rustler`), module `Ket.Wire.Native`. It is compiled in the Docker image build (Docker is the only distribution, OD-85) for linux/amd64 and linux/arm64. CI builds the same images, so a NIF that fails to load fails CI, not production.
- **Boundary**: OTP still does auth, dedup, rate limits and decompression (`:zlib` / `:zstd`, stopping at exactly `body_len`). The NIF gets the decompressed body plus a per-call option list and returns finished terms:
  `decode(body, config_ref, %{pii_drop: [key], pii_hash: [key], pii_key: binary}) :: {:ok, batch_meta, [event_tuple], warnings} | {:error, code}`.
  `config_ref` is a `ResourceArc` built once at boot from the promoted-key list of §3.3 (`Ket.Ingest.Promoted`), kept in `persistent_term`.
- **One pass per event**: decode the record, merge the context map under event properties, pull promoted keys into a fixed-order tuple, drop or HMAC-SHA256 the PII-tagged keys, and write `properties`, `set` and `set_once` as JSON text. Elixir no longer re-encodes JSON on the KPK path (the JSON endpoint still uses OTP `:json`). For `$heatmap` events, `$heatmap_points` comes back as a list of `{x, y, type}` integer tuples instead of JSON text, so the edge can write `heatmap_points` rows directly (§3.1). `event_tuple` = `{name, ts_ms, anon, app_user, session_uuid, context_idx, consent, uuid | nil, promoted, properties_json, set_json, set_once_json, unset, groups}`.
- **Term construction**: each STRINGS entry becomes one fresh binary term, reused by every event that references it. All returned binaries are owned copies, so nothing references the request body after the call (01 §11.2 rule 6 holds without an explicit copy).
- **Scheduling**: `event_count ≤ 200 and body_len ≤ 256 KiB` runs on the normal scheduler (≤ ~300 µs at the I3 rate, under the 1 ms NIF guideline). Anything larger calls `decode_dirty/3` (`schedule = "DirtyCpu"`). The frame header gives both values before decompression. Event count is capped at 1000 and body length at 4 MiB, so one dirty call is bounded to a few ms.
- **Safety**:
  - The crate sets `#![forbid(unsafe_code)]` (rustler's own unsafe is the only unsafe code) and `panic = "unwind"`. Rustler turns a panic into an exception, which the edge maps to `400 invalid_frame` plus `ket_wire_nif_panic_total` (alert on > 0).
  - Every count (strings, schemas, events, map entries, array items) is checked against the remaining bytes before anything is allocated, because each entry is ≥ 1 byte. Total allocation is bounded by a small multiple of `body_len`. Recursion depth (nested arrays and objects) is ≤ 8, matching §2.2.
  - UTF-8 is validated once per STRINGS entry. Invalid UTF-8 → `400 invalid_frame`. NaN/Inf → JSON `null` plus a warning count.
  - Dependencies are limited to `rustler`, `hmac`, `sha2` and `itoa`/`ryu`. `cargo deny` and `cargo audit` run in CI, and `clippy -D warnings` is required.
- **Fuzzing and tests**:
  - `cargo fuzz` targets `decode_body` (raw body) and `decode_frame` (header plus uncompressed body), seeded from `packages/wire/vectors` with a dictionary of section and value tags. CI runs 5 min on every PR that touches `native/ket_wire` or `packages/wire`, and 1 h nightly. A crash becomes a regression vector in `packages/wire/vectors/fuzz/`.
  - Differential fuzzing: the same inputs go through the TypeScript reference decoder in `packages/wire`, and both outputs are compared as JSON projections (§4.5).
  - An Elixir StreamData property test round-trips random logical events through the Elixir SDK encoder (`ket_sdk`, §14.1) and the NIF.
  - A soak test (24 h of ingest at the I1 rate) checks that the BEAM memory reported for binaries stays flat (no leaked refc binaries).
- **Crate split (R-17)**: `ket_wire` holds only the wire codec and keeps the dependency list above. Fusing RowBinary encoding into this NIF's output is a measured candidate (01 §11.4: move when encode is ≥ 15 % of I4). Other native code (behavior kernels, GeoIP if moved) lives in `native/ket_native`, so new crates never widen this audited set.
- **Risk accepted**: a memory-safety bug in a NIF takes the whole node down, not one request. The mitigations are the forbid-unsafe rule, bounded allocation, the fuzzing above, and the WAL (anything acked is already on disk).

Open questions: none. Decided here: there is no v2 "session-stateful" mode (a string table that persists across batches on one HTTP/2 connection). It might save about 30 % but loses self-containment.

Risks
- **[spike S4]** NIF decode speed on the web fixture misses I3. Mitigation, in order: (1) profile the term-construction cost (usually the bottleneck, not parsing) and reuse more terms; (2) simplify the format before it freezes (drop zigzag for non-negative fields, fixed u16 refs).
- Custom formats age badly when undocumented. Mitigation: the spec, the vectors, the fuzz corpus (`packages/wire/vectors/fuzz`) and the differential and property tests in §4.14.

---

## 5. JSON and compatibility endpoints

### 5.1 Ingest endpoints (edge, port 8081, `/i/v1`)

One public hostname serves ingest (`/i/v1`), computed data (`/c/v1`) and the AI proxy (`/ai/v1`), routed by path (OD-86). There is no default Ket domain (OD-75): every SDK requires an explicit `host`, and a first-party reverse proxy only has to forward these path prefixes.

| Method & path | Auth | Body | Tier |
|---|---|---|---|
| `POST /i/v1/batch` | pk/sk | KPK or JSON batch | v1 |
| `POST /i/v1/e` | pk/sk | single JSON event | v1 |
| `GET /i/v1/capabilities` | none | — | v1 |
| `POST /i/v1/import` | sk only | JSON or KPK; historical: no skew correction, no hooks, no rate-limit burst, lower priority queue, accepts any ts within retention | v1 |
| `GET /i/v1/p.gif?k=…&d=<base64url(JSON event)>` | pk | pixel for email opens / no-JS | later |
| `POST /i/v1/compat/posthog/{e,batch,capture,i/v0/e}` | `api_key` in body = pk | PostHog shapes (`distinct_id`, `$set`, `$anon_distinct_id`) | v1 |
| `POST /i/v1/compat/segment/v1/{track,identify,page,screen,group,alias,batch}` | Basic auth with sk as write key | Segment spec | v1 |

Crash, feedback, and survey endpoints share this edge pipeline (auth, rate limit, WAL, batchers) but are specified by their plans (§17). So do the OTLP endpoints `POST /otlp/v1/{traces,logs,metrics}` and the live imports from PostHog, Umami, Matomo and Plausible (12 §6.2, §9, R-30): imported events carry `source = 'import:<kind>'` and a UUIDv8 uuid from the source event id.

### 5.2 JSON batch shape

```json
{
  "batch_id": "019aa0f1-2c3d-7a11-9b22-334455667788",
  "sent_at": "2026-11-20T10:00:05.250Z",
  "context": { "$os": "macOS", "$lib": "web", "$lib_version": "1.4.2" },
  "events": [
    {
      "event": "signup_clicked",
      "uuid": "019aa0f1-…",
      "ts": "2026-11-20T10:00:01.500Z",
      "anonymous_id": "anon_7f3a",
      "app_user_id": null,
      "session_id": "ses_01jdc3v6p8fq2t9x7n4k5m3w2a",
      "context": { "$current_url": "https://ket.dev/pricing" },
      "properties": { "plan": "pro", "seats": 3 },
      "set": { "plan": "pro" }, "set_once": { "$initial_referrer": "…" }, "unset": ["trial"],
      "groups": { "company": "acme" }
    }
  ]
}
```

- `ts` and `sent_at` accept RFC 3339 or epoch-ms numbers. `session_id` / `device_id` accept the prefixed `ses_` / `dev_` form or a raw UUID. Batch-level `context` merges under each event's `context`.
- `Content-Encoding: gzip | deflate | zstd` is accepted; `br` → 415 in v1 (OTP has no brotli; it would be added to the `ket_wire` NIF together with KPK codec 4, see I2).
- If `uuid` is absent and `batch_id` is present, the uuid is derived as in §4.9. If both are absent, the server generates a uuid and dedup is lost (documented).

### 5.3 Responses (both formats)

| Status | Body | SDK action |
|---|---|---|
| 200 | `{"accepted": n, "rejected": [{"index": 3, "code": "name_too_long"}], "duplicate": false, "cfg_version": 4211}` | done; `cfg_version` lets client SDKs refetch flags when changed **[added]** |
| 200 | `{"accepted": 0, "duplicate": true}` | done (batch already seen) |
| 400 | problem+json `invalid_frame` / `unsupported_wire_version` / `unsupported_section` / `batch_too_large` | drop (or switch to JSON) |
| 401/403 | `unauthenticated` / `forbidden` (origin not allowed) | pause 1 h |
| 413 | `payload_too_large` | split |
| 415 | `unsupported_codec` | re-encode with codec 0/1 |
| 429 | `rate_limited`, `Retry-After` | backoff |
| 503 | `unavailable` (WAL pressure / shed), `Retry-After` | backoff |

A 200 for a batch with sync event hooks (§6.9) also carries `"hooks": {"ok": n, "timed_out": n, "failed": n}`. SDKs ignore it; it is there for debugging.

Open questions: none. Decided here: the PostHog-compat endpoints are ingest-only. `/decide` and `/flags` compatibility would belong to the flags plan.

Risks
- Compat endpoints invite payloads from SDKs we do not control (huge `$set` maps, odd types). Mitigation: the same limits, plus warnings.

---

## 6. Ingest edge

### 6.1 Process topology (edge role)

```
Bandit (ThousandIsland acceptors, :8081)
  └─ per-connection process → KetWeb.Edge.Router (Plug.Router, no Phoenix pipeline)
       ├─ Ket.Keys.authenticate_public/1        ETS, ≤ 5 µs
       ├─ Ket.Ingest.Admission                   atomics in-flight cap, WAL pressure gate
       ├─ Ket.Ingest.RateLimit                   ETS token buckets (key, ip)
       ├─ Ket.Ingest.Dedup.seen?/2               ETS batch_id cache
       ├─ OTP decompress → Ket.Wire.Native.decode/3 (Rust NIF, §4.14) | Ket.Ingest.JSON.decode/2
       ├─ Ket.Ingest.Enrich.run/3                skew, geo, UA, bot, URL/UTM, ids, heatmap rows (PII and promotion done in the NIF for KPK)
       ├─ Ket.Ingest.Encode.rowbinary/2          per table, iodata → flat binary
       ├─ Ket.Ingest.WAL.append/3                group-commit fsync, blocks caller ≤ 2 ms typical
       ├─ Ket.Scripts.Dispatch.run_sync/3        only if the snapshot's sync_hooked_events set matches (R-5, §6.9); awaited, bounded by the hook deadline
       └─ 200 response
  post-ack (same request process, after send_resp, bounded):
       ├─ Ket.Ingest.Batcher (handed by WAL writer after fsync, not by request process)
       ├─ Ket.Scripts.Dispatch.dispatch/3        `.background` event hooks only (R-5)
       ├─ Ket.Shard.record_activity/2            per-user counters, last_seen (async cast, bounded)
       ├─ Ket.Users.Identity.notify/2            only for $identify/$create_alias (§8)
       └─ Ket.Ingest.Tail.publish/2              only if a subscriber exists (sampled)
```

Supervision (edge role subtree, `Ket.Ingest.Supervisor`, `:rest_for_one` where order matters): `UA cache owner` → `GeoIP (locus loader)` → `Wire config (builds the NIF config_ref)` → `Dedup sweeper` → `WAL.Supervisor` (one `WAL.Writer` per `{table, shard}`) → `Batcher.Supervisor` (one per `{table, shard}`) → `Bandit`. The listener starts last and stops first, so drain works: on `SIGTERM` stop accepting, finish in-flight requests (≤ 5 s), flush batchers (≤ 10 s), and exit. The WAL covers the rest.

### 6.2 Bandit and HTTP settings

- `Bandit` with `thousand_island_options: [num_acceptors: 256, num_connections: 16_384]`, HTTP/1.1 keep-alive plus HTTP/2 when TLS is terminated at Ket. Behind an ingress, HTTP/1.1 is enough.
- `read_body` with `length: 1_048_576, read_length: 262_144, read_timeout: 5_000`. Bodies over the limit → 413 without reading the rest (the connection is closed).
- CORS: `OPTIONS` answered from the router with `access-control-max-age: 86400`. `allowed_origins` per key from the key snapshot (empty = any).
- Built: a key's `allowed_origins` and its own `rate`/`burst` are the env setting `key_settings` (key id → settings, `ingest.update_settings`), read from the env snapshot (`Ket.Ingest.EnvConfig`) rather than the key cache. Entries are exact origins, `scheme://*.domain` (subdomains only) or `*`. A publishable key's request whose `Origin` is not listed gets 403 `forbidden`; a request without `Origin` (not a browser) passes, since the check is only a browser guard. Every edge response carries `x-request-id` (the client's, when it is 1–128 characters of `A-Za-z0-9._:-`, else a new one). `GET /i/v1/capabilities` also lists the §2.2 limits, the uncompressed body cap, the JSON content encodings and the endpoint paths.
- No `Plug.Parsers`, sessions, CSRF, or `Plug.Telemetry` per request. Telemetry is emitted manually with pre-built metadata (01 §11.2).

### 6.3 Admission control and backpressure (every bound has a shed policy)

| Bound | Default | Mechanism | Shed |
|---|---|---|---|
| Connections | 16,384 | ThousandIsland | TCP refused |
| In-flight requests | `KET_INGEST_MAX_INFLIGHT=4096` | `:atomics` add/sub around the handler | 503 `Retry-After: 1` |
| Per-key rate | pk: 2,000 ev/s sustained, 10,000 burst; sk: 20,000/100,000 (per env settings) | ETS token bucket, `update_counter` with time-sliced refill, sharded by key hash | 429 |
| Per-IP rate (pk only) | 300 ev/s, burst 1,500 | same | 429 |
| WAL disk | `KET_WAL_MAX_BYTES` 20 GiB; gate at 80 % | `WAL.pressure/0` (ETS flag set by writers) | 503 `Retry-After: 30` |
| WAL writer mailbox | 10k messages | checked in `append/3` via `Process.info(pid, :message_queue_len)` sampled every 1 ms (cached in ETS) | 503 |
| Batcher memory | 64 MiB per `{table, shard}` | batcher drops in-memory copy and switches to WAL-replay mode | none (data is in WAL) |
| Dedup cache | 5 min window, ≤ 2M entries | ETS `set` + bucketed sweep | oldest bucket dropped early |

Without Valkey, rate limits are per node with `limit ÷ edge_count` (01 §7.4).

Compat bodies that carry their key (PostHog `api_key`/`token`, Segment `writeKey`) are authenticated before the JSON decoder runs: the inflated body is scanned for a Ket key (at most 3 candidates, ETS lookups), and the decoded body's key must then be the authenticated one. An unauthenticated body costs its decompression only.

### 6.4 Decode → row encoding

- `Ket.Wire.decode/2` takes `(frame, opts)`: it parses the 36-byte header in Elixir, decompresses with OTP, calls `Ket.Wire.Native.decode/3` or `decode_dirty/3` (§4.14), and returns `{:ok, %Ket.Wire.Batch{batch_id, sent_at, base_ts, contexts, events :: [event_tuple], warnings}}`. UTF-8 validation, context merge, promotion, PII and the `properties` JSON text all happen inside the NIF, so promoted keys are never stored twice.
- On the JSON path, `Ket.Ingest.JSON.decode/2` produces the same `event_tuple` shape with OTP's `:json` (OTP 27+), so enrichment and encoding have one input shape.
- `Ket.Ingest.Encode.rowbinary/2` emits the RowBinary row block for the column list in the CH migration. The column list is compiled into a function at boot (`persistent_term`), so there are no runtime lookups per row. The output is one flat binary (`IO.iodata_to_binary/1`) before WAL append. NIF output is already owned memory, so no sub-binary of the request body outlives the request (01 §11.2 rule 6).
- CH insert settings for these tables: `input_format_binary_read_json_as_string=1` (24.10+) ([docs](https://clickhouse.com/docs/interfaces/formats/RowBinary)), `insert_deduplication_token`, `async_insert=0`.

### 6.5 Enrichment rules (order matters)

1. `received_at = System.os_time(:millisecond)` at request start.
2. Clock skew: `offset = received_at − sent_at_ms`. **Applied only if `|offset| ≥ KET_INGEST_SKEW_THRESHOLD_MS`** (default 60000 ms, 01 §10.4). Honest clocks then produce identical `ts` across retries, which keeps the dedup key stable (§6.7). `ts = client_ts + offset`. `sk` requests may send `"trust_timestamps": true` (or `/i/v1/import`) to skip correction. The applied offset is stored in `ts_offset_ms` for debugging. As built (Milestone B): compat bodies feed the same step, PostHog's `sent_at` (or posthog-js's `?_=<ms>`) and Segment's `sentAt`.
3. Bounds: `ts > received_at + 1 h` → `ts = received_at`, `$ts_adjusted=true`, warning `future_timestamp`. `ts < received_at − retention` → drop, warning `too_old`.
4. Identity: `distinct_id = app_user_id ?? anonymous_id`; `user_id = Ket.Users.Id.derive(env_id, kind, distinct_id)` (§8.1), memoized per request (one SHA-256 per distinct id per batch).
5. Client: the `client_id` from the key binding, else `$client` context slug resolved through the project's client snapshot, else zero UUID.
6. Geo (skipped if `$geoip_disable=true`), UA (browser only, when `$os` is absent), bot classification, URL/UTM/referrer parsing.
7. Hot-property promotion (the §3.3 table + `$current_url`, `$pathname`, `$host`, `$referrer`, `$screen_name`; done by the NIF on the KPK path). Group keys map to `group_0..4` columns by the project's group-type index snapshot.
8. Governance: blocked event → drop; PII hash/drop (in the NIF on the KPK path); event/property allowlist.
   Built in Elixir on both paths (`Ket.Ingest.Enrich`), not in the NIF: enrichment already decodes the `properties` JSON text for promotion, so the policy runs once on that map for KPK and JSON alike, and the NIF stays a decoder with no env state. `set`/`set_once` get the same PII policy. A built-in name without one of its required properties warns `missing_builtin_property`; a `$device_id` that is not a string of 1–200 bytes is dropped (`invalid_device_id`); a `session_id` that is not a UUIDv7 or started more than 1 h after / 25 h before the event warns `invalid_session_id`. A trusted proxy's country header (`KET_INGEST_REGION_HEADER`) sets `country_code` for publishable keys and wins over the GeoIP answer.
   A skewed batch's offset (step 2) is rounded to the second and memoized per `(env, batch_id)` for 1 h (`Ket.Ingest.Skew`), so a retry of a skewed batch, which arrives later, gets the same `ts`.
9. `$heatmap` events are turned into `heatmap_points` rows and leave the `events` row set (§3.1).
10. `retention_days` from the env snapshot.

`Ket.Ingest.Enrich.run/3` is pure, apart from ETS reads, and is property-tested.

**R-42 (23 §4.2–§4.3):** these steps appear as the built-in `system` steps of the env's transformation pipeline (GeoIP, user agent, bot classification and URL parsing become switchable); user template and script steps run after step 8, at the edge or in the WAL batch stage (`events_raw` → `events`).

### 6.6 WAL and batchers (extends 01 §6.3)

- WAL record framing per 01: `u32 len | u32 crc32c | payload`. Payload here = `u8 table_id | u32 row_count | bytes rowbinary_block`. One record per request per table.
- Writer shards: `events` × `max(4, schedulers/2)`, all other tables × 1. A request picks its events shard by `:erlang.phash2(env_id, n)`, which keeps an env's rows together for better CH part locality.
- Group commit: a writer collects appends for ≤ 2 ms or ≥ 256 KiB, then `:file.write/2` + `:file.datasync/1`, then replies to all waiters and hands the record batch (binary refs, no copy) to its batcher.
- Batcher flush at 100k rows / 16 MiB / 1 s → `Ket.CH.Write.insert_rowbinary(table, columns, iodata, settings)` with `insert_deduplication_token = "<node>:<table>:<shard>:<segment>:<first_off>-<last_off>"`. CH deduplicates by token only when the table has `non_replicated_deduplication_window > 0` (MergeTree, default 0) or `replicated_deduplication_window` (Replicated), so every Ket table sets it explicitly ([docs](https://clickhouse.com/docs/guides/developer/deduplicating-inserts-on-retries)).
- After a 2xx, the batcher checkpoints `{segment, last_off}` to `wal/<table>/<shard>/checkpoint` (fsynced every 1 s; replay past a stale checkpoint is safe thanks to the token).
- Added (Milestone B, #51): budgeted consumers. `Ket.Ingest.WAL.children/1` takes `[{name, child, cap}]` (the edge's hook WAL consumer, 03 §10.1); their checkpoints do not count for the 80 % gate, and truncation ignores one once more than `cap` bytes of the log lie past it. `Ket.Ingest.WAL.Log.bytes_between/2` and `oldest/0` give such a consumer its lag in bytes and the oldest readable position.

### 6.7 At-least-once and dedup, end to end

| Failure | Outcome | Why it is safe |
|---|---|---|
| SDK sent, response lost, retried to same node | edge `batch_id` cache hit → `duplicate:true` | layer (a) |
| Retried to a different node within 5 min | both nodes accept; rows have identical sort keys (same uuid, event, distinct_id, date) and, in cluster mode, the same shard (Distributed sharding key `cityHash64(env_id, distinct_id)`) and partition | layer (c): `ReplacingMergeTree` collapses on merge. Script hooks are not re-run: the shard owner dedupes by uuid (03 §6.3) |
| Node crash after fsync, before CH insert | WAL replay on restart | layer (b): replayed ranges reuse the same token |
| CH insert succeeded, checkpoint lost | replay re-inserts | layer (b) |
| CH down for hours | WAL grows (20 GiB at ~1 KB/row ≈ 70 min at 5k ev/s, ≈ 3.5 min at the I1 peak of 100k ev/s), then 503 | SDK queues persist; size `KET_WAL_MAX_BYTES` to the outage you want to absorb |
| Disk loss on an edge node (not RAID) | un-flushed rows (≤ 1 s + CH outage window) lost | documented. k8s uses PVC on replicated storage; WAL replication is out of scope |

Residual duplicates: until merge, `count()` can over-count retried rows. Measured rate: `ket_ingest_duplicate_suspect_total` (cache misses on `RETRY`-flagged frames), and the e2e suite measures the post-insert duplicate rate (gate: ≤ 0.1 % before merge, 0 after `OPTIMIZE`).
- Defaults per insight: **unique-user metrics** (`uniq(ket_canon(user_id))`) are unaffected. **Total-count** trends and funnel step counts use `count()` by default with a "exact (dedupe retries)" toggle that switches to `uniqExact(uuid)`; experiment metrics and revenue sums always use `uniqExact(uuid)` / `FINAL` over the analysis window (correctness over speed). The SQL editor documents `FINAL`.
- Merge hygiene: `Ket.CH.Jobs.OptimizeRecent` (daily, `ch_maint`, low priority, `optimize_throw_if_noop=0`) runs `OPTIMIZE TABLE ket.events PARTITION <current month>` per shard when `system.parts` shows > 50 active parts for the partition, so retried rows in old parts do get collapsed.

### 6.8 Async inserts vs app-side batching (decision record)

| Criterion | CH `async_insert=1, wait_for_async_insert=1` | CH `async_insert=1, wait=0` | **Ket WAL + batcher (chosen)** |
|---|---|---|---|
| Ingest p99 | ≥ async flush interval (default ~200 ms+) | low | ~2–5 ms (fsync) |
| Durability at ack | in CH | **none** (buffer lost on CH crash, errors invisible ([docs](https://clickhouse.com/docs/optimize/asynchronous-inserts))) | local fsync |
| Survives CH outage | no (ingest fails) | no | yes (hours) |
| Dedup semantics | changed across versions (since 26.2 async inserts dedup by default ([docs](https://clickhouse.com/docs/optimize/asynchronous-inserts))) | same | explicit token per WAL range, stable |
| Insert count to CH | CH-side batching | CH-side | ≤ 1/s per table-shard per node |
| Complexity | none in Ket | none | WAL + replay code (~1.5k LOC) |

Async inserts stay available only for operator tooling. Ket never relies on them.

### 6.9 Post-ack fan-out contracts

- Event hooks follow R-5: `events.<name>` is **sync** (awaited), `events.<name>.background` is async. The env snapshot carries two sets, `sync_hooked_events` and `background_hooked_events`.
- Sync hooks run **after the WAL fsync and before the 200**, so the events are durable before any hook sees them, and whatever a hook writes (User Store keys, computed values) is readable by the time the SDK gets its response. The edge calls `Ket.Shard.dispatch_events(env_id, user_id, [{uuid, name, ts, wal_pos}], mode: :sync, deadline: d)` for each user in the batch, sends all calls at once, and waits for every reply or the deadline. `d` = the largest declared hook deadline among the matched hooks (03), capped by `KET_INGEST_SYNC_HOOK_MAX_MS` (default 1000).
  - The owner dedupes by uuid, so a retried batch never re-runs a hook. A duplicate `batch_id` is answered from the dedup cache without waiting at all.
  - A timeout or failure never rejects or loses events: the response is still 200 and reports `hooks.timed_out` / `hooks.failed` (§5.3). A timed-out invocation is not retried.
  - Sync waits hold the request process, so they count against `KET_INGEST_MAX_INFLIGHT` (§6.3). No other bound is needed.
  - Batches with no sync-hooked event keep the I1 latency budget. Batches with one pay the hook time on top (I12).
- Background hooks: for names in `background_hooked_events`, the edge casts the same call with `mode: :background` after the response, one cast per user per batch. The owner dedupes by uuid, increments the per-user counter, builds ctx with the post-increment `userTriggerCount` and dispatches the hook (03 §6.3). Durable background hooks are read by the **edge-local** hook WAL consumer (`Ket.Ingest.WAL.consumer/3`, own checkpoint and retention budget, spill to Oban; 03 §10.1), which routes through the same owner path.
- `Ket.Shard.record_activity(env_id, [{user_id, event, count, last_ts}])`: a cast with an aggregate per request for **non-hooked** names and last-seen. It is lossy on crash and repaired from `user_event_counts` on cold load (§9.3). Hooked-name counters are owned by `dispatch_events` so count and invocation cannot race.
- Tail: `Phoenix.PubSub.broadcast("tail:<env_id>:events", sample)` (cluster-wide: the viewer may hold its stream on an `api` node, 01 §7.2) only when `:pg` reports subscribers. Sampled to ≤ 1k events/s per env per edge node.
  - Built: the same endpoint serves the other streams with `?stream=` (`warnings`: each counted ingestion warning; `crashes`: each accepted crash; `ai_requests`, `invocations`, `feedback` for their owners). Event rows also carry `user_id` (`usr_`), the promoted context `columns`, `set` and `set_once`; the 08 §2.7 `props` filter (`[key, op, value]`, ops `eq neq contains gt gte lt lte is_set is_not_set`, `$` context keys read the columns) and a `usr_` user filter run in the viewer process. The per-credential cap (5) and a per-env cap of 100 are cluster-wide (`:pg` groups); the 20 per env per node stays per node.

Open questions: none. Answered: the WAL is not replicated between edge nodes (OD-40). The docs say "put the WAL on durable storage" (NVMe or local SSD, or a replicated PVC on Kubernetes).

Risks
- An fsync-heavy workload on cheap cloud disks (network block storage p99 fsync of 5–20 ms) would break the 10 ms p99. Mitigation: document NVMe/local SSD for edge; expose `KET_WAL_FSYNC=group|interval_10ms|none`, where the `none` trade-off is documented and the ack then means "in memory".
- RowBinary column order coupling between Elixir and the migrations. Mitigation: the boot check compares `DESCRIBE TABLE` with the compiled column list and refuses to start the edge role on mismatch.

---

## 7. ClickHouse data model (full DDL)

Conventions: database `ket`, `env_id` first in `ORDER BY`, `ts DateTime64(3,'UTC')`, per-row `retention_days`, migration templates `{engine}` / `{on_cluster}` (01 §6.4). The `{engine}` template expands `ReplacingMergeTree(...)` to `ReplicatedReplacingMergeTree('/clickhouse/tables/{shard}/ket/<table>', '{replica}', ...)` in cluster mode. CH floor: **25.8 LTS** (OD-32), because JSON is production-ready since 25.3. CI runs against 25.8 and the newest LTS. Features newer than the floor (for example lightweight `UPDATE`, §8.4) are used only behind a version check. ClickHouse Cloud is best-effort (OD-33): the SQL editor needs `CREATE USER`, row policies and custom settings, which Ket's admin user must be allowed to manage.

All tables below set `non_replicated_deduplication_window = 1000` (ignored on Replicated, which uses `replicated_deduplication_window`).

### 7.1 Global objects

```sql
-- 0001_init.sql
CREATE DATABASE IF NOT EXISTS ket {on_cluster};

-- canonical user id after merges (§8); 90-day window + squash keep it small
CREATE TABLE IF NOT EXISTS ket.user_id_overrides {on_cluster}
(
  env_id           UUID,
  from_user_id     UUID,                     -- derived id that was merged away
  to_user_id       UUID,                     -- canonical id (already flattened, never a chain)
  from_distinct_id String CODEC(ZSTD(1)),
  reason           Enum8('identify' = 1, 'alias' = 2, 'merge' = 3, 'chain_flatten' = 4),
  version          UInt64,                   -- epoch µs of decision
  squashed         UInt8 DEFAULT 0,
  is_deleted       UInt8 DEFAULT 0,
  created_at       DateTime64(3, 'UTC')
)
ENGINE = {engine:ReplacingMergeTree(version, is_deleted)}
ORDER BY (env_id, from_user_id)
SETTINGS non_replicated_deduplication_window = 1000;

ALTER TABLE ket.user_id_overrides {on_cluster}
  ADD INDEX IF NOT EXISTS idx_to to_user_id TYPE bloom_filter(0.01) GRANULARITY 1;

CREATE DICTIONARY IF NOT EXISTS ket.user_overrides_dict {on_cluster}
(
  from_user_id UUID,
  to_user_id   UUID
)
PRIMARY KEY from_user_id
SOURCE(CLICKHOUSE(
  TABLE 'user_id_overrides' DB 'ket'
  WHERE 'is_deleted = 0 AND created_at > now() - INTERVAL 90 DAY'
  UPDATE_FIELD 'created_at' UPDATE_LAG 15))
LIFETIME(MIN 20 MAX 40)
LAYOUT(COMPLEX_KEY_HASHED());              -- UUID keys need the complex layout

-- canonical id helper used by every compiled query and the ket_sql views
CREATE FUNCTION IF NOT EXISTS ket_canon {on_cluster} AS (u) ->
  dictGetOrDefault('ket.user_overrides_dict', 'to_user_id', tuple(u), u);
```

**[verify]**: whether `UPDATE_FIELD` with `WHERE` returns the latest version when an override is superseded (ReplacingMergeTree rows are not merged at read). If it does not, the source becomes a `QUERY` with `argMax(to_user_id, version) GROUP BY from_user_id` and full reloads every 60 s, which is fine up to about 5M overrides.

### 7.2 `events`

```sql
CREATE TABLE IF NOT EXISTS ket.events {on_cluster}
(
  env_id            UUID,
  ts                DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
  event             LowCardinality(String),
  uuid              UUID,
  distinct_id       String CODEC(ZSTD(1)),
  user_id           UUID,                                  -- derived; canonical via ket_canon()
  anonymous_id      String CODEC(ZSTD(1)),
  app_user_id       String CODEC(ZSTD(1)),
  session_id        UUID,                                  -- zero UUID = none
  device_id         UUID,
  client_id         UUID,
  -- promoted context
  os                LowCardinality(String),
  os_version        LowCardinality(String),
  browser           LowCardinality(String),
  browser_version   LowCardinality(String),
  device_type       LowCardinality(String),
  device_model      LowCardinality(String),
  device_manufacturer LowCardinality(String),
  app_version       LowCardinality(String),
  app_build         LowCardinality(String),
  lib               LowCardinality(String),
  lib_version       LowCardinality(String),
  locale            LowCardinality(String),
  timezone          LowCardinality(String),
  country_code      LowCardinality(String),
  region            LowCardinality(String),
  city              LowCardinality(String),
  -- web
  url               String CODEC(ZSTD(3)),
  host              LowCardinality(String),
  pathname          String CODEC(ZSTD(3)),
  referrer          String CODEC(ZSTD(3)),
  referring_domain  LowCardinality(String),
  utm_source        LowCardinality(String),
  utm_medium        LowCardinality(String),
  utm_campaign      LowCardinality(String),
  utm_content       LowCardinality(String),
  utm_term          LowCardinality(String),
  screen_name       LowCardinality(String),
  -- groups (project-level type index 0..4)
  group_0           String CODEC(ZSTD(1)),
  group_1           String CODEC(ZSTD(1)),
  group_2           String CODEC(ZSTD(1)),
  group_3           String CODEC(ZSTD(1)),
  group_4           String CODEC(ZSTD(1)),
  -- payload
  properties        JSON(max_dynamic_paths = 512),
  user_set          String CODEC(ZSTD(3)),                 -- JSON text of set/set_once/unset ops (audit/rebuild)
  -- meta
  identity_verified UInt8,                                 -- 01 §4.7; 1 for sk and verified pk traffic
  consent           UInt16,                                -- KPK consent bitmask after edge enforcement (§4.7, 06 §5.3)
  is_bot            UInt8,
  source            LowCardinality(String) DEFAULT 'sdk',  -- 'sdk' or 'import:<kind>' for events received from another collector (12 §9.3, R-30)
  ip                IPv6 DEFAULT toIPv6('::'),             -- only if env.store_ip != 'none'
  ts_offset_ms      Int32 CODEC(T64, ZSTD(1)),
  received_at       DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
  retention_days    UInt16,

  INDEX idx_user        user_id      TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_session     session_id   TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_app_user    app_user_id  TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_uuid        uuid         TYPE bloom_filter(0.001) GRANULARITY 4,
  INDEX idx_received    received_at  TYPE minmax GRANULARITY 1,          -- exports by watermark
  INDEX idx_pathname    pathname     TYPE tokenbf_v1(8192, 3, 0) GRANULARITY 4,
  INDEX idx_conv        properties.`$ai_conversation_id`::String TYPE bloom_filter GRANULARITY 4  -- [verify] index on JSON subcolumn expr
)
ENGINE = {replacing_engine}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, event, toDate(ts), cityHash64(distinct_id), uuid)
SAMPLE BY cityHash64(distinct_id)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS index_granularity = 8192,
         non_replicated_deduplication_window = 1000;
```

Choices:
- **Sort key.** `env_id, event` prunes to one environment and event (the dominant insight filter). `toDate(ts)` prunes ranges, and CH derives `ts` range conditions through the monotonic `toDate`. `cityHash64(distinct_id)` clusters one user's rows, which helps `windowFunnel`/`retention` aggregation locality and compression, and enables `SAMPLE BY`. `uuid` makes the key unique, which turns `ReplacingMergeTree` into exact dedup of retries. **`user_id` is deliberately not in the key**, so the squash (§8.4) can `UPDATE` it (CH cannot update key columns).
- **Cluster mode.** `ket.events_dist` = `Distributed({cluster}, ket, events, cityHash64(env_id, distinct_id))`. The sharding key must equal the sort-key user hash so that (1) retried copies of one event land on the same shard and collapse, and (2) a user's events are shard-local for `windowFunnel`/`retention` (`distributed_group_by_no_merge` is not needed for per-user aggregation). Inserts go through the batcher directly to the local table on the shard chosen by the same hash (Elixir computes it), not through `Distributed` async inserts.
- **Sampling bias.** `SAMPLE BY cityHash64(distinct_id)` samples by the *pre-merge* id: the anonymous and identified halves of a merged user can fall into different samples, which biases sampled funnels toward under-counting conversions that span identify. Sampled queries are labeled "approximate"; funnels and retention never sample by default; identified-only sampled queries sample by `cityHash64(app_user_id)` via a `WHERE` hash filter instead.
- **Partitions.** Monthly: few partitions shared by all projects and environments of the install, and TTL/DSR mutations scoped by month. A daily partition would multiply the part count across environments.
- **`properties JSON(max_dynamic_paths=512)`.** Paths beyond 512 per part go to shared storage (slower but correct). Promoted keys never enter `properties`. Keys containing `.` are ambiguous in the JSON type (dots mean nesting), so the edge escapes literal dots in keys (`.` → `.`-style escape via the CH setting `json_type_escape_dots_in_keys` if available **[verify]**; fallback: the edge rewrites `a.b` to `a\.b` in a reversible escaping documented in the query layer).
- **No projections in v1.** User timelines use `idx_user` (a user hits few granules). A projection `(env_id, user_id, ts)` would double the timeline columns and conflicts with the `user_id` squash updates. Revisit if `bench/query_fixtures` Q10 misses its target.
- **TTL** per row (`retention_days` copied from env at ingest). Changing env retention applies to new rows only; a `Ket.Compliance` job rewrites old rows if retention is shortened.

### 7.3 User data store tables

```sql
-- per-key user properties; version encodes $set/$set_once precedence (§9.2)
CREATE TABLE IF NOT EXISTS ket.user_properties {on_cluster}
(
  env_id      UUID,
  user_id     UUID,                         -- derived id the op arrived on (merged via ket_canon at read)
  key         String,
  value       String CODEC(ZSTD(1)),        -- JSON-encoded scalar/array/object
  value_type  Enum8('null'=0,'bool'=1,'int'=2,'float'=3,'string'=4,'array'=5,'object'=6,'datetime'=7),
  version     UInt64,
  is_deleted  UInt8,                        -- 1 for $unset
  ts          DateTime64(3, 'UTC'),
  source_uuid UUID                          -- event that carried the op
)
ENGINE = {engine:ReplacingMergeTree(version, is_deleted)}
ORDER BY (env_id, user_id, key)
SETTINGS non_replicated_deduplication_window = 1000;

-- one row per (env,user): activity summary maintained by MV
CREATE TABLE IF NOT EXISTS ket.users {on_cluster}
(
  env_id         UUID,
  user_id        UUID,
  first_seen     SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_seen      SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  event_count    SimpleAggregateFunction(sum, UInt64),
  app_user_id    AggregateFunction(argMaxIf, String, DateTime64(3, 'UTC'), UInt8),
  last_country   AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  last_os        AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  last_app_version AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  initial_referring_domain AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  initial_utm_source AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine:AggregatingMergeTree}
ORDER BY (env_id, user_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS ket.users_mv {on_cluster} TO ket.users AS
SELECT env_id, user_id,
       min(ts) AS first_seen, max(ts) AS last_seen, count() AS event_count,
       argMaxIfState(app_user_id, ts, toUInt8(app_user_id != '')) AS app_user_id,
       argMaxState(country_code, ts) AS last_country,
       argMaxState(os, ts) AS last_os,
       argMaxState(app_version, ts) AS last_app_version,
       argMinState(referring_domain, ts) AS initial_referring_domain,
       argMinState(utm_source, ts) AS initial_utm_source,
       max(retention_days) AS retention_days
FROM ket.events WHERE is_bot = 0
GROUP BY env_id, user_id;

-- "triggered events": per user, per event, per day
CREATE TABLE IF NOT EXISTS ket.user_event_counts {on_cluster}
(
  env_id UUID, user_id UUID, event LowCardinality(String), day Date,
  count UInt64, retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine:SummingMergeTree((count))}
PARTITION BY toYYYYMM(day)
ORDER BY (env_id, user_id, event, day)
TTL day + toIntervalDay(retention_days);

CREATE MATERIALIZED VIEW IF NOT EXISTS ket.user_event_counts_mv {on_cluster} TO ket.user_event_counts AS
SELECT env_id, user_id, event, toDate(ts) AS day, count() AS count, max(retention_days) AS retention_days
FROM ket.events GROUP BY env_id, user_id, event, day;

-- "Devices and OSes"
CREATE TABLE IF NOT EXISTS ket.user_devices {on_cluster}
(
  env_id UUID, user_id UUID, device_id UUID,
  first_seen   SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_seen    SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  event_count  SimpleAggregateFunction(sum, UInt64),
  client_id    SimpleAggregateFunction(any, UUID),
  os           AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  os_version   AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  browser      AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  device_type  AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  device_model AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  app_version  AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine:AggregatingMergeTree}
ORDER BY (env_id, user_id, device_id);
-- user_devices_mv: same pattern as users_mv, WHERE device_id != toUUID('00000000-0000-0000-0000-000000000000')

-- groups (v1)
CREATE TABLE IF NOT EXISTS ket.group_properties {on_cluster}
(
  env_id UUID, group_type_index UInt8, group_key String, key String,
  value String CODEC(ZSTD(1)), value_type Enum8('null'=0,'bool'=1,'int'=2,'float'=3,'string'=4,'array'=5,'object'=6,'datetime'=7),
  version UInt64, is_deleted UInt8, ts DateTime64(3, 'UTC')
)
ENGINE = {engine:ReplacingMergeTree(version, is_deleted)}
ORDER BY (env_id, group_type_index, group_key, key);

-- cohort membership (materialized, §10.6)
CREATE TABLE IF NOT EXISTS ket.cohort_members {on_cluster}
(
  env_id UUID, cohort_id UUID, user_id UUID,   -- canonical user ids
  version UInt64, is_deleted UInt8
)
ENGINE = {engine:ReplacingMergeTree(version, is_deleted)}
ORDER BY (env_id, cohort_id, user_id);
```

Aggregating tables have no `TTL` on aggregated time columns. Instead, `Ket.Compliance.Jobs.Retention` runs a nightly `DELETE FROM … WHERE env_id = ? AND last_seen < now() - retention` (lightweight delete) per env **[verify TTL support on SimpleAggregateFunction columns; if supported, use TTL instead]**.

Groups **[added]**: `$groupidentify` also writes `set_once` keys (a version below every `set` row's that falls with time, so a `set` wins and the earliest `set_once` wins) and `unset` keys (`is_deleted = 1`); PostHog's `$group_set` is its `set`. `ket.group_activity` (AggregatingMergeTree by `(env_id, group_type_index, group_key)`: `first_seen`, `last_seen`, `event_count`, a `uniq` users sketch; fed by an MV over the `group_0..4` columns of non-bot events) serves `groups.list` sorted by last seen and first-seen-per-group (lifecycle by group). A group type keeps its name for good; `display_name` / `display_name_plural` are dashboard labels (`groups.update_type`). Ops: `groups.list` (paged, group-property filters, key search), `groups.get`, `groups.users`, `groups.of_user` (merged identities), `groups.property_definitions`, `groups.list_types`, `groups.update_type`. As built (Milestone B): only trusted events (secret key, or a verified user token) register a new type; a public-key event naming an unknown type keeps its other groups and counts the ingestion warning `group_type_unknown`, so end users cannot use up the 5 slots. `groups.update_type` creates an unknown type, so public-key-only apps define their types there.

### 7.4 Sessions

```sql
CREATE TABLE IF NOT EXISTS ket.sessions {on_cluster}
(
  env_id          UUID,
  session_id      UUID,
  user_id         SimpleAggregateFunction(any, UUID),
  start_ts        SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  end_ts          SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  event_count     SimpleAggregateFunction(sum, UInt64),
  pageview_count  SimpleAggregateFunction(sum, UInt64),
  screen_count    SimpleAggregateFunction(sum, UInt64),
  autocapture_count SimpleAggregateFunction(sum, UInt64),
  rageclick_count SimpleAggregateFunction(sum, UInt64),
  entry_url       AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  exit_url        AggregateFunction(argMax, String, DateTime64(3, 'UTC')),
  entry_pathname  AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  referring_domain AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  utm_source      AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  utm_medium      AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  utm_campaign    AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  country_code    AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  device_type     AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  os              AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  browser         AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  app_version     AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  client_id       SimpleAggregateFunction(any, UUID),
  is_bot          SimpleAggregateFunction(max, UInt8),
  retention_days  SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine:AggregatingMergeTree}
PARTITION BY toYYYYMM(UUIDv7ToDateTime(session_id))
ORDER BY (env_id, toDate(UUIDv7ToDateTime(session_id)), session_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS ket.sessions_mv {on_cluster} TO ket.sessions AS
SELECT env_id, session_id,
       any(user_id) AS user_id, min(ts) AS start_ts, max(ts) AS end_ts, count() AS event_count,
       countIf(event = '$pageview') AS pageview_count, countIf(event = '$screen') AS screen_count,
       countIf(event = '$autocapture') AS autocapture_count, countIf(event = '$rageclick') AS rageclick_count,
       argMinState(url, ts) AS entry_url, argMaxState(url, ts) AS exit_url, argMinState(pathname, ts) AS entry_pathname,
       argMinState(referring_domain, ts) AS referring_domain, argMinState(utm_source, ts) AS utm_source,
       argMinState(utm_medium, ts) AS utm_medium, argMinState(utm_campaign, ts) AS utm_campaign,
       argMinState(country_code, ts) AS country_code, argMinState(device_type, ts) AS device_type,
       argMinState(os, ts) AS os, argMinState(browser, ts) AS browser, argMaxState(app_version, ts) AS app_version,
       any(client_id) AS client_id, max(is_bot) AS is_bot, max(retention_days) AS retention_days
FROM ket.events
WHERE session_id != toUUID('00000000-0000-0000-0000-000000000000')
GROUP BY env_id, session_id;
```

Query-time derived: `duration_ms = end_ts - start_ts`, `bounce = pageview_count + screen_count <= 1 AND duration_ms < 10000`. Reads use `GROUP BY session_id` with `-Merge` combinators. Sessions whose ids are not valid v7 (from compat endpoints) are re-keyed by the edge to a v7 derived from the first event ts.

Added columns (migration 0075) **[added]**: first-touch `utm_content`, `utm_term`, `region`, `city`, `locale`, `host`, `screen` (`$screen_width`x`$screen_height`), `click_id` (the first paid click id name), and `entry_page` / `exit_page` over `$pageview` paths and `$screen` names only, so a backend event at the end of a session does not become its exit page.

### 7.5 Rollups

```sql
-- event list, sparklines, unfiltered trends
CREATE TABLE IF NOT EXISTS ket.event_hourly {on_cluster}
(
  env_id UUID, event LowCardinality(String), hour DateTime('UTC'),
  count SimpleAggregateFunction(sum, UInt64),
  users AggregateFunction(uniq, UUID),           -- pre-override ids: approximate DAU
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine:AggregatingMergeTree}
PARTITION BY toYYYYMM(hour)
ORDER BY (env_id, event, hour);
-- event_hourly_mv: SELECT env_id, event, toStartOfHour(ts) hour, count(), uniqState(user_id), max(retention_days) … WHERE is_bot = 0

-- web analytics (v1)
CREATE TABLE IF NOT EXISTS ket.web_hourly {on_cluster}
(
  env_id UUID, hour DateTime('UTC'), host LowCardinality(String), pathname String,
  referring_domain LowCardinality(String), utm_source LowCardinality(String), utm_medium LowCardinality(String),
  utm_campaign LowCardinality(String), country_code LowCardinality(String), device_type LowCardinality(String),
  browser LowCardinality(String), os LowCardinality(String),
  pageviews SimpleAggregateFunction(sum, UInt64),
  visitors AggregateFunction(uniq, UUID),
  sessions AggregateFunction(uniq, UUID)
)
ENGINE = {engine:AggregatingMergeTree}
PARTITION BY toYYYYMM(hour)
ORDER BY (env_id, hour, host, pathname, referring_domain, utm_source, country_code, device_type);
-- web_hourly_mv: WHERE event = '$pageview' AND is_bot = 0
```

### 7.6 Other subsystem tables (base DDL here; owning plans add columns by migration)

```sql
-- crash plan owns grouping/symbolication columns
CREATE TABLE IF NOT EXISTS ket.crash_occurrences {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,                    -- crs_
  issue_id UUID, fingerprint FixedString(16),
  user_id UUID, distinct_id String, session_id UUID, device_id UUID, client_id UUID,
  release LowCardinality(String), platform LowCardinality(String), level LowCardinality(String),
  priority UInt8,                                                     -- 1..5 from ctx.setPriority
  handled UInt8, exception_type LowCardinality(String), message String CODEC(ZSTD(3)),
  frames String CODEC(ZSTD(6)),                                       -- JSON frames (symbolicated when done)
  os LowCardinality(String), os_version LowCardinality(String), device_model LowCardinality(String),
  app_version LowCardinality(String), country_code LowCardinality(String),
  dump_key String, symbolicated UInt8, properties JSON(max_dynamic_paths = 128),
  received_at DateTime64(3, 'UTC'), retention_days UInt16,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine:ReplacingMergeTree}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, issue_id, toDate(ts), uuid)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;

CREATE TABLE IF NOT EXISTS ket.feedback {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,                    -- fbk_
  user_id UUID, distinct_id String, session_id UUID, client_id UUID,
  source LowCardinality(String),                                      -- feedback_source registry key (01 §4.8)
  survey_id UUID, question_id LowCardinality(String),
  rating Int16, rating_scale UInt8,                                   -- 0 scale = no rating
  sentiment_value LowCardinality(String), sentiment_score Nullable(Float32), -- frozen at submit (06 §3.6)
  text String CODEC(ZSTD(3)), tags Array(LowCardinality(String)),
  ai_conversation_id String, ai_message_id String,
  estimated UInt8, confidence Float32,                                -- satisfaction estimates
  attachment_keys Array(String), properties JSON(max_dynamic_paths = 128),
  received_at DateTime64(3, 'UTC'), retention_days UInt16
)
ENGINE = {engine:ReplacingMergeTree}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, toDate(ts), uuid)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;

-- AI plan owns semantics
CREATE TABLE IF NOT EXISTS ket.ai_requests {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,                    -- air_
  conversation_id String, message_id String, user_id UUID, app_user_id String, client_id UUID,
  virtual_key_id UUID, provider LowCardinality(String), provider_connection_id UUID,
  requested_model LowCardinality(String), model_alias LowCardinality(String), resolved_model LowCardinality(String),
  route_reason LowCardinality(String), status LowCardinality(String), http_status UInt16, error_code LowCardinality(String),
  stream UInt8, input_tokens UInt32, output_tokens UInt32, cache_read_tokens UInt32, cache_write_tokens UInt32,
  reasoning_tokens UInt32, cost_micros Int64, latency_ms UInt32, ttft_ms UInt32, upstream_ms UInt32,
  cache Enum8('none'=0,'provider_hit'=1,'exact_hit'=2), prompt_hash FixedString(16), body_key String,
  properties JSON(max_dynamic_paths = 128), received_at DateTime64(3, 'UTC'), retention_days UInt16,
  INDEX idx_conv conversation_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine:ReplacingMergeTree}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, toDate(ts), resolved_model, uuid)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;

-- first/last exposure per (user, flag, variant, day); flags plan owns semantics
CREATE TABLE IF NOT EXISTS ket.flag_exposures {on_cluster}
(
  env_id UUID, flag_key LowCardinality(String), day Date, user_id UUID, variant LowCardinality(String),
  flag_id UUID, experiment_id UUID,
  first_ts SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_ts  SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  exposures SimpleAggregateFunction(sum, UInt64),
  distinct_id SimpleAggregateFunction(any, String),
  rule_id SimpleAggregateFunction(any, String),
  flag_version SimpleAggregateFunction(max, UInt32),
  client_id SimpleAggregateFunction(any, UUID),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine:AggregatingMergeTree}
PARTITION BY toYYYYMM(day)
ORDER BY (env_id, flag_key, day, user_id, variant);
-- written directly by the batcher with pre-aggregated rows (one row per exposure; SDKs dedup per session)

CREATE TABLE IF NOT EXISTS ket.ingest_warnings {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), code LowCardinality(String),
  event LowCardinality(String), count UInt32, sample String CODEC(ZSTD(3)), lib LowCardinality(String)
)
ENGINE = {engine:MergeTree}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, code, ts)
TTL toDateTime(ts) + INTERVAL 30 DAY;
-- edge aggregates warnings per (env, code, event) per 10 s before writing (no row per bad event)

-- heatmaps (§3.1): one row per click point, exploded from $heatmap events at the edge
CREATE TABLE IF NOT EXISTS ket.heatmap_points {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,                    -- source $heatmap event uuid
  user_id UUID, session_id UUID,
  host LowCardinality(String), pathname String CODEC(ZSTD(3)),
  viewport_bucket UInt16,                                             -- 320/375/414/768/1024/1280/1440/1920
  type Enum8('click' = 1, 'rageclick' = 2),
  x UInt16,                                                           -- ‰ of viewport width, 0..1000
  y UInt32,                                                           -- document px
  retention_days UInt16
)
ENGINE = {engine:MergeTree}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, host, pathname, viewport_bucket, toDate(ts))
TTL toDateTime(ts) + toIntervalDay(retention_days);
-- duplicates from retried batches are harmless for a density map, so no ReplacingMergeTree here
```

`script_invocations` (scripts plan) and `deliveries` (messaging plan) follow the same conventions and are defined in those plans.

### 7.7 Codec and type rationale

- `LowCardinality(String)` for anything with < ~10k distinct values per part (OS, browser, country, lib, event, UTM). URLs and paths are high-cardinality, so they use `String CODEC(ZSTD(3))` and a `tokenbf` index.
- Times use `Delta(8)+ZSTD(1)`: they are mostly increasing within a key range.
- No `Nullable`. Absence = empty string / zero UUID, which is cheaper and simpler. Sort keys use the zero UUID as the "none" sentinel (OD-65).
- `Array` columns are fine in CH (the "no arrays" rule is app-DB only).
- `user_set` (JSON of the `$set`/`$set_once`/`$unset` ops per event) is kept (OD-36). It costs about 3–5 % of event storage and lets `user_properties` be rebuilt from `events` alone.

Open questions: none. Answered: CH floor 25.8 LTS (OD-32); keep `user_set` (OD-36).

Risks
- JSON type path explosion in a table shared by all envs: one env with 10k distinct keys pushes paths to shared storage for every env in the same parts. Mitigation: `max_dynamic_paths=512` per part, the governance property cap (2,000 distinct keys per env, then new keys are stored but flagged), and env-sharded writers that keep parts mostly single-env for large envs (§6.6).
- Lightweight `DELETE` for DSR and retention creates masks that slow reads until merged. Mitigation: batch DSR deletes daily per partition.

### 7.8 `revenue_events` (revenue analytics, `Ket.Revenue`) **[added]**

Revenue analytics (01 §1) imports subscriptions and purchases from a source (`rev_` id, per env: Stripe webhooks verified with the `stripe` incoming-webhook scheme, App Store Server Notifications V2 verified by their JWS x5c chain to Apple Root CA - G3, Google Play RTDN pushed by Pub/Sub with an OIDC token checked against Google's JWKS) at `POST /i/v1/hooks/<rev_id>`. A job normalizes each delivery (the Play purchase comes from the Play Developer API) into one row per revenue event, written through the WAL by its own batcher into one table (migration `0090`): `kind` (`purchase`, `renewal`, `subscription_start`, `trial_start`, `trial_convert`, `upgrade`, `downgrade`, `proration`, `cancellation`, `uncancellation`, `billing_issue`, `expiration`, `refund`, `refund_reversal`, `chargeback`, `chargeback_reversal`, `update`), amounts in micros in the original currency and in the env's reporting currency (converted at ingest with a static per-env FX table, Op `revenue_settings.update`), product, plan, interval, country, platform, the provider ids, and the subscription's MRR state after the event (`has_mrr`, `mrr_micros`). `event_key` (the provider's event id, or the invoice / refund / dispute id for cash) is the ReplacingMergeTree key, so redeliveries and the Stripe API backfill count once (reads use `FINAL`). The user id is derived like an event's (§8.1) from the provider's user id (Stripe `metadata.ket_user_id` / Checkout `client_reference_id`, App Store `appAccountToken`, Play `obfuscatedExternalAccountId`) or an explicit mapping (Op `revenue_customers.map`); a customer seen before its user is known gets a stand-in anonymous id that a `$identify` merges later. Each row is mirrored as a `$revenue` event (`revenue_micros`, `amount_micros`, `currency`, `kind`, `product`, ...) on the user's timeline, ingested through `Ket.Ingest.ingest_internal/3` so governance applies. The SQL editor reads the table as the per-env view `revenue` (§10.7.1, row policy on `env_id`, merged user ids).

Metrics (Op `revenue.query`, compiled with the §10 helpers and run under §10.5 limits and the §10.8 cache): MRR / ARR with the movements new, expansion, contraction, churned and reactivation (per customer = canonical user, from consecutive MRR states ordered by event time, so out-of-order deliveries are harmless), paying subscriptions, trials, customers, customer and MRR churn rates, ARPA, quick ratio; cash revenue (gross, refunds, chargebacks, net, payers, ARPPU, ARPU over active users); trial conversion by start bucket; LTV cohorts by first payment or signup month with an ARPA / churn estimate; revenue per Ket cohort; breakdowns by product, plan, interval, country, platform, provider, currency or source; user-property and cohort filters.

---

## 8. Identity resolution and user merging

### 8.1 Derived ids

```
Ket.Users.Id.derive(env_id, kind, distinct_id) ::
  h = SHA-256("ket:usr:v1" ‖ env_id(16 bytes) ‖ kind(1 byte: "a" anonymous | "u" app user) ‖ distinct_id)
  uuid = h[0..15] with version nibble = 8 (RFC 9562 §5.8), variant bits = 10
```

- `kind` keeps `app_user_id="42"` and `anonymous_id="42"` from colliding.
- The external form stays `usr_<26 base32>`. Only the UUID version differs from the UUIDv7 rule (§17.1 asks 01 to register the exception).
- Consequence: every edge node, the AI proxy, the flag evaluator, and scripts can compute a user's id from what they already have, with no lookup.

### 8.2 Merge semantics

| Trigger | Rule | Result |
|---|---|---|
| `identify(app_user_id)` on a device whose anonymous id is A | if `H(a:A)` has no override, or overrides to `H(u:app)` | override `H(a:A) → H(u:app)` |
| same, but `H(a:A)` already overrides to `H(u:other)` (shared device, user switched account) | **no merge**; warning `identify_conflict`; the SDK must call `reset()` on logout | new events use `H(u:app)` directly |
| `alias(new, previous)` with `pk` | allowed only if `previous` is an anonymous id | override `H(a:prev) → H(u:new)` |
| `alias` with `sk`, both identified | allowed | override `H(u:prev) → H(u:new)`, plus flatten |
| Ops `users.merge` (dashboard/API, `users:write`) | allowed | same as sk alias |
| Unmerge: Op `users.unmerge` (dashboard/API, `users:write`, confirm `:destructive`) | allowed | writes `is_deleted=1` for the override. Queries are correct immediately; rows already squashed are rewritten back by a reverse mutation job (`Ket.Users.Jobs.Unsquash`, same literal-mapping form as §8.4) |

Flattening: when `B → C` is created and `A → B` exists, a new row `A → C` (reason `chain_flatten`) is written. `to_user_id` is therefore never itself overridden, and queries need exactly one dictionary hop.

### 8.3 Processing path

1. The edge stores `$identify` / `$create_alias` events like any others (durable in WAL/CH), then post-ack calls `Ket.Users.Identity.notify(env_id, op)`.
2. `Ket.Users.Identity` owners are **partitioned within the env** by `phash2(anonymous_id, 32)` (32 partitions per env, created lazily; key `{env_id, {:identity, p}}` routed by `Ket.Shard`). Conflicts only matter per anonymous id, so serializing per partition is enough and an env doing thousands of logins per second spreads over 32 mailboxes. Budget: ≥ 20k identify ops/s per env (01 P27). Shed policy: a partition whose mailbox exceeds 10k drops the notify (counter `ket_identity_shed_total`); the reconcile job in step 3 replays it within 5 min. `alias`/`users.merge` ops that touch two identified users are routed to the partition of the `from` id; flattening reads the shared hot map. It keeps a hot map `from_user_id → to_user_id` (ETS, bounded LRU of 1M entries per node, loaded from CH on miss) to evaluate the conflict rules, then writes override rows through the batcher (`Ket.Ingest.append(:user_id_overrides, rows)`), and emits `Ket.Shard.merge_user(env_id, from, to)` so hot per-user counters and the KV owner merge (KV merge rule: target wins on key conflict, source keys copied; §9.5).
3. Durability backstop: `Ket.Users.Jobs.ReconcileIdentity` (Oban cron, every 5 min, `unique` per env) scans `events WHERE env_id=? AND event IN ('$identify','$create_alias') AND received_at > watermark` (cheap: `event` is in the sort key) and replays any op without a matching override. A crash in step 2 therefore delays a merge by ≤ 5 min and never loses it.
4. Visibility: the dictionary refresh (`LIFETIME 20–40 s`, plus `UPDATE_LAG`) means a merge is visible to queries in p99 ≤ 90 s (§16).

### 8.4 Squash (keep the dictionary small)

`Ket.Users.Jobs.SquashOverrides` (daily, `ch_maint` queue):
1. Select overrides with `squashed = 0 AND created_at < now() - INTERVAL 1 HOUR`, grouped by env, in chunks of 10k.
2. Group the chunk's overrides by **month partition** across all envs, and issue **one mutation per partition per day** with literal mappings computed in Elixir (deterministic, so no `allow_nondeterministic_mutations` and no replica divergence; `dictGet` is never used in a mutation): `ALTER TABLE ket.events {on_cluster} UPDATE user_id = transform(user_id, [from…], [to…], user_id) IN PARTITION <p> WHERE (env_id, user_id) IN ((e1,u1),(e2,u2),…)` with ≤ 50k pairs per statement (more → several statements in the same daily window) and `mutations_sync = 0`, then poll `system.mutations`. When the pinned CH version supports lightweight `UPDATE` (patch parts) as GA, the same literal form is issued as `UPDATE ket.events SET user_id = transform(…) WHERE …` instead, which avoids rewriting whole parts (verified in spike S8). The same is done for `user_properties` (insert copies under the canonical id with the same version, then a lightweight delete of the old ones). `sessions`, `users`, and the counters are **not** rewritten: they are aggregates and are read with `ket_canon()` at query time.
3. Mark overrides `squashed = 1` (a new version row).
4. Late events (anonymous-only events arriving after the merge, e.g. a stale tab): the daily run also rewrites the current month partition for rows whose `user_id` is in *all* overrides (not just the 90-day window). Combined with the 90-day dictionary, a row is canonical either at read time or after the next squash.

Mutation cost is bounded by touching only partitions with affected users and by batching all envs per partition into one daily mutation (a part holding many envs is rewritten at most once per day, not once per env). When CH lightweight `UPDATE` (patch parts) leaves beta on the pinned version, it replaces `ALTER … UPDATE` ([docs: beta](https://clickhouse.com/docs/sql-reference/statements/update)). Spike **S8** (01 §14) measures write amplification and replica consistency on a 3-replica cluster before this ships.

### 8.5 Who uses which id

| Consumer | Id used |
|---|---|
| Edge, batchers | derived `user_id` |
| Insights (unique users, funnels, retention) | `ket_canon(user_id)` |
| Per-user reads (profile, timeline) | the canonical id + its merged set: `SELECT from_user_id FROM user_id_overrides FINAL WHERE env_id=? AND to_user_id=?` (bloom `idx_to`) → `user_id IN (set)` |
| Flags / scripts `ctx.user` | `Ket.Shard` keyed by canonical id; the shard resolves derived → canonical through `Ket.Users.Identity.canonical/2` (hot map) |
| Exports | `ket_canon(user_id)` at export time + raw `distinct_id` |
| Linked env reads (§8.6) | id derived with the **source** env's id, then `canonical/2` in the source env |

### 8.6 Linked environments (OD-31)

An env can be linked **read-only** to another env's end users, opt-in. The usual case: staging reads production profiles so scripts and flags can be tested against real users.

- Setting: `environments.identity_link_env_id` (nullable). The target must be in the same project and must not itself be linked (no chains). Setting it needs env admin on both envs and is audit-logged.
- Ids: `usr_` ids contain the env id (§8.1), so the same person has different ids in the two envs. A linked read derives the id with the target env: `Ket.Users.Id.derive(link_env_id, kind, distinct_id)`, then resolves merges with `Ket.Users.Identity.canonical(link_env_id, id)`.
- What is readable through the link: profile and properties, event counts, devices, behavior, cohort membership, User Store keys (`get` and `list` only) and user-scoped computed values. Reads go through `Ket.Users.linked_profile/2`, `Ket.UserKV.get/4` with `source: :linked` and `Ket.Computed.get/4` with `source: :linked`.
- What is never shared: writes of any kind (always to the env's own users), insights and KetQL (still one env per query, enforced by the row policy), events, and the `$`-reserved User Store keys.
- Per-user hot state for linked reads lives on the target env's shard owner. The linked env is just one more reader there, so there is no second copy to keep in sync, and a DSR erase in the target env removes the data for both.
- Exposed to scripts (`ctx.user.linked`, 03), to the Ops (`source: "linked"` on `users.get` and the `users.kv_get` / `computed.get` reads, §15) and to the dashboard user page.

Open questions: none. Answered: the server does not auto-reset identity when a device that is already identified identifies as another user. The SDK `reset()` is required on logout (OD-41).

Risks
- Override dictionary memory: about 100 B/entry, so 5M merges in 90 days ≈ 500 MB on each CH node. Budget on the 8 GB reference node (OD-39): **≤ 512 MiB** (`KET_CH_OVERRIDE_DICT_MAX_BYTES`, scale it with RAM). Layout `HASHED_ARRAY` (lower overhead than `COMPLEX_KEY_HASHED`; key packed as `(env_id, from_user_id)` → `to_user_id`) with `SHARDS 16` for parallel load; above budget, the window shrinks automatically (90 → 30 → 7 days) and squash runs twice daily. Alert at 80 % of budget via `system.dictionaries.bytes_allocated`.
- `ALTER UPDATE` mutations on large partitions are I/O heavy. Mitigation: chunking, running off-peak, one concurrent mutation per table, and backoff when `system.mutations` has a long-running mutation (PostHog hit exactly this ([PR 70531](https://github.com/PostHog/posthog/pull/70531))).

---

## 9. User data store

### 9.1 What "the user data store" is (owner's list → storage)

| Owner item | Storage | Read path |
|---|---|---|
| Per-user profile / properties | CH `user_properties` (+ `users` summary) | `Ket.Users.profile/3` |
| Triggered events | CH `user_event_counts` (+ `events` timeline) | `Ket.Users.event_counts/3`, `timeline/3` |
| Devices and OSes | CH `user_devices` (per `$device_id`); CH `user_platforms` (per OS and SDK, §9.7) | `Ket.Users.devices/2`; the `os` list of `users.get` / `users.list` |
| Interaction behavior | CH `sessions` + `events` aggregates on demand (user page); `user_behavior` materialized nightly (cohorts, flags, messaging) | `Ket.Users.behavior/2` |
| User Store, the per-user KV (`ctx.user.kv`; product name per OD-18, code name `UserKV`) | **app DB `user_kv_entries` + `Ket.Shard` owner ETS** | `Ket.UserKV.get/3`, `/c/v1/users/:id/kv` |
| Per-user spending (`ctx.user.spending`, OD-04) | AI plan (04); listed here because all per-user data hangs off `ctx.user` | 04 |
| Computed per-user values | app DB `computed_values` (§11) | `/c/v1` |
| Cohort membership | CH `cohort_members` | `Ket.Cohorts.member_of/2` |

Naming: "user data store" is the owner's name for everything in this table. "User Store" is only the per-user KV row.

App API parity (R-3): every read path in this table has an Op callable with an env `ket_sk_` key (`users.get`, `users.timeline`, `users.event_counts`, `users.devices`, `users.behavior`, `users.kv_*`, `computed.*`, `cohorts.members`; §15). The `/c/v1` routes are the low-latency subset of the same Ops for apps.

### 9.2 User property ops: version encoding

The precedence rule: any `$set` beats any `$set_once`; among `$set`, the latest ts wins; among `$set_once`, the **earliest** wins; `$unset` behaves as a `$set` of a tombstone.

```
version :: UInt64 =
  $set / $unset : (1 <<< 62) ||| ts_us                    -- ts_us < 2^62
  $set_once     : (0 <<< 62) ||| ((1 <<< 62) - 1 - ts_us)
```

`ReplacingMergeTree(version, is_deleted)` keeps the max version. Rows are idempotent (same event, same version) and order-independent, and the table is rebuildable from `events.user_set` (`Ket.Users.Jobs.RebuildProperties`). There is no read-modify-write anywhere.

Profile read (one user, canonical + merged ids):

```sql
SELECT key,
       argMax(value, version)      AS value,
       argMax(value_type, version) AS type,
       argMax(is_deleted, version) AS deleted
FROM ket.user_properties
WHERE env_id = {env:UUID} AND user_id IN {ids:Array(UUID)}
GROUP BY key
HAVING deleted = 0;
```

### 9.3 Profile for evaluation (consumed by flags/scripts via `Ket.Shard`)

`Ket.Users.profile_for_eval(env_id, canonical_user_id) :: {:ok, %Ket.Users.EvalProfile{props: map, first_seen: ms, last_seen: ms, event_counts: %{event => n}, cohorts: [coh_id]}}`

- One CH round trip (a `UNION ALL` of the property query, the `users` merge read, the `user_event_counts` sum per event for events referenced by any active rule or hook, and the cohort membership) on `Ket.CH.Read` with `max_execution_time=0.1`.
- p99 ≤ 40 ms on miss on the 4 vCPU CH reference (§16 Q11, estimate). The shard caches the result (TTL 5 min, with updates applied from post-ack activity).
- Event counts are restricted to the env snapshot's `referenced_events` set, which keeps the payload ≤ 1 KB/user (01 P14).

### 9.4 Interaction behavior metrics

On demand (user page), computed by `Ket.Users.behavior/2` over the last 30 days: `sessions`, `avg_session_duration_ms`, `active_days`, `events`, `pageviews`, `rage_clicks`, `crashes` (`crash_occurrences`), `ai_messages` (`ai_requests` count), `feedback_avg_rating`, `last_seen`, top 5 events, top 5 pages, `platforms` (distinct `client_id`).

Materialized **[added]**: `Ket.Users.Jobs.MaterializeBehavior` (nightly) writes `ket.user_behavior` (`ReplacingMergeTree(version)`, key `(env_id, user_id)`) with the metrics above plus an `engagement_score` (0–100: a weighted z-score of active days, sessions, and key events defined per project) and an RFM segment. This makes behavior usable in cohorts, flags, and messaging without per-request aggregation.

### 9.5 User Store (`Ket.UserKV`, OD-18)

Placement: **hot store, not ClickHouse.** The script API needs `get`, CAS `set(key, fn)`, and read-after-write from the app. CH has no point-write semantics and only eventual merges. The design follows 01 §7.3: an owner shard holds values in ETS, applies writes serially (so CAS is trivial), and flushes to the app DB in batches (≤ 50 ms / 500 ops).

App-DB DDL (Postgres; SQLite mapping per 01 §5.3: `uuid`→BLOB, `jsonb`→TEXT, `timestamp(6)`→TEXT):

```sql
CREATE TABLE user_kv_entries (
  env_id       uuid        NOT NULL REFERENCES environments(id),
  user_id      uuid        NOT NULL,           -- canonical usr_
  key          text        NOT NULL,           -- ≤ 200 B, verbatim
  value        jsonb       NOT NULL,           -- ≤ 16 KiB encoded
  version      bigint      NOT NULL,           -- monotonic per (env,user,key); CAS token
  expires_at   timestamp(6),
  updated_by   text        NOT NULL,           -- actor id: scr_/key_/mem_
  inserted_at  timestamp(6) NOT NULL,
  updated_at   timestamp(6) NOT NULL,
  PRIMARY KEY (env_id, user_id, key)
);
CREATE INDEX user_kv_entries_expiry ON user_kv_entries (expires_at) WHERE expires_at IS NOT NULL;

CREATE TABLE user_kv_namespaces (            -- per-project key policy (optional)
  id          uuid PRIMARY KEY,
  project_id  uuid NOT NULL REFERENCES projects(id),
  key_prefix  text NOT NULL,                  -- e.g. 'suggested'
  visibility  text NOT NULL CHECK (visibility IN ('secret','public_verified','public')),
  ttl_seconds integer,
  inserted_at timestamp(6) NOT NULL,
  updated_at  timestamp(6) NOT NULL,
  UNIQUE (project_id, key_prefix)
);
```

Reserved namespaces: keys starting with `$` (`$flags.`, `$offer.`, `$exp.`, `$iam.`, `$inbox`, `$policy.`) are Ket-owned. `Ket.UserKV` rejects them for script bridge ops (`user.kv.*`), the public/management KV API and SDK writes (`invalid_input:reserved_key`); only the owning internal ops write them (`flags.override`, `offers.grant/revoke`, experiment assignment, in-app delivery, policy assignment `$policy.<policy key>`, 05 §8.6), through `Ket.UserKV.put_reserved/5`, which is not exposed to scripts. Writes carry an optional `idem` key; the owner keeps the last 64 per user for 24 h so a replayed write is a no-op (03 §5.4).

Limits: 1,000 keys and 1 MiB per user. An expiry sweeper (`Ket.UserKV.Jobs.Expire`, every 5 min) deletes expired keys in keyset-paginated batches.

Semantics (documented for scripts): an acknowledged write may be lost if the owner node crashes within the flush window (≤ 50 ms), per 01 §5 risks. Durable writers use `jobs.enqueue`.

On user merge (`Ket.Shard.merge_user/3`), the source keys are copied to the target where the target lacks them, then the source rows are deleted.

**[added]**: `ket.user_kv_changes` CH table (`env_id, ts, user_id, key, value, version, actor`, `ReplacingMergeTree(version)` ordered by `(env_id, user_id, key, version)`), written by the flush path. It makes User Store values filterable in insights (AST scope `kv`) and KetQL (`user.kv.<key>`, §10.7), for example "users with suggestedDiscount ≥ 10" (OD-37, v1), and it is the audit trail. Reserved `$…` keys are not exported to it.

Open questions: none. Answered: User Store values in insights are v1 (OD-37).

Risks
- The SQLite single writer under heavy KV write load: batching reaches about 5k tx/s × 500 ops. Above that, Postgres is required (documented sizing).

### 9.6 Behavior vectors (`Ket.Behavior`, R-16)

Each user gets a cheap, interpretable **behavior vector** in a **behavior space** (`bsp_`): a project-level definition (feature list, window, normalization) computed per environment, so policy targets, flag deltas and users are comparable (05 §8.6). No embeddings model: every dimension is a normalized rate, so a target can be written by hand.

```jsonc
// behavior_spaces.definition
{
  "window_days": 28,
  "features": [                                          // D = total dims ≤ 256
    {"kind": "event_rate", "event": "purchase"},          // per-day count, 1 dim, named "evt:purchase"
    {"kind": "event_hash", "buckets": 64, "exclude": ["$pageview", "$flag_exposure"]},  // long tail: murmur3(event) mod 64
    {"kind": "property_sum", "event": "purchase", "property": "revenue_micros"},
    {"kind": "session", "metric": "sessions_per_day"},    // | avg_duration_s | active_days | bounce_rate
    {"kind": "kv", "key": "planTier", "encode": "onehot", "values": ["free", "pro", "team"]},  // User Store: scripts control features
    {"kind": "computed", "key": "engagement_score"}       // §9.4 user_behavior column
  ],
  "transform": "log1p_zscore",   // x = (log1p(rate) − μ_k) / σ_k, μ/σ frozen per model version | "log1p" | "tfidf_l2"
  "reduce": {"kind": "none"},    // | {"kind": "pca", "dims": 32}: power iteration on the D×D covariance in Ket.Native
  "clusters": 16                 // 0 = off; k-means++ on a 100k-user sample in Ket.Native, for per-cluster deltas
}
```

Why this method: per-feature log-rates are interpretable, z-scoring makes dimensions comparable for a Euclidean metric, feature hashing bounds the long tail, PCA is optional denoising, and everything is one CH pass over `user_event_counts` and `user_behavior` (§9.4). A linear autoencoder equals PCA; the tiny non-linear autoencoder (≤ 20 MB, owner cap) is later and only if PCA explains too little variance.

App DB (definition at project level, models per env; artifacts > 1 MB in `Ket.Storage` kind `behavior-models`):

```sql
CREATE TABLE behavior_spaces (               -- bsp_
  id uuid PRIMARY KEY, project_id uuid NOT NULL REFERENCES projects(id),
  key text NOT NULL, name text NOT NULL, definition jsonb NOT NULL,
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (project_id, key));

CREATE TABLE behavior_space_models (         -- one row per (env, computed model version)
  space_id uuid NOT NULL, env_id uuid NOT NULL, model_version integer NOT NULL,
  stats jsonb NOT NULL,                      -- {mu:[D], sigma:[D], feature_names:[D], pca_ref?, centroids_ref?}
  users bigint NOT NULL, computed_at timestamp(6) NOT NULL,
  PRIMARY KEY (space_id, env_id, model_version));
```

CH table (`priv/ch/migrations/00NN_behavior.sql`, `-- ket:sql_exposed: true` with the `ket_sql_env` row policy, `-- ket:dsr` user-keyed):

```sql
CREATE TABLE IF NOT EXISTS ket.user_behavior_vectors {on_cluster}
(
  env_id        UUID,
  space_id      UUID,
  model_version UInt32,                 -- normalization stats + feature map version
  window_end    Date,
  user_id       UUID,                   -- canonical usr_
  vec           Array(Float32),         -- length D (or PCA dims)
  cluster       UInt16,                 -- 0 when clusters are off
  version       UInt64                  -- ReplacingMergeTree version (UUIDv7 ms)
)
ENGINE = {engine:ReplacingMergeTree(version)}
ORDER BY (env_id, space_id, user_id)
TTL window_end + INTERVAL 90 DAY;
```

Jobs (`Ket.Behavior.Jobs.Compute`, Oban `rollups` queue, per env × space): a nightly full recompute (a new `model_version` only when the feature map changes or weekly, so deltas stay comparable) and an hourly incremental pass for users active in the last hour (same `model_version`). Core statement:

```sql
INSERT INTO ket.user_behavior_vectors
SELECT {env:UUID}, {space:UUID}, {mv:UInt32}, {end:Date}, u,
       arrayMap(k -> toFloat32((log1p(raw[k] / {days:Float64}) - {mu:Array(Float64)}[k]) / {sd:Array(Float64)}[k]),
                range(1, {D:UInt16} + 1)),
       0, {ver:UInt64}
FROM (
  SELECT ket_canon(user_id) AS u,
         sumMap([transform(event, {ev_names:Array(String)}, {ev_idx:Array(UInt16)},
                           {hash_base:UInt16} + murmurHash3_32(event) % {buckets:UInt16})],
                [toFloat64(count)]) AS m,
         arrayMap(k -> m.2[indexOf(m.1, k)], range(1, {D:UInt16} + 1)) AS raw
  FROM ket.user_event_counts
  WHERE env_id = {env:UUID} AND day >= {start:Date} AND day < {end:Date}
  GROUP BY u)
SETTINGS max_execution_time = 1800;
```

`mu`/`sd` come from a first pass over the same window; session, kv and computed features are joined in the same statement; clusters are assigned in CH with `arrayMin` over `L2Distance(vec, centroid_i)` for the bound centroids. PCA and k-means++ run in `Ket.Native` (01 §11.4) on a sample and return small artifacts. Budgets B1, B2, B6, B7 (05 §15). Ops `behavior_spaces.*` and `behavior.vector_get` are listed in 05 §16; the user page shows a "Behavior" panel (top |z| dims, cluster, policy assignments).

As built (Milestone B, #150): `Ket.Behavior` (spaces, runs, reads), `Ket.Behavior.Definition` (checks and dim names: `evt:<event>`, `hash:<bucket>`, `sum:<event>.<property>`, `ses:<metric>`, `kv:<key>=<value>` / `kv:<key>`), `Ket.Behavior.Compute` (the statements) and `Ket.Behavior.Jobs.Compute` (queue `rollups`, nightly full at 02:23 UTC, hourly incremental at :41). Decisions the plan left open: the window is `[today + 1 − window_days, today + 1)` UTC and `window_end` is its exclusive end; `f = sign(r)·log1p(|r|)` (so a negative `kv` number stays finite); `mu`/`sigma` are the mean and population standard deviation over every user with ≥ `min_events` events in the window (`sigma` 0 → 1); `tfidf_l2` stores `idf_k = ln((1 + N)/(1 + df_k)) + 1` as `sigma = 1/idf` and L2-normalizes rows; `cluster` is 1-based (0 = off). A full run fits a new model only when there is none, the definition hash changed, the model is ≥ 7 days old or `new_model: true`; the incremental pass rescores users with an event *received* since the previous run (5 min overlap, ≤ 24 h back) with the current model and does nothing without one. The fit sample is the first `sample` users by `cityHash64(user_id)`, capped at 10M values; PCA dims ≤ 64 and clusters ≤ 64, so the artifacts stay inline in `stats` (no `Ket.Storage` object). Sessions are attributed by session start, bots excluded; `property_sum` reads `events` (bots excluded), the other event features `user_event_counts`. Added: `definition.sample`, `min_events`, `seed`; `kv` `encode: "number"`; table `behavior_space_states` (latest runs per env for `status`); Ops `behavior_spaces.models` and `behavior_spaces.vectors`; the `ket_sql` view `behavior_vectors` (FINAL, row policy). Not built: the `computed` feature kind (needs `ket.user_behavior`, §9.4) and the user-page panel (dashboard, track F). B1/B2 harness: `server/bench/behavior/{gen,run}.exs`. As built (review fixes): a full run deletes the space's rows it did not rewrite (users who left the window, merged ids), an empty-window refit keeps the old model version and purges the vectors, and a run whose (env, space) lock is held does not wait (an incremental is dropped, other runs snooze 60 s).


### 9.7 User platforms: the `os` list (as built, Milestone F, owner item 3j)

A user's OS is a list, not a scalar. CH `user_platforms` (migration 0178, AggregatingMergeTree keyed `(env_id, user_id, os, lib)`, backfilled once from `events`, then an MV over non-bot events with an OS or a `$lib`) keeps first/last seen, event count and the latest non-empty OS version, device type and model, browser and version, SDK version and app version per raw OS and SDK. `Ket.Query.Platforms` turns those rows into the profile's `os` list, one entry per normalized name, latest use first (at most 20 raw rows per user):

`{name, type, last_use, first_use, event_count, os_version, associated_client: {kind, lib, lib_version, browser, browser_version, app_version, device_model}}`

- `name`: `android`, `ios` (iOS and iPadOS), `win32`, `macos`, `linux` (and distributions), `chromeos`, `windows_phone`; any other OS lower-cased with `_` separators; `server` for a server SDK event without an OS, `unknown` for another SDK event without one.
- `type`: the device type wins (`mobile`/`tablet` → `mobile`, `desktop`), then a server SDK (`server`), then the name (phones `mobile`, desktop OSes `desktop`), else `other`. `associated_client.kind` is `browser` (a browser or the web SDK), `server`, `app` (another SDK) or `unknown`.
- Breaking change: `users.get` / `users.list` `os` is this list; `last_os` (deprecated, one version) keeps the former scalar, the latest raw OS string. Scripts: `ctx.user.os` (`UserOs[]`, 03 §7), loaded with the shard profile (`[]` while `propsLoaded` is false; the §9.3 profile source is not wired yet).
- Filters and cohorts: the virtual user properties `$os_name` and `$os_type` match any of the user's platforms (`uses android`: `$os_name eq android`; `has desktop`: `$os_type eq desktop`; `neq` / `nin` mean none of them). The same rule table compiles to SQL, so names agree; a filter tests each raw OS and SDK row, while the profile shows one entry per name with its latest type and client (macOS through a browser and a Node server SDK is one `macos` entry, yet matches both `desktop` and `server`).
- The `users` summary (and `user_devices`) keep the latest NON-EMPTY country, OS and app version (`argMaxStateIf`): a later event without them (a server SDK event, a `$set`) no longer blanks them. Migration 0178 repairs users aggregated before it with one correction row each (the latest non-empty values, stamped 1 ms after the last event).
- Country: an explicit `$geo_country` / `$geoip_country_code` property (ISO 3166-1 alpha-2, any case; §6.5) fills the country only when the trusted proxy header and the GeoIP database give none (no database, no address, or `$geoip_disable`), so an end user cannot override them; it stays in `properties`.
- DSR deletes `user_platforms` with the other `ch:users` tables; the daily rollup sweep (06 §5.5) ages it out by `(env_id, user_id, os, lib)`.

---

## 10. Query layer (`Ket.Query`, `Ket.Insights`, `Ket.Cohorts`)

### 10.1 Pipeline

```
insight AST (JSON, snake_case)  ──validate (OpenApiSpex)──▶ %Ket.Query.Ast{}
  ──Ket.Query.Plan.choose/2──▶ rollup | raw | sampled
  ──Ket.Query.<Kind>.compile/2──▶ {sql, params, settings}
  ──Ket.Query.Cache (key = sha256(sql, params, env config_version, overrides_epoch))──▶ hit? return
  ──singleflight (per key, ETS + waiting callers)──▶ Ket.CH.Read.query/4 (query_id = request_id)
  ──decode (RowBinaryWithNamesAndTypes)──▶ %Ket.Query.Result{columns, rows, meta}
```

`meta`: `query_ms`, `rows_read`, `bytes_read` (from the CH `X-ClickHouse-Summary` header), `cached`, `sampled`, `rollup`, `sql` (returned only to actors with `sql:read`).

KetQL (§10.7) has its own front end (parse → rewrite → print) and then joins this pipeline at the cache step, running through `Ket.CH.Read` as the env's `ket_sql_<env>` user instead of the Ket service user.

### 10.2 AST (shared by UI, REST, MCP, agent)

```json
{
  "kind": "trends",
  "date_range": { "from": "-30d", "to": null, "timezone": "Europe/Rome" },
  "interval": "day",                    // any WindowUnit (01 §4.9); week starts Monday; minute only for ranges <= 24 h
  "series": [
    { "event": "signup_clicked", "math": "dau",
      "filters": [ { "scope": "event", "prop": "plan", "op": "eq", "value": "pro" } ] },
    { "event": "$pageview", "math": "total" }
  ],
  "formula": "A / B",
  "breakdown": { "scope": "event", "prop": "$os", "limit": 25 },
  "filters": [ { "scope": "user", "prop": "country", "op": "in", "value": ["IT", "DE"] },
               { "scope": "cohort", "op": "in", "value": "coh_01jdc..." } ],
  "exclude_bots": true, "exclude_test_accounts": true,
  "compare": "previous_period",
  "sampling": null
}
```

Kinds: `trends`, `funnel`, `retention`, `paths`, `stickiness`, `lifecycle`, `heatmap`, `sql` (a saved KetQL or raw query with a visualization and an optional transform, §10.9). Property scopes: `event` (promoted column or `properties.<path>`), `user` (`user_properties` subquery), `session` (`sessions`), `group`, `cohort`, `kv` (User Store via `user_kv_changes`). Operators: `eq, neq, in, nin, contains, not_contains, regex, gt, gte, lt, lte, is_set, is_not_set, between, before, after`. `math`: `total, dau, wau, mau, unique_users, unique_sessions, sum, avg, min, max, median, p90, p95, p99` (of a numeric property), `per_user_avg`.

Added (R-33, 15 §3–§4): kind `time_heatmap` (weekday × hour punch card, day-of-month × hour, date × hour and calendar grids with segments, marginals, the viewer's or the project's time zone and a summary line; one series, `math` total, uniques or property maths), the series event `$any` (every event; trends too), and the vizzes `pie donut treemap gauge bar_list time_heatmap`.

### 10.3 Compilation (examples)

Trends, with `math = dau`:

```sql
SELECT toStartOfDay(ts, {tz:String}) AS bucket,
       uniq(ket_canon(user_id))       AS value
FROM ket.events
WHERE env_id = {env:UUID}
  AND event = {e0:String}
  AND ts >= {from:DateTime64(3)} AND ts < {to:DateTime64(3)}
  AND is_bot = 0
  AND properties.plan::String = {p0:String}
GROUP BY bucket
ORDER BY bucket WITH FILL FROM toStartOfDay({from:DateTime64(3)}, {tz:String})
                     TO {to:DateTime64(3)} STEP INTERVAL 1 DAY
SETTINGS log_comment = {lc:String}
```

Funnel (ordered, conversion window W):

```sql
SELECT level, count() AS users FROM (
  SELECT ket_canon(user_id) AS u,
         windowFunnel({w:UInt64})(toDateTime(ts),
            event = {e0:String} AND ts < {to:DateTime64(3)},
            event = {e1:String},
            event = {e2:String}) AS level
  FROM ket.events
  WHERE env_id = {env:UUID} AND event IN ({e0:String}, {e1:String}, {e2:String})
    AND ts >= {from:DateTime64(3)} AND ts < {to:DateTime64(3)} + toIntervalSecond({w:UInt64})
    AND is_bot = 0
  GROUP BY u
) WHERE level > 0 GROUP BY level ORDER BY level
```

- Strict order uses `windowFunnel(w, 'strict_order')`. Unordered steps are compiled to per-user `minIf(ts, cond)` arrays. Time-to-convert uses `groupArray` per user with step timestamps. A breakdown by first-step property uses `argMinIf(prop, ts, event = e0)`.
- Retention: per-user `min(toStartOfInterval(ts))` for the start event within the cohort range, then `retention(cond_p0, …, cond_pN)` over return-event periods, or array arithmetic for "recurring". Output is an N×N triangle.
- Paths: per session, `arraySort(x -> x.1, groupArray((ts, step_label)))` with consecutive dedup, limited to 20 steps after the start point. Edges `(i, source, target)` are aggregated top-K = 50 per level, and the rest become `other`. Sampling is on by default above 100M rows.
- Stickiness: per user `uniqExact(toStartOfDay(ts))` within the range, then a histogram 1..N.
- Heatmap: click map = `SELECT intDiv(x, 10) AS xb, intDiv(y, 20) AS yb, count() FROM ket.heatmap_points WHERE env_id = … AND host = … AND pathname = … AND viewport_bucket = … AND ts BETWEEN … [AND type = …] GROUP BY xb, yb` (a 100-column grid by 20 px rows; the sort key makes this a range read). Scroll map = `histogram` of `properties.$prev_pageview_max_scroll_pct` over `$pageleave` for the same `pathname`. Filters on user, cohort and session work as in trends, through `user_id` / `session_id`.
- Lifecycle: per period, each active canonical user is classified as `new` (`users.first_seen` in period), `returning` (active in previous period), `resurrecting` (inactive in previous, seen before), and `dormant` (active previous, not current; negative bar).
- Breakdowns: a two-phase top-N. Phase 1 gets the top 25 values by the series' math over the whole range, and phase 2 computes series for those plus `$other`. Both run in one SQL statement via a `WITH top AS (…)` CTE.
- User-property filters: `ket_canon(user_id) IN (SELECT ket_canon(user_id) FROM ket.user_properties WHERE env_id = … AND key = … GROUP BY user_id HAVING argMax(value, version) = …)`.
- Cohort filters: `ket_canon(user_id) IN (SELECT user_id FROM ket.cohort_members FINAL WHERE env_id = … AND cohort_id = … AND is_deleted = 0)`.

Options beyond the examples above (designed after PostHog and Amplitude; each module doc in `Ket.Query.*` has the details):
- Trends: maths `per_user_avg|min|max|median|p90|p95|p99` (per bucket, each actor's count or, with `prop`, property sum), `first_time` (first-ever matching event in the bucket; reads the event's history before `to`) and `p75`; `trends.display: cumulative` (running totals; distinct actors so far for `unique_users`/`dau`) and `trends.smoothing` (trailing moving average). DAU/MAU is the formula `A / B` over `dau` and `mau`. `compare_to: "-1y"` compares with the range shifted back (trends, funnel, stickiness, lifecycle).
- Funnels: `funnel.viz` `time_to_convert` (histogram of seconds between `from_step` and `to_step`, `bins` or `bin_seconds`) and `trends` (entered and converted per `interval` bucket of the first step); `breakdown_attribution` `first_touch` (default), `last_touch` or `step` (`attribution_step`).
- Funnel correlation: `max_p_value`, `exclude` (property values or whole properties), `target_step`, type `user_properties` (every user property over the `max_props` most common keys), breakdown and sampling.
- Retention: `cumulative` (returned in period k or later), `brackets` (columns of several periods), breakdown by the first start event's value or a user/group property, and an `average` row (mean and weighted).
- Paths: `cleaning` (regex → alias), wildcard `groupings`, `exclude` nodes, `per: user`, `window` from the start (or before the end), `min_edge_weight`/`max_edge_weight`, drop-off per node, and paths around a funnel (`funnel_step`, `funnel_mode` between, dropoff, after, before; one path per user).
- Stickiness and lifecycle take `compare`; stickiness takes a breakdown (actors by windows with that value), lifecycle a user-property breakdown.

### 10.4 Planner choices

| Condition | Plan |
|---|---|
| trends, `math ∈ {total, dau(approx)}`, no filters/breakdown except `event` | `event_hourly` rollup (§7.5), p95 ≤ 250 ms (Q7) |
| web dashboard tiles | `web_hourly` |
| estimated rows > `sampling_threshold` (100M, env setting) and the user did not opt out | `SAMPLE 0.1`, results scaled, `meta.sampled = 0.1` |
| otherwise | raw `events` |

The row estimate comes from `event_hourly` counts (cheap) before compiling the raw query.

It applies to the kinds that may be sampled (trends of `total`/`sum` not served by the rollup, funnel, funnel correlation, paths), only when the `insights.query` Op runs it (`Ket.Query.Sampling`); an AST opts out with `auto_sampling: false` and `meta.auto_sampled` says it happened. The threshold is `Ket.Query.Limits` `sampling_threshold` until an env setting exists.

Web dashboard tiles **[added]** (`insights.web`, `Ket.Query.Web`): overview, series, pages, session tables (entry/exit page, referrer, channel type, UTM source/medium/campaign/content/term, device, browser, OS, screen size, country, region, city, language, hostname), web vitals (LCP/INP/CLS/FCP/TTFB p50/p75/p90/p99 with the web.dev Good / Needs improvement / Poor shares, overall and per page), engagement from `$pageleave` (average scroll depth, share scrolled ≥ 75 %, time on page), outbound links (`$autocapture` clicks whose `href` is on another domain), 404 pages (`$title` with `404` or "not found"; the SDK sends no status), and conversion goals (an event name or a `$pageview` path glob; converting visitors in the overview, `conversions` per session table row). Filters and `path_prefix` apply to the events of every tile; `bots` is `exclude` (default), `include` or `only`; `compare` repeats every tile; `refresh` and the cache metadata work as in `insights.query`. Sessions are found through their pageview events, so a skewed client clock in the session id's UUIDv7 time does not drop them. `insights.web_live` counts current visitors (any non-bot event), sessions and pageviews in the last 1–60 minutes (default 5) with top pages, referrers and countries; it is never cached.

### 10.5 Execution limits (per 01 §6.2, tightened)

These limits protect the server from expensive queries, not envs from each other (R-1).
- `Ket.CH.Read` settings: `readonly=2`, `max_execution_time=30` (interactive), `max_memory_usage=2G`, `max_bytes_before_external_group_by=1G` and `max_bytes_before_external_sort=1G` (large funnels and paths spill to NVMe instead of failing), `max_rows_to_read=5e9`, `max_threads=0` (all cores), `use_query_cache=0` (we cache in Elixir). Memory values are sized for the 8 GB reference node (OD-39) and are instance settings that scale with RAM.
- Per-env interactive concurrency is 4, and per CH node it is 8 (2 × vCPU on the reference). Overflow waits up to 2 s, then `429 query_concurrency`.
- Long queries: if not done in 5 s, the REST call returns `202 {query_id}`. Dashboard clients get the result on `/socket` topic `query:<query_id>`; app API clients (`ket_sk_`) poll `GET /api/v1/environments/:env_id/queries/:query_id` (same Op, `insights.query_result`). A client disconnect, or `DELETE` on that URL, triggers `KILL QUERY WHERE query_id = …`.
- Dashboards: tiles whose last run was > 10 s are refreshed by `Ket.Insights.Jobs.RefreshDashboard` (Oban, `rollups` queue) every N minutes (default 15 min, 1 min for "live" tiles), not on page load (01 §6.5).
- As built (Milestone A): `insights.query` and `sql.query` take `async` and `wait_ms` (default 5000); a query still running then answers `{status: "running", query_id: "qry_…"}`, which REST maps to `202`. `insights.query_result` / `sql.query_result` return `running` (with progress: rows read of ClickHouse's estimate, elapsed), `done` (the result), `failed` or `cancelled`; `insights.query_cancel` / `sql.query_cancel` kill the statements by their query-id prefix. Handles answer only their own env and kind, results are kept 10 minutes, and the node that runs the query holds them (other nodes forward by the node hash in the handle). Until dashboards exist, the refresh above is a per-node background refresh of every insight whose statements took > 10 s (§10.8), on a node timer rather than Oban, because the result cache it warms is per node.

### 10.6 Cohorts

- Definition (`cohorts` app-DB table, project level; rules are AST-filter shaped): property rules, behavioral rules ("did `event` ≥ N times in last D days", "did not do X", "first did X in range"), and nested cohorts (depth ≤ 3).
- Materialization: `Ket.Cohorts.Jobs.Materialize` every 15 min per env (and on save) runs `INSERT INTO ket.cohort_members SELECT … ` with the new `version`, then a tombstone insert for members that left (an anti-join of the previous version). Target: 10M users ≤ 4 min on the 4 vCPU CH reference (Q12, estimate). Runs go through the `Ket.CH.Batch` pool one at a time per CH node, so with many large cohorts the effective interval stretches beyond 15 min; the cohort page shows the last materialization time.
- Static cohorts: CSV upload (app_user_id or distinct_id list) → derived ids → `cohort_members`.
- Added (Milestone G, #217): `activity` rules (active days in a window, first seen), `behavior` `first_seen_within`, cohort `key` / `emit_events`, the seven `$` lifecycle cohorts and the `$cohort_entered` / `$cohort_exited` diff (05 §12.4).
- Consumers: query filters, flags targeting (through `profile_for_eval.cohorts`), messaging segments, exports.
- Added (Milestone A completeness): a behavioral `sequence` rule ("did A, then B within N days", a two-step `windowFunnel`); static cohorts by `usr_` id (`id_type: user_id`); CSV upload (`cohorts.import_csv`: create, replace or append; ≤ 100 000 ids, 8 MiB; rejected rows reported by line); `cohorts.duplicate`; "save as cohort" from an insight (`cohorts.create_from_insight`: the users of a trends point, a funnel step or drop-off, or a retention cell, with the insight's clock frozen, materialized in that env only); `cohorts.size_history` (one row per successful run, 400 days); `cohorts.export` (members with up to 20 user properties, JSON or CSV pages); `cohorts.member_of` and `Ket.Cohorts.member_of/3` (§17.2), answered from a per-node cache that every finished materialization retires cluster-wide, so membership is as of the latest materialization. A materialization of one cohort in one env holds a cluster-wide lock (`:global`), so two jobs nodes never run it at once; edits and one-cohort runs bump the env's `config_version`, so cached insight results filtered on the cohort recompute. Lifecycle-stage cohorts are not built (`first` covers "new").

### 10.7 SQL editor: KetQL over ClickHouse SQL (v1, OD-42)

Two dialects share one execution path:
- **KetQL** (default): ClickHouse `SELECT` syntax plus HogQL-style sugar (§10.7.2), translated in Elixir to plain CH SQL. The editor shows the translated SQL in a side panel.
- **Raw** (`dialect: "clickhouse"`): plain CH SQL against the same `ket_sql` views, passed through unchanged. It is the escape hatch for syntax the KetQL parser does not cover.

Both run as the env's CH user against `ket_sql`, so the isolation in §10.7.4 applies to both and never depends on the translator. `sql.query` is the same Op for the dashboard, MCP/agent, scripts and the app API with a `ket_sk_` key (R-3); a key runs as its own env's CH user.

Added (R-33, 15 §7–§8): a visual query builder writes KetQL from a typed state (`sql.build`, and `sql.unbuild` back when the query fits), and `sql.assist` plus the agent helper write, explain, fix, optimize and convert queries as diffs the member applies.

#### 10.7.1 Visible schema

Database `ket_sql` with views `events`, `users`, `user_properties_latest`, `user_kv_latest`, `sessions`, `user_event_counts`, `user_devices`, `groups`, `heatmap_points`, `crashes`, `feedback`, `ai_requests`, `flag_exposures`, `cohort_members`. Views hide `env_id`, give canonical `user_id`s (through the overrides join in §10.7.4 item 4), apply `-Merge` combinators to aggregates, filter `is_bot` by default (`events_all` includes bots), and add friendly aliases (`timestamp` for `ts`). `GET /api/v1/environments/:env_id/schema` returns the views, columns and the property definitions for editor completion.

#### 10.7.2 Sugar and its translation

| KetQL | ClickHouse SQL produced | Notes |
|---|---|---|
| `properties.$os`, `properties.plan.tier` | the promoted column when the key is promoted (§3.3, e.g. `os`); otherwise ``properties.`plan`.`tier`::T`` with `T` from the property definition's inferred type (`String`, `Float64`, `Bool`, `DateTime64(3)`), or the bare `Dynamic` subcolumn when no type is known | `$` keys need no quoting; literal dots in keys use the §7.2 escaping |
| `user.properties.plan` (alias `person.properties.plan` for PostHog users) | `__up.plan`, plus one `LEFT JOIN (SELECT user_id, JSONExtract(anyIf(value, key = 'plan'), 'T') AS plan, … FROM user_properties_latest WHERE key IN (…) GROUP BY user_id) AS __up USING (user_id)` per query scope | all keys referenced in a scope share one join; ≤ 50 keys per query |
| `user.kv.suggestedDiscount` | the same pattern over `user_kv_latest` (`__ukv`) | OD-37 |
| `session.duration`, `session.entry_url`, `session.bounce`, … | `LEFT JOIN sessions AS __s ON __s.session_id = events.session_id` plus the derived expressions of §7.4 | |
| `groups.company.properties.size` | `LEFT JOIN groups AS __g0 ON __g0.group_key = events.group_<i>` with `i` from the project's group-type index | |
| `inCohort('coh_…')` or `inCohort('Power users')` | `user_id IN (SELECT user_id FROM cohort_members WHERE cohort_id = toUUID('…') AND is_deleted = 0)` | names are resolved at translation; an ambiguous name is an error |
| prefixed id literals (`'usr_…'`, `'ses_…'`, `'dev_…'`, `'cli_…'`) compared with a UUID column | `toUUID('…')` decoded from the base32 form | |
| `{date_from}`, `{date_to}`, `{interval}`, `{filters}` | bound query parameters from the dashboard date picker and filter bar; `{filters}` expands to the filter AST compiled as in §10.3 | a placeholder with no value is an error |

Rewrites apply only to identifiers that name resolution binds to `ket_sql` view columns. A CTE or alias that the user names `properties` or `user` is left alone.

#### 10.7.3 Translator (`Ket.Query.KetQL`)

- Parser: NimbleParsec, over a documented subset of ClickHouse `SELECT`: `WITH` (CTEs), `SELECT [DISTINCT]`, `FROM` (views, subqueries, `ARRAY JOIN`), every `JOIN` kind, `PREWHERE`, `WHERE`, `GROUP BY [WITH ROLLUP | CUBE | TOTALS]`, `HAVING`, `QUALIFY`, `ORDER BY [WITH FILL]`, `LIMIT [BY]`, `OFFSET`, `UNION ALL | DISTINCT`, window functions, lambdas, `CASE`, `::` casts, array/tuple/map literals and `{name:Type}` parameters. Function names pass through unchecked: CH validates them and enforces grants. Anything outside the subset is a parse error that suggests raw mode.
- Passes: parse → name resolution (scopes, aliases, CTEs, views) → sugar rewrite → join insertion per scope → print (canonical CH SQL, every identifier backquoted).
- Output: `{sql, params, referenced_views, source_map}`. The source map turns CH error positions back into KetQL positions where it can.
- Limits: 64 KiB input, AST depth ≤ 64, ≤ 16 inserted joins.
- Tests: golden files (`test/query/ketql/*.ketql` → `.sql`); a property test that prints random ASTs and parses them back; and CI executes every golden output against a fixture CH, so translations stay valid CH SQL on the 25.8 floor and the newest LTS.

#### 10.7.4 Isolation, enforced by ClickHouse

Under R-1 every member is trusted, so this is not tenant isolation. It keeps a query inside one environment (staging vs production), enforces per-env RBAC for members, and confines env-scoped `ket_sk_` keys calling `sql.query` through the app API.

  1. **One CH user per env**, created lazily by `Ket.Query.SQL.Users`: `CREATE USER IF NOT EXISTS ket_sql_<env_hex> IDENTIFIED WITH sha256_password BY '<HMAC(secret_key_base, env_id)>' DEFAULT DATABASE ket_sql SETTINGS PROFILE 'ket_sql', SQL_ket_env_id = '<env uuid>' CONST` **[verify CONST constraint syntax on CREATE USER]**, `GRANT ket_sql_role TO ket_sql_<env_hex>`.
  2. Role `ket_sql_role`: `GRANT SELECT ON ket_sql.*` only. No `CREATE TEMPORARY TABLE`, `URL`, `REMOTE`, `S3`, `FILE`, `MYSQL`, `POSTGRES` grants, so table functions fail (they require those privileges ([GRANT docs](https://clickhouse.com/docs/sql-reference/statements/grant))). No `system.*` except `system.numbers` and `system.one`.
  3. Views in `ket_sql` are `SQL SECURITY DEFINER` with `DEFINER = ket_sql_definer`. `ket_sql_definer` holds `SELECT` on the exposed `ket.*` base tables; `ket_sql_role` holds `SELECT` on `ket_sql.*` **only** (no base-table grant, so there is no direct base-table path). Row policies on every exposed base table: `CREATE ROW POLICY ket_sql_env ON ket.events USING env_id = toUUID(getSetting('SQL_ket_env_id')) TO ket_sql_definer`. The setting is the *invoker's* `CONST` session setting, which `getSetting` still reads inside a DEFINER view, so the definer's reads are filtered to the invoking env **[verify in S3: `getSetting` resolves the invoker's custom setting under DEFINER views, and row policies TO the definer apply]**. Fallback if S3 shows the setting is not visible: materialize one DEFINER view set per env (`ket_sql_<env_hex>.*`, created with the env user) with the env id as a literal.
  4. `ket_canon()` is **not** used in `ket_sql` views: the `events` view joins `ket.user_id_overrides FINAL` filtered by the same env predicate (`LEFT JOIN … ON o.from_user_id = e.user_id`), and `ket_sql_role` has no `dictGet` grant (`REVOKE dictGet ON *.* FROM ket_sql_role`), because dictionaries ignore row policies.
  5. CI `ch-row-policy` (01 §3.4): every `ket.*` migration declares `-- ket:sql_exposed: true|false`; exposed tables must create the `ket_sql_env` row policy in the same migration. Tables added by plans 03–07 follow the same rule.
  6. Profile `ket_sql`: `readonly=2`, `max_execution_time=60`, `max_result_rows=100000`, `max_memory_usage=2G`, `max_bytes_before_external_group_by=1G`, `max_rows_to_read=5e9`, all with `CONST`/`max` constraints, so `SETTINGS` clauses in user SQL cannot raise them. These protect the server from a runaway query (memory sized for the 8 GB reference, OD-39).
- Elixir-side checks (defense in depth, not the boundary): for KetQL the parser accepts only one `SELECT`/`WITH` statement; raw mode must start with `SELECT`/`WITH` after comments are stripped and be a single statement. Both have a 64 KiB max length and a forced `LIMIT 10000` wrap for UI display (full results via export).
- If spike S3 shows that `getSetting` does not see the invoker's setting inside DEFINER views, item 3's fallback applies (one DEFINER view set per env with the env id as a literal). The editor ships in v1 either way.
- Added (Milestone A completeness): `{filters}` takes every filter scope; `user`, `kv`, `cohort`, `session` and `group` become `IN (SELECT …)` over the env's own views, so they need neither a base table nor `ket_canon`. Property types for the sugar's casts are inferred per env from the latest 10 000 events (`JSONAllPathsWithTypes`) and `user_properties_latest.value_type`, cached 10 minutes; group types and cohort names come from the project. `sql.schema` returns those properties, group types and cohorts; `sql.column_values` gives the most frequent values of one column (or `properties` key). `sql.estimate` runs `EXPLAIN ESTIMATE` of the translated SQL as the env user and returns totals only (rows, marks, parts; no table names): the views filter on `env_id`, the first sort-key column, so the selected granules are the env's own. `sql.download` returns up to 99 999 rows as CSV or JSON (one row under the profile's `max_result_rows`, to tell a truncated result). `sql.history` lists the caller's own runs (text, status, time, rows; never results; 500 kept per caller and env). `heatmap_points` is exposed (§10.7.1) with its row policy. Cluster mode: every statement of the per-env objects runs `ON CLUSTER`, and the events views read `events_dist`, which gets the row policy too.
- As built (Milestone B, review 6): raw SQL cannot mask PII-tagged values (OD-26), so the Ops that return rows (`sql.query`, `sql.query_result`, `sql.download`, `sql.column_values`, `insights.run` of a SQL insight, `exports.create` of a SQL source) also need `pii:read`; script actors pass on their granted `sql:read` (scripts never hold specials). `sql.query`, `sql.download` and SQL `insights.run` write a sensitive-read audit row (`read:<op>`, 06 §5.9: query SHA-256, dialect, outcome, rows; never the text). `sql.download` caps its result at 16 MiB (`max_result_bytes`, below the profile's 64 MiB) because Ket decodes it to apply CSV formula defusing; ad-hoc exports stream ClickHouse's CSV unchanged. An env user ClickHouse no longer knows (codes 192/516: a reset, or a drop on another node) is set up again once per query.

### 10.8 Caching

- L1 Cachex per node (512 MB) per 01 §6.5. TTL: ranges ending in the last hour → 30 s; ranges ending in the last day → 5 min; fully historical → 24 h.
- The key includes `config_version` (filters on definitions such as cohorts and test accounts) and `overrides_epoch` (bumped by merge processing at most once per minute per env), so merges invalidate unique-user results.
- Singleflight: identical concurrent queries wait on one CH execution (an ETS entry keyed by cache key → waiting pids).
- Incremental refresh **[added]**: trends results are cached per bucket. On refresh, only buckets ≥ `now - 2 × interval` are recomputed and merged.
- KetQL results use the same cache; the key is built from the translated SQL, so two KetQL spellings of one query share an entry.
- As built (Milestone A): incremental refresh applies to trends without breakdown or comparison whose range is relative and ends now; the kept buckets live 24 h, and the full range's first bucket is read from ClickHouse's range expressions. KetQL entries live 60 s. Every caller of an entry is registered as a waiter; when none is left, the running statement is killed (`KILL QUERY`) and stopped. Telemetry `[:ket, :insights, :cache]` counts hits, misses and refreshes; `insights.cache_stats` shows an env's entries, bytes and counters per node and `insights.cache_clear` drops them on every node (a PubSub broadcast; `config_version` and `overrides_epoch` in the key already invalidate cluster-wide).

Open questions: none. Answered: HogQL-style sugar is in v1 as KetQL (OD-42, §10.7).

Risks
- `ket_canon()` per row costs a dictionary hash lookup (estimate 10–30 ns per row; on 300M rows, ~5 CPU-seconds, which is more than 1 s wall time on 4 vCPU). Mitigation: it is applied only where uniqueness matters, sampling helps, and squash shrinks the dictionary. It is measured in `bench/query_fixtures` Q3 with and without `ket_canon`.
- KetQL is a second SQL front end to maintain alongside CH's own grammar. Mitigation: a documented subset, raw mode as the escape hatch, and golden outputs executed against real CH in CI.

### 10.9 SQL insights, transforms, views and reports (R-20)

**SQL insight** (kind `sql`, same `insights.*` Ops, `ins_` ids and cache as the other kinds):

```jsonc
{
  "kind": "sql",
  "dialect": "ketql",                        // | "clickhouse" (raw, §10.7)
  "query": "SELECT toStartOfDay(timestamp) AS day, count() AS orders FROM events WHERE event = 'purchase' AND timestamp >= {date_from} GROUP BY day",
  "params": {"plan": {"type": "String", "default": "pro", "options_query": "SELECT DISTINCT user.properties.plan FROM events LIMIT 50"}},
  "viz": {"type": "line", "x": "day", "y": ["orders"], "breakdown": null},   // UiBlock chart fields (07 §5.11)
  "transform": {"name": "cohortCurve"}       // optional: hook insights.transform:<name> of the env (03 §6.2)
}
```

It runs through `sql.query` as the env's CH user (`ket_sql_<env>`, `readonly=2`, row policies or the per-env DEFINER views, §10.7.4), so isolation never depends on the agent or the translator. Dashboard variables (`{date_from}`, `{date_to}`, `{filters}`) and declared `params` bind as CH query parameters, never by string splicing.

**Transform**: hook `insights.transform:<name>` (03 §6.2), sync only, on the **sandbox pool** (`KET_SCRIPTS_SANDBOX_PROCS`), so a heavy dashboard cannot slow production hooks. Input `{columns, rows (columnar), meta, params}` ≤ 100k rows / 16 MB; output `{columns, rows}` ≤ 50k rows / 8 MB, or `{blocks}` from the closed UiBlock catalog (`chart`, `table`, `stat`, `markdown`, 07 §5.11) whose `resultRef`s point at the transform output, so values stay server-held. A script whose manifest has only `insights.transform:*` hooks and no capabilities is a **transform script**: anyone with `insights:write` deploys it with `insights.transforms.deploy` (audited, `confirm: :production` for agent/MCP) without `scripts:deploy`; a transform script with any capability is rejected at deploy. Otherwise it is a normal script (versions, logs, replay). Cache key `sha256(sql, params, config_version, transform version_key)`.

Added (Milestone B, #99): an AST insight (trends, funnel, …) may carry `viz` too, an object of dashboard display options (`{"type": "line" | "area" | "bar" | "stacked" | "number" | "table"}`); `Ket.Insights.Saved` stores it, leaves it out of the AST check, and `insights.run` drops it before running.

**Tiles and views**: dashboard tiles gain `type`: `insight` (today), `text` (markdown), `stat`, `view` (an SQL insight whose transform returns `blocks`: a script-defined layout of charts, tables and stats). Dashboard-level variables apply to every tile. Arbitrary HTML/JS components are not rendered in the dashboard origin (it holds the member session); sandboxed iframe components are later.

As built (Milestone F, OXU-325): `Ket.Insights.Dashboards` (`dashboards`, `dsh_` ids, project level) stores a name, description, ordered `tiles` (≤ 50; `id`, `type`, `insight_id`, `text` ≤ 10 000 chars, `title`, `w` 1–12 twelfths, `h` 1–8 rows, `viz`) and `variables` (`range`, `date_from`, `date_to`, `interval`, `filters`, `params`). Ops: `dashboards.list` (paged), `get`, `create`, `update`, `delete`, `add_tile` (optional `index`; ids generated when absent), `remove_tile`, `layout_update` (order and sizes of the existing tiles), `variables_update`. Tiles referencing another project's insight are rejected; a tile whose insight was deleted stays and shows "Missing insight". Until transforms run, a `view` tile shows its SQL insight's untransformed result. Edits of one dashboard serialise (row lock on Postgres, the write transaction on SQLite); `dashboards.update` takes an optional `expected_updated_at` and fails with `conflict` when the dashboard changed since (the dashboard page sends it with text-tile edits). A tile `viz` is at most 4 KB of JSON.

Added (Milestone F, owner item 3n, #363): dashboards, insights, flags, experiments and event definitions carry an optional `icon` (`Ket.Types.Icon`, a JSON column): `{"type": "emoji", "value": <one emoji>}`, `{"type": "icon", "value": <Lucide name>, "color"?: brand | chart-1..10 | success | warning | destructive | info}` or `{"type": "image", "value": "<sha256>.<png|svg|webp>"}`. It is set through the existing Ops: `dashboards.create`/`update`, `insights.create`/`update`, `events.update_definition`, `flags.update_definition` and `experiments.update` (for these two display only: no flag revision or env version, and any experiment status); `icon: null` removes it, and every get/list Op returns it (also `shares.view`'s target). An image arrives as `{"type": "image", "data": <base64>}`: PNG or WebP by magic bytes, or an SVG rebuilt from an allowlist of shape elements and attributes (`Ket.Icons.Svg`: no scripts, handlers, foreign content, external references or DOCTYPE), at most 256 KB, stored content-addressed in `Ket.Storage` at `icons/<sha256>.<ext>` (`Ket.Icons`) and served by `KetWeb.Icons` at `GET /api/v1/icons/<sha256>.<ext>` without a session (the 256-bit name is the credential), cached immutable, with a sandboxing CSP. The dashboard draws emoji with Twemoji SVGs vendored in `apps/web/public/emoji` (jdecked/twemoji v17.0.3, CC-BY 4.0, see NOTICE) and the picker's data from emojibase-data 17.0.0 (`apps/web/scripts/vendor-emoji.mjs`), so no CDN is called; both sets and the Lucide set are lazy chunks.

**Reports** (`Ket.Insights.Reports`, Oban cron in the project timezone, R-12 windows): a scheduled snapshot of a dashboard or a list of insights.

```sql
CREATE TABLE reports (                        -- rpt_
  id uuid PRIMARY KEY, project_id uuid NOT NULL REFERENCES projects(id), env_id uuid NOT NULL REFERENCES environments(id),
  name text NOT NULL, source jsonb NOT NULL,  -- {"dashboard":"dsh_.."} | {"insights":["ins_.."]}
  schedule jsonb NOT NULL,                    -- {"cron":"0 8 * * 1","timezone":"Europe/Rome"}
  params jsonb NOT NULL DEFAULT '{}',         -- frozen variable values / relative date range
  delivery jsonb NOT NULL,                    -- [{"kind":"email","to":["mem_.."]}, {"kind":"slack","secret":"opsSlack"}, {"kind":"webhook","whk":"whk_.."}]
  narrative boolean NOT NULL DEFAULT false,   -- AI summary (agent fast mode); numbers checked by the 07 §8.3 validator
  enabled boolean NOT NULL DEFAULT true, created_by text NOT NULL,
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6));

CREATE TABLE report_runs (
  id uuid PRIMARY KEY, report_id uuid NOT NULL REFERENCES reports(id), ran_at timestamp(6) NOT NULL,
  status text NOT NULL CHECK (status IN ('running','delivered','failed')),
  results_ref text,                           -- Ket.Storage kind 'report-runs': frozen result of every tile
  narrative text, error jsonb);
```

A run freezes every tile's result (viewable at `/reports/$reportId/runs/$runId`, shareable through public links, 08 §2.14) and delivers a markdown/HTML summary (stat tiles and tables inline, charts as a link to the frozen run) through the `Ket.Alerts` channels. Chart images in reports are later (they need a server renderer). Prompt → insight authoring is 07 §5.10. Ops in §15; budgets Q15, Q16.

As built (Milestone F, #157): `Ket.Insights.Reports` / `Ket.Insights.ReportRun` (`rpr_` ids) store reports and runs; `Ket.Ops.Reports.Runner` runs them inside the Op layer so every tile goes through `insights.query` / `insights.run` as a system actor of the report. Added columns: reports `description`, `next_run_at`, `last_run_at`; runs `env_id`, `trigger` (`schedule` | `manual`), `finished_at`, `window_from`/`window_to`, `summary`, `narrative_status` (`validated`, `fallback`, `unavailable`), `deliveries` (per-channel outcome, no secrets or URLs), `share_token_hash`/`share_expires_at`. `params` takes `range` (1h..90d ending at the run) or `window` (`day | week | month | year`: the previous complete calendar one in the project timezone, ISO weeks, R-12), plus `interval`, `filters`, SQL `params`, over the source dashboard's variables. A per-minute tick (`Ket.Ops.Reports.Jobs.Tick`) claims due reports with a conditional update (one run per occurrence, late occurrences not caught up) and queues `Jobs.Run` on `rollups`. AST tiles get the window as absolute bounds and trends `compare: previous_period`; SQL tiles get it as `{date_from}`/`{date_to}`. Delivery entries: `{"kind":"email","to":[mem_ id or address]}`, `{"kind":"slack","secret","channel"?}` (an incoming-webhook URL, or a bot token with a channel), `{"kind":"webhook","whk":"whk_…"}` (env endpoint first, then org; signed with its `whsec_`) or `{"kind":"webhook","url_secret","signing_secret"?}`; the webhook JSON is `{type: "report.run", report, run, narrative, facts, tiles, url}`. The narrative uses the reserved alias `ket.agent.fast` through `Ket.AI.Internal` (`purpose: report_narrative`); `Ket.Insights.Narrative` builds the fact sheet and the number validator (rounding to the token's precision, `k`/`M`/`B`, `%`, dates and times ignored, numbers in labels and the window allowed). Public link: `report_runs.share` (token shown once, 1–365 d, default 30) and the public `report_runs.view` at `GET /api/v1/environments/:env_id/shared/report-runs/:token`, served by `KetWeb.OpsRouter` without credentials and rate limited per client IP (the default API rate, not the 60/120 per minute of 08 §2.14); the SPA page is `/s/report/$envId/$token`. shortcut: until share links (#105) land, report runs carry their own token instead of a `share_links` row, and PII-tagged breakdown values are frozen unmasked; fold into `shares.*` with #105.

Added (R-33, 15 §5–§6): tile types `query` (an inline spec, used by Ket's default layouts) and `widget` (the closed widget catalog), dashboard columns `view_key`, `owner_id`, `base_version`, `sidebar` (the area views, personal variants, private dashboards and shared pins), Ops `dashboards.run` (batched tile runs), `dashboards.views`, `dashboards.view`, `dashboards.view_save`, `dashboards.view_reset`, `dashboards.widgets` and `dashboards.export`. Report runs get chart images and PDF/XLSX/CSV attachments rendered from their frozen results (this replaces "chart images in reports are later" above), and frozen results are masked unless the creator and every recipient hold `pii:read`.

Failure modes: transform error or timeout → the tile shows the untransformed table plus the error; a runaway transform kills only a sandbox process; the env CH semaphore (4) queues report runs in the `rollups` queue while dashboard reads keep priority.

As built (Milestone A): saved insights (`insights` table, `insights.create/update/delete/get/list`, and `insights.run` to run one in an env; a SQL insight also needs `sql:read`). A KetQL SQL insight with `view_name` is a saved SQL view: KetQL queries of the project that name it get it (and the views it names, ≤ 3 levels) as a leading CTE, translated with the query and run as the same env user, so it adds no access path. `transform` and `viz` are stored; transforms, view tiles, dashboards and reports wait for script deploys (#52) and `Ket.Storage`.

---

## 11. Request computed data: read API (`Ket.Computed`)

### 11.1 Model

- **Computed definition** (`cmp_`, project level): `key`, `scope` (`global` | `user`), `visibility` (`secret` | `public_verified` | `public`), `ttl_seconds`, `value_schema` (JSON Schema, optional), `description`, `webhook` (emit `computed.updated`, §11.3).
- **Computed value** (env level): written by scripts (`computed.set` bridge op), jobs, or the app API (`computed.set` Op with a `ket_sk_` key, R-3). Read by apps through `/c/v1` or the same Ops.

```sql
CREATE TABLE computed_definitions (
  id           uuid PRIMARY KEY,
  project_id   uuid NOT NULL REFERENCES projects(id),
  key          text NOT NULL,
  scope        text NOT NULL CHECK (scope IN ('global','user')),
  visibility   text NOT NULL CHECK (visibility IN ('secret','public_verified','public')),
  ttl_seconds  integer,
  value_schema jsonb,
  description  text,
  webhook      boolean NOT NULL DEFAULT false, -- emit computed.updated to outbound webhooks
  inserted_at  timestamp(6) NOT NULL,
  updated_at   timestamp(6) NOT NULL,
  deleted_at   timestamp(6),
  UNIQUE (project_id, key)
);

CREATE TABLE computed_values (
  env_id        uuid NOT NULL REFERENCES environments(id),
  definition_id uuid NOT NULL REFERENCES computed_definitions(id),
  subject       text NOT NULL DEFAULT '',     -- '' for global; canonical usr_ (16-byte hex) for user scope
  value         jsonb NOT NULL,               -- ≤ 64 KiB
  version       bigint NOT NULL,
  computed_by   text NOT NULL,                -- scv_/job_/mem_/key_
  expires_at    timestamp(6),
  updated_at    timestamp(6) NOT NULL,
  PRIMARY KEY (env_id, definition_id, subject)
);
```

### 11.2 Endpoints (edge `/c/v1`)

| Method & path | Auth | Returns |
|---|---|---|
| `GET /c/v1/values/{key}` | pk (public), sk | `{"key","value","version","updated_at","expires_at"}` |
| `GET /c/v1/users/{app_user_id}/values?keys=a,b` | sk; pk for `public`; pk + `ket-user-token` for `public_verified` | `{"values": {"a": {...}, "b": null}}` |
| `POST /c/v1/values:batch_get` | same | `{"items":[{"key","user","value",...}]}` (≤ 100 items) |
| `GET /c/v1/users/{app_user_id}/kv?keys=…` | sk; pk only for KV namespaces with `public` visibility; pk + `ket-user-token` for `public_verified` | user KV read (e.g. `?keys=suggestedDiscount`). This is the **only** KV read route. Reserved `$…` keys are never returned (flags/offers have their own endpoints) |
| `PUT /c/v1/users/{app_user_id}/kv/{key}` | sk | user KV write (`If-Match: <version>` for CAS). Keys starting with `$` → `400 invalid_input:reserved_key` |
| `GET /c/v1/compute/{key}?…params` (v1) | sk; pk for `public`; pk + `ket-user-token` for `public_verified` | read-through computed value via `computed.compute:<key>` hook (03 §6.2) |
| `ANY /c/v1/fn/{script}/{path…}` (v1) | per route declaration: `sk`, `pk`, or `pk_verified` (default `sk`) | script HTTP route `http.route:<M> <path>` (03 §6.2) |

- Identity verification **[added, v1; `require_verified_identity` on by default, OD-19]**: the Ket user token of 01 §4.7 (`ket-user-token` header, HS256, minted by the customer backend). Without it, `public_verified` values and KV namespaces return `403 identity_unverified` with pk. Contract tests `test/edge/c_v1_auth_matrix_test.exs` cover every route × {pk, pk+token, pk+bad token, sk}.
- `ETag: "<version>"`, `If-None-Match` → 304. `Cache-Control: private, max-age=min(ttl, 60)`.
- Read path: global values are held per node in ETS (`:ket_cmp_global`, `{env_id, key}`), loaded at first read and invalidated by PubSub `cmp:<env_id>` on write. User-scoped values are held in the `Ket.Shard` owner (same partitioning as KV), with misses read from the app DB (indexed PK).
- Budgets: hit p99 3 ms, miss p99 15 ms (§16). No app-DB call on a hit (01 D6).
- SDK: `ket.computed.get(key, {user?})`, with a client-side cache by ETag, and `ket.computed.subscribe(keys, cb, {user?})` (§11.3).
- The `/c/v1` routes are the low-latency public face of Ops that also exist on `/api/v1` (`computed.get`, `users.kv_get`, `users.kv_set`; §15). Both share one implementation.

### 11.3 Change delivery (OD-43)

All four paths are v1. They carry the same payload: `{"key", "user" (app_user_id or null), "value", "version", "updated_at", "expires_at"}`.

| Path | Route | Auth | Use |
|---|---|---|---|
| SSE | `GET /c/v1/stream?keys=a,b[&user=<app_user_id>]`, `Accept: text/event-stream` | same matrix as the value reads (§11.2) | browsers and server SDKs |
| WebSocket | `GET /c/v1/socket` (upgrade). Client frames `{"op":"auth","key":"ket_pk_…","token":"…"}`, `{"op":"sub","keys":[…],"user":"…"}`, `{"op":"unsub",…}`; server frames `{"op":"value",…}`, `{"op":"error",…}` | `auth` must be the first frame (no secrets in the URL) | mobile SDKs, many subscriptions on one connection |
| ETag polling | the existing reads with `If-None-Match` | §11.2 | anything else; SDK fallback |
| Outbound webhook | event type `computed.updated` through the org-level outbound webhooks (OD-84, delivery and signing owned by 08) | webhook signature | backends; only for definitions with `webhook = true` |

- Fan-out: `Ket.Computed.put/5` already broadcasts the invalidation on `cmp:<env_id>`. Push adds a per-node `Ket.Computed.Subscriptions` process that joins the `:pg` group `{:cmp_sub, env_id}` while it has at least one local subscriber for that env. A writer sends `{key, subject, version}` only to the members of that group, so nodes without subscribers see no traffic. The subscription process reads the value through the normal read path (ETS or shard owner), so the payload is never sent across nodes twice.
- Ordering and gaps: each message carries `version` (the SSE `id:`). On connect or reconnect (`Last-Event-ID` for SSE, a fresh `sub` for WebSocket) the server first sends the current value of every subscribed key, so a client never needs replay history. Updates to one key are coalesced to at most one push per 250 ms; the latest version wins.
- Webhooks: a `computed.updated` event is emitted at most once per second per `(env, key, subject)`, latest version wins. The value is included when it is ≤ 16 KiB; otherwise the receiver fetches it with the secret-key read.
- Limits (end users are untrusted, R-1): ≤ 100 `(key, user)` pairs per connection; a pk connection may subscribe only to its own token's `sub` for user-scoped keys; ≤ 20 connections per IP per pk key; an env cap `computed_stream_max` (default 50,000). Heartbeat every 25 s (SSE comment or WebSocket ping), idle cutoff 90 s without a pong. A `ket-user-token` that expires closes the user-scoped subscriptions with `{"op":"error","code":"token_expired"}` until a new `auth`.
- Browser SDK: SSE over `fetch` with a streamed body (not `EventSource`, which cannot set headers), so the token stays out of URLs and logs. It falls back to ETag polling every 60 s when streaming is unavailable.
- Budgets: write → push delivered p99 ≤ 500 ms; 20k concurrent subscriber connections per edge node within ~600 MB (C3, §16).

Open questions: none. Answered: push via SSE and WebSocket, ETag polling and outbound webhooks, all v1 (OD-43).

Risks
- Public values leak across users if a customer marks user-scoped data `public` by mistake. Mitigation: the dashboard warns, and user-scoped values default to `secret`.

---

## 12. Export, warehouse sync, import

### 12.1 Batch exports **[added, v1]** (`Ket.Pipelines`, executed in CH)

| Destination | Mechanism | Format |
|---|---|---|
| S3 / R2 / GCS (S3 interop) / Azure Blob | `INSERT INTO FUNCTION s3(url, key, secret, 'Parquet') SELECT …` (or `azureBlobStorage`) on `Ket.CH.Batch` | Parquet (zstd) |
| BigQuery | Parquet to GCS → BigQuery load job via REST (`Ket.Pipelines.Dest.BigQuery`, service-account JSON in `Ket.Vault`) | Parquet |
| Snowflake (later) | Parquet to a stage → `COPY INTO` via the SQL API | Parquet |
| Postgres (later) | chunked `COPY` via a connector | CSV binary |

- Tables: `events` (with `ket_canon(user_id) AS user_id`, raw `distinct_id`, and `properties` as a JSON string), `users` (merged snapshot), `user_properties_latest`, `sessions`, `feedback`, `ai_requests`, `crash_occurrences`.
- Incremental by `received_at` watermark (`idx_received` minmax), with a lateness of 10 min. Runs hourly or daily. The file path is `<prefix>/<table>/dt=YYYY-MM-DD/hour=HH/<run_id>-<n>.parquet` plus a `_manifest.json` (row counts, min/max `received_at`, schema hash).
- Runs are idempotent (`run_id` is deterministic from `(export_id, window)`), so a rerun overwrites the same files. Duplicate rows (retries not yet merged) are possible, and every row carries `uuid` for downstream dedup (documented).
- Backfill: the same job with a historical window and a lower priority queue (`exports: 2`).
- Credentials never pass through job args; the job carries the destination id (`whk_`/`exr_`).
- **[added, completeness pass]** Also built: kinds `gcs` (S3 interop with HMAC keys), `azure` (`azureBlobStorage`, account name + key) and `http` (`url()` POST, optional Basic credentials sent as an `Authorization` header); formats `parquet` / `csv` (`CSVWithNames`) / `jsonl` (`JSONEachRow`) with `none` / `gzip` / `zstd`; per-table `columns` and row `filters` (`eq neq in not_in gt gte lt lte contains`), checked against the columns ClickHouse reports for the export SELECT, values always bound; a `path_template` (`{table} {date} {year} {month} {day} {hour} {env_id} {interval}`); `group_properties_latest`, `flag_exposures` and `heatmap_points` (watermark `ts`) as tables. Ops `export_destinations.pause|resume|test` (the probe writes `_ket_probe/<random>.json` through ClickHouse and Ket deletes it with SigV4 / Azure Shared Key) and `exports.backfill` (at most 1000 windows, never past the cursor). Cancel kills the run's statements (`KILL QUERY` on the `<run_id>-` query id prefix). Each finished attempt emits `[:ket, :exports, :run, :finish]`, and a succeeded or failed run sends the webhook events `export.succeeded` / `export.failed`.
- **As built (Milestone B, review fixes)**: a path template must hold `{table}` when more than one table is exported, the window's date (`{date}` or `{year}`/`{month}`/`{day}`) and `{hour}` for hourly destinations. In cluster mode `events` is read through `events_dist` and the other tables through `cluster()`. A run's statements share a 110 min budget (inside the 2 h job timeout); a run left `running` by a lost attempt has its statements killed on the next attempt and can be retried. Changing `interval` needs the cursor on the new interval's boundary once runs exist; backfill skips windows overlapping runs of another interval. Statements go as multipart POSTs so credentials never sit in the request URI. Known gap: rows reaching ClickHouse more than 10 min after their window (WAL backlog, offline SDK batches for aggregate tables, which use event time) are not exported until the window is re-run (`exports.backfill` with `rerun`); no ingest watermark gates windows yet.

### 12.2 Ad-hoc export **[added, v1]**

Any insight or SQL result → CSV/Parquet via `exports.create` (Op) → `INSERT INTO FUNCTION s3(…)` when `Ket.Storage` is S3, else streamed `FORMAT CSVWithNames` to an FS object. Then `presign_get` (24 h) and a notification. Limit: 10M rows per export (instance setting).

**[added, completeness pass]** Built on the FS `Ket.Storage` backend (the S3 backend is not built yet): a SQL source streams CSVWithNames, JSONEachRow or Parquet from ClickHouse into the object, run as the per-env export user `ket_sqlx_<env>` (same views as the SQL editor user, profile `ket_sql_export`: 10M rows, 30 min); an insight source writes its result as CSV (series results) or JSON. Ops `exports.create`, `exports.get_adhoc`, `exports.list_adhoc`, `exports.cancel_adhoc`, `exports.download` (a fresh 24 h link). Links are `<KET_PUBLIC_URL>/api/v1/objects/<token>` (HMAC under `KET_SECRET_KEY_BASE`, served by the `api` role); files are kept 7 days (`Ket.Pipelines.Jobs.Expire`, hourly). The notification is the webhook event `export.succeeded` / `export.failed` with `object.kind = "adhoc"` and the link.

**[added, R-33]** Insight, dashboard and report-run files (CSV, XLSX, PNG, PDF) are `insights.export` / `dashboards.export` (15 §6): sync below 100 000 rows, otherwise rows of this ad-hoc store (source `insight_file` / `dashboard_file`) with the same 7-day files, links and webhook events.

### 12.3 Import **[added, later]**

R-42: warehouse, database, file and SaaS sources as synced tables are 23 Part D (milestone L); event imports from analytics tools are 12 §9.

`Ket.Pipelines.Jobs.Import{PostHog,Mixpanel,Amplitude,Segment}` reads vendor export files (S3/upload) → normalizes to the §2.1 logical event → `/i/v1/import` semantics internally (`Ket.Ingest.ingest_internal/3`: WAL path, no hooks, explicit uuids from the vendor ids for dedup, so reruns are safe).

Open questions: none. Decided here: there is no streaming CDC-style export (Kafka/Kinesis) in v1 (**changed by R-42**: milestone L adds real-time destinations read from the WAL, including Kafka, Kinesis, Pub/Sub and SQS, and warehouse kinds Snowflake, Redshift, Databricks, Postgres and ClickHouse for batch exports; 23 Part C). Realtime needs are covered by the org-level outbound webhooks (OD-84), the computed-data streams (§11.3) and `events.tail`.

Risks
- Exports running on CH compete with interactive queries. Mitigation: the `Ket.CH.Batch` pool with lower `max_threads`, a concurrency of 2, and scheduling off-peak by default.

---

## 13. Data governance and ingestion warnings

- `ingest_warnings` (§7.6) is aggregated at the edge per `(env, code, event)` per 10 s with one sample payload (truncated to 2 KiB, PII-hashed). Codes: `name_too_long, missing_distinct_id, future_timestamp, too_old, value_truncated, too_many_properties, depth_exceeded, identify_conflict, invalid_session_id, unknown_builtin, blocked_event, pii_hashed, bot_dropped, unknown_registry_value`. UI and Op: `ingest.list_warnings`.
- Event and property definitions: `Ket.Events.Jobs.Discover` runs hourly and reads new event names from `event_hourly` and property paths/types via `distinctJSONPathsAndTypes(properties)` per event over the last hour **[verify function name]**. It upserts `event_definitions` (project_id, name, first_seen, last_seen, volume_30d, description, tags, verified, hidden) and `property_definitions` (project_id, key, inferred type, pii tag, description). These feed the AST editor autocomplete, the MCP resource `ket://env/<env_id>/schema`, and the agent.
- Edge enforcement: the env snapshot carries `blocked_events` (a set), `pii_props` (key → `hash|drop`), and optionally `strict_schema` (unknown events → stored but flagged `$unverified=true`).
- Built: the settings are `environments.settings` keys (`blocked_events`, `event_allowlist`, `property_allowlist`, `pii_props`, `strict_schema`, with `store_ip`, `bot_policy` and `key_settings`), set with `ingest.update_settings` (`events:write`) and read with `ingest.get_settings`. An event allowlist drops every other name (`blocked_event`); a property allowlist removes other keys except `$` ones (SDK context). The effective PII map is the project's `pii`-tagged property definitions overlaid by the env's `pii_props`; hashing is `HMAC-SHA256(key, value)` hex with `key = HMAC-SHA256(secret_key_base, "ket:pii:v1" ‖ env uuid)`, derived on every node and stored nowhere (rotating the secret changes later hashes). "Unknown" under `strict_schema` means neither a `verified` definition nor a built-in. Each change bumps `config_version` and broadcasts `cfg:<env_id>`; every edge node drops its cached snapshot on any `{:cfg_changed, _, _}` of that env (10 s TTL as backstop). Warning samples and tail rows are of the governed event.
- As built (Milestone B review fixes): built-in `$` names pass an event allowlist (identity, `$flag_exposure` and the other built-ins keep working; `blocked_events` still drops them). The PII map also applies to the promoted columns (`$current_url`, `$referrer`, `utm_*`, ...); a governed `$current_url` yields no `host`, `pathname`, UTM or click-id values. When the app DB fails the edge keeps the last loaded snapshot (retried every 2 s, one reloading process per env); with none it answers `unavailable` instead of ingesting ungoverned. Per env at most 1,000 warning keys per window; later ones count under `event = "*"`.
- Built: definitions are keyed by name (`event_definitions` PK `(project_id, name)`, `property_definitions` `(project_id, key)`, at most 10,000 each per project). `events.update_definition` / `events.update_property` create a missing one, so a schema can be declared before the first event. Discovery sums envs per project; the property pass reads ≤ 100,000 rows of the last hour per run; types map to `string number boolean datetime array object mixed`. Extra Ops: `events.get_definition` (with the built-in's expected and required properties), `events.list_properties`, `events.update_property` (`pii: hash | drop | none`, `confirm: :production` for agents), `events.volume` (counts and approximate users per name per hour/day/total from `event_hourly`) and `events.capture` (the app API's event append through `Ket.Ingest.ingest_internal/3`; `historical: true` = `/i/v1/import` semantics, the bulk backfill helper).
- Built: warning codes beyond the list: `old_timestamp` (older than 7 days, within retention, not on `/import`), `missing_builtin_property`, `invalid_device_id`; `identify_conflict` is counted from `Ket.Users.Identity` results. The plan's `value_truncated` / `too_many_properties` are filter aliases of the stored SDK-facing `string_truncated` / `properties_truncated`. Each warning row carries the event's `lib`, and the key is `(env, code, event, lib)`.
- **R-42 (23 §4.2):** governance is the locked `system` step "Governance" of the env's transformation pipeline; the settings keys above stay the store, and `bot_policy` becomes the config of the `bot_filter` template step.
- There are no event quotas (R-1). Abuse through public keys is bounded by the per-key and per-IP rate limits (§6.3); volume per env is shown from `event_hourly`.

Open questions — none.
Risks — Discovery queries over JSON paths on big envs. Mitigation: run them per hour window with sampling.

---

## 14. SDK plan

### 14.1 Matrix

| SDK | Package | Tier | Transport / codec | Offline queue | Flags | Crash capture | AI helper | Autocapture |
|---|---|---|---|---|---|---|---|---|
| Browser JS | `@ket/js` (entry `@ket/js`) | v1 | KPK + deflate-raw (`CompressionStream`), keepalive/beacon | IndexedDB → localStorage → memory | remote eval + bootstrap, cache, `cfg_version` refresh | `onerror`, `unhandledrejection`, stack parse (crash plan) | `trackInteraction`, `ket.ai.headers()` | pageview/pageleave, clicks/forms/rage, heatmaps, vitals |
| Node / Bun / Deno / Workers | `@ket/js/node`, `@ket/js/edge` | v1 | KPK + zstd (Node `zlib` zstd **[verify Node version ≥ 22.15]**; Workers/Deno: deflate-raw via `CompressionStream`) | memory (+ optional file) | **local eval** (rules download + SSE/poll), remote fallback | `uncaughtException`, `unhandledRejection` | OpenAI/Anthropic client config helper | — |
| React | `@ket/react` | v1 | via `@ket/js` | — | `useFlag`, `useFlagPayload`, `<KetFeature>` | `<KetErrorBoundary>` | `<KetAIMessage>` (v1) | — |
| Next.js | `@ket/next` | v1 | via `@ket/js` | — | server-side bootstrap (RSC), middleware eval with local rules | route handler wrapper | server helper | — |
| Python | `ket` (PyPI) | v1 | KPK + zstd (`compression.zstd`, stdlib in 3.14; `zstandard` on older versions) | memory + background thread | local eval | `sys.excepthook`, framework middlewares (Django/FastAPI) | `ket.ai.openai_client()` | — |
| Go | `ket.dev/go` **[module path TBD]** | v1 | KPK + zstd (`klauspost/compress/zstd`) | memory | local eval | `recover` middleware | `ai.Config()` | — |
| Elixir **[added]** | `ket_sdk` (Hex; name per 01 `ket_<name>`) | v1 | KPK + zstd (OTP `zstd`) | memory, `GenServer` batcher | local eval | `Logger` handler | Req plugin | — |
| Android (Kotlin) | `dev.ket:ket-android` | v1, **first native SDK** (OD-11) | KPK + deflate (`java.util.zip.Deflater(nowrap)`) | SQLite (Room-free, raw) | remote eval + cached | `UncaughtExceptionHandler`; NDK later | `trackInteraction` | activities (opt-in), lifecycle |
| iOS (Swift) | `KetSDK` (SPM) | v1, after Android (OD-11) | KPK + deflate (`Compression` framework zlib) | SQLite (system lib) | remote eval + cached, offline defaults | signal/Mach exception handler (crash plan picks KSCrash or PLCrashReporter **[verify licenses are AGPL-3.0-compatible, R-6]**) | `trackInteraction` | screens (opt-in), lifecycle |
| React Native | `@ket/react-native` | later | JS encoder + native deflate module | AsyncStorage/MMKV | remote eval | JS + native bridge to iOS/Android SDKs | ✓ | screens via navigation integration |
| Flutter | `ket_flutter` | later | Dart encoder + `dart:io` zlib | sqflite | remote eval | `FlutterError.onError`, `PlatformDispatcher.onError` | ✓ | navigator observer |
| Rust | `ket` (crates.io) | later | KPK + zstd (`zstd` crate) | memory | local eval | panic hook | ✓ | — |
| Unity, .NET, Java, PHP, Ruby | community tier | later | JSON + gzip allowed (KPK optional) | memory | remote eval | basic | — | — |

Replay, web scripts and early access (R-43, 24): `@ket/js` gains the lazy replay recorder (`@ket/js/replay`, rrweb) with network and console capture, the web scripts loader and the early access APIs; Android gains replay in `ket-android`; iOS, Flutter and React Native get standalone `KetReplay`, `ket_replay` and `@ket/react-native-replay` packages next to the tracing ones until their SDKs land; every v1 SDK (JS browser, Node and edge, React, Next.js, Python, Go, Elixir, Android) gains the early access APIs (24 §18), and iOS, React Native and Flutter get them with their SDK rows.

Tracing (R-40, 21 §6): every SDK gains zero-config tracing switched on per env through `GET /f/v1/bootstrap` (browser lazy chunk; Android in `ket-android`; standalone `KetTracing`, `ket_tracing` and `@ket/react-native-tracing` packages until the iOS, Flutter and React Native SDKs land) plus one-call OpenTelemetry inits for Node, Python, Go, .NET, Ruby, PHP, Java and Elixir; Ket SDK calls carry `traceparent`, and events tracked inside a span carry `$trace_id` and `$span_id`. 01 lists the Python/Go/Swift/Kotlin SDKs as v1 and Flutter/RN as later. This table keeps those tiers, orders the native SDKs Android first, then iOS (OD-11), and adds Elixir v1 (Ket dogfoods its own events with it, and §4.14's property test uses its encoder) and Rust later. Until a native SDK ships, mobile crashes reach Ket through Sentry SDK compatibility (06, OD-11).

**Node / edge server client, as built [added].** Up to 4 batch requests in flight (`maxInFlight`; a backoff holds all of them). After a JSON or codec-0 fallback it asks `GET /i/v1/capabilities` once a day and goes back when Ket lists KPK v1 / a codec. The optional file queue (`queuePath`, Node) rewrites a JSON snapshot `{v: 1, events, frames: [{id, created, events, stats}]}` (temp file + rename, at most every 250 ms and at shutdown); frames are rebuilt with the same `batch_id` on load and queued events carry explicit uuids. Backends that proxy end-user events pass `ip` / `userAgent`, sent as the context keys `$ip` (§3.4, sk only) and `$user_agent`. Request scopes (`withContext`, `AsyncLocalStorage` on Node) give events, crashes and AI headers their defaults; Express/Fastify/Hono middlewares set them from the request (proxy headers trusted unless `trustProxy: false`). Node flushes on `beforeExit`; `handleSignals()` drains on SIGTERM/SIGINT, then re-raises the signal. `@ket/next` keeps the anonymous id in a `ket_aid` cookie set by its middleware helper, so the SSR bootstrap and the browser share one unit.

### 14.2 SDK contract (`packages/wire/SDK_SPEC.md`), summary

- API (camelCase in JS; idiomatic elsewhere): `init(key, {host, …})` (`host` is required in every SDK, OD-75), `track`, `identify`, `alias`, `group`, `page`/`screen`, `setUserProperties`, `register`/`unregister` (super properties), `reset`, `optIn`/`optOut`/`hasOptedOut`, `flush`, `shutdown`, `flags.*`, `computed.get`, `computed.subscribe`, `feedback.submit` (feedback plan), `ai.trackInteraction`, `captureException` (crash plan), `debug(true)`.
- `beforeSend(event) => event | null` hook for redaction. Property sanitizers run before persist.
- Client-side limits are validated with the same table as §2.2, so bad events never reach the network.
- The queue and retry rules of §4.13 are mandatory. Timers are paused while offline (browser `navigator.onLine`, mobile reachability).
- No SDK makes more than 1 in-flight ingest request per instance (ordering plus battery), except server SDKs (≤ 4).
- Conformance: every SDK runs `packages/wire/vectors` in CI: it encodes the JSON vectors and byte-compares to `.kpk` (codec 0), and decodes `.kpk` (where the SDK has a decoder, test-only). It also runs a shared behavioral suite against a mock edge (`bench/mock-edge`): retry on 503, split on 413, stop on 401, `Retry-After`, dedup across retries (byte-identical body), and offline persistence across restart.

### 14.3 Browser SDK shape (`.d.ts` excerpt, `packages/sdk-js/src/index.d.ts`)

```ts nocheck SDK types, not script API (refs undeclared KetEvent, KetFlagsClient)
export interface KetOptions {
  host: string;                     // required: there is no default Ket domain (OD-75); one host serves /i, /c, /ai (OD-86)
  persistence?: "indexeddb" | "localStorage" | "memory" | "none";
  cookieless?: boolean;
  consent?: "auto" | "granted" | "pending" | "denied";   // default "auto": by region, EEA starts pending (OD-20, OD-21; 06 §5.3)
  respectGpc?: boolean;
  autocapture?: boolean | { pageviews?: boolean; clicks?: boolean; forms?: boolean; rageClicks?: boolean; heatmaps?: boolean; webVitals?: boolean };
  sessionIdleMinutes?: number;      // 30
  flushAt?: number;                 // 20 events
  flushIntervalMs?: number;         // 10_000
  appVersion?: string;
  client?: string;                  // client slug, e.g. "web"
  bootstrap?: { anonymousId?: string; appUserId?: string; flags?: Record<string, FlagValue> };
  beforeSend?: (e: KetEvent) => KetEvent | null;
  wire?: "kpk" | "json";            // default "kpk"
  debug?: boolean;
}
export type Props = Record<string, unknown>;
export type FlagValue = boolean | string | number | null;
export interface Ket {
  track(event: string, properties?: Props, opts?: { uuid?: string; ts?: number; set?: Props; setOnce?: Props }): void;
  identify(appUserId: string, set?: Props, setOnce?: Props): void;
  alias(newId: string, previousId?: string): void;
  group(type: string, key: string, properties?: Props): void;
  page(properties?: Props): void;
  setUserProperties(set?: Props, setOnce?: Props, unset?: string[]): void;
  register(props: Props): void;
  unregister(key: string): void;
  reset(): void;
  optIn(): void; optOut(): void; hasOptedOut(): boolean;
  flush(): Promise<void>;
  readonly anonymousId: string;
  readonly appUserId: string | null;
  readonly sessionId: string;       // "ses_…"
  readonly flags: KetFlagsClient;   // defined in 05 §19
  computed: {
    get<T = unknown>(key: string): Promise<T | null>;
    subscribe<T = unknown>(keys: string[], cb: (key: string, value: T | null, version: number) => void): () => void;   // §11.3; returns unsubscribe
  };
  ai: {
    trackInteraction(i: { conversationId: string; messageId?: string; type: AIInteractionType; dwellMs?: number; charsCopied?: number }): void;
    headers(opts?: { conversationId?: string }): Record<string, string>;   // ket-user-id, ket-session-id, ket-conversation-id, ket-user-token
  };
}
export type AIInteractionType = "view" | "copy" | "regenerate" | "edit_prompt" | "thumbs_up" | "thumbs_down" | "abandon" | "dwell" | "follow_up" | "share";
export function init(key: `ket_pk_${string}`, opts: KetOptions): Ket;
```

Browser SDK additions **[added]**: `setOnce`, `unset`, `registerOnce`, `superProperties`, `groups`/`resetGroups`, `hasOptedIn`, `consent`, `sessionHeaders()` (the `x-ket-session` helper of §3.2), `captureMessage`, `addBreadcrumb`; `sampleRate` (per session from the session uuid; identity events always sent, sampled events carry `$sample_rate`); `computed.get(key, {user})` and `subscribe(keys, cb, {user})` (`user: true` reads the identified user's value); `ai.trackInteraction` maps `thumbs_up`/`thumbs_down` to signal `thumbs` with value `up`/`down` and `edit_prompt` to `edit` (04 §13.2), other types pass as signals. Flags keep evaluating while opted out but log no exposures and persist no cache; `flags.disableWhenOptedOut` turns them off instead (defaults, reason `DISABLED`). User tokens are never persisted with queued batches (the IDENTITY section is added at send); a JSON batch with two identified users is split, since the JSON form carries one `user_token`; the unload beacon is the JSON form as `text/plain`.

### 14.4 Size and resource budgets


| SDK | Budget | Gate |
|---|---|---|
| `@ket/js` core (events, identity, queue, KPK encoder, pageview) | ≤ 16 KB gz (01 P26; raised from 12 KB to 14 KB on 2026-11-22, to 16 KB on 2026-11-24, owner, R-21) | `size-limit` in CI |
| + autocapture (clicks, forms, rage clicks, heatmap points) | ≤ 4 KB gz (lazy chunk) | size-limit |
| + computed subscribe (fetch-streamed SSE) | ≤ 1.25 KB gz (lazy chunk; was 1 KB) | size-limit |
| + flags | ≤ 4 KB gz | size-limit |
| + web vitals | ≤ 2 KB gz | size-limit |
| + crash capture (lazy chunk, 06 §2.1) **[added]** | ≤ 4.5 KB gz (was 4 KB) | size-limit |
| + feedback send (lazy chunk, 06 §3.1) **[added]** | ≤ 2 KB gz (raised from 1.5 KB, owner 2026-11-24, R-21) | size-limit |
| + feedback widget (lazy chunk, 06 §3.1, without the screenshot library) **[added]** | ≤ 14 KB gz | size-limit |
| + surveys (lazy chunk, 06 §3.5: the survey check and the `@ket/ui/survey` renderer) **[added]** | ≤ 10 KB gz (As built, Milestone F, owner item 3h) | size-limit |
| + tracing (lazy chunk, 21 §6.2) **[added, R-40]** | ≤ 6 KB gz; core loader ≤ 0.3 KB gz inside the core budget | size-limit |
| Mobile tracing (21 §6.3) **[added, R-40]** | Android ≤ 60 KB added to the AAR; iOS `KetTracing` ≤ 400 KB arm64 **[verify]**; Flutter and React Native ≤ 50 KB each | CI size report |
| + replay loader (24 §4.1) **[added, R-43]** | ≤ 0.4 KB gz inside the core budget | size-limit |
| + replay recorder (lazy chunk, `@rrweb/record` 2.3.1, 24 §4.1) **[added, R-43]** | ≤ 45 KB gz **[verify]** | size-limit |
| + replay network and console (lazy chunk, 24 §4.4) **[added, R-43]** | ≤ 4 KB gz | size-limit |
| + web vitals attribution (lazy chunk, `web-vitals` 6.2.3, 24 §9.1) **[added, R-43]** | ≤ 5 KB gz **[verify]** | size-limit |
| + web scripts loader (lazy chunk, 24 §12.4) **[added, R-43]** | ≤ 2.5 KB gz | size-limit |
| + early access (lazy chunk, 24 §18) **[added, R-43]** | ≤ 1 KB gz | size-limit |
| Mobile replay (24 §4.5) **[added, R-43]** | Android ≤ 80 KB added to the AAR; iOS `KetReplay` ≤ 250 KB arm64 **[verify]**; Flutter and React Native ≤ 60 KB each | CI size report |
| KPK encoder alone | ≤ 2 KB gz | size-limit |
| Browser encode 50 events | ≤ 1 ms p95 on 4× CPU throttle (Playwright, Moto-G-class profile) | `sdk-js/bench` |
| iOS SDK binary | ≤ 600 KB added to app (arm64) | CI size report |
| Android AAR | ≤ 300 KB, ≤ 3k methods | CI |
| Mobile memory steady state | ≤ 2 MB | XCTest / Android Benchmark |
| Mobile encode 1000 events | ≤ 5 ms on mid-tier device | XCTest `measure`, Jetpack Microbenchmark |
| Server SDK overhead per `track` | ≤ 2 µs enqueue, non-blocking | per-language bench |

### 14.5 Docs deliverables (for the docs plan)

Docs are markdown files in the repo only (R-4): no docs site, no docs domain, latest version only (OD-78). They are served by `llms.txt` and the docs MCP (OD-71). Each SDK gets `docs/sdks/<sdk>/install.md`, `quickstart.md`, `privacy.md`, a migration guide from PostHog/Segment/Mixpanel, and a generated `reference.md` (markdown output of TypeDoc with `typedoc-plugin-markdown`, Dokka GFM, pydoc-markdown and gomarkdoc; for Swift, DocC JSON converted to markdown **[verify tool]**; regenerated in CI and committed). The KPK spec is `packages/wire/SPEC.md` itself, linked from the docs index, and the vectors live next to it in the repo. A "reverse proxy / first-party host" guide (nginx, Caddy, Cloudflare, Vercel rewrites) covers forwarding `/i/v1`, `/c/v1` and `/ai/v1` on one hostname (OD-86), including WebSocket upgrade and SSE buffering settings for `/c/v1/socket` and `/c/v1/stream`.

Open questions: none. Answered: Android is the first native SDK, then iOS (OD-11).

Risks
- `CompressionStream` is missing in old browsers. Then codec 0 is used (KPK raw is still smaller than gzip JSON), so there is no functional risk.
- Crash-handler conflicts on mobile with other SDKs (Sentry, Firebase). Mitigation: chain previous handlers; the crash plan owns this.

---

## 15. Ops registered by this plan (app API, dashboard, MCP, agent and script bridge via `Ket.Ops`)

App API parity (R-3): every Op below is generated from the one Op registry into the `/api/v1` REST API. Members and service accounts call it with their sessions or tokens; the customer's backend calls the same routes with an env `ket_sk_` key, whose env scope must match `:env_id` and whose permissions follow 01 §4.5. The dashboard, MCP, agent and script bridge call the same Ops. Nothing in this plan is script-only or dashboard-only.

| Op | Permission | Scope | HTTP | Notes |
|---|---|---|---|---|
| `insights.query`, `insights.query_result` | `insights:read` | env | `POST /api/v1/environments/:env_id/query`, `GET …/queries/:query_id` | AST in, result out; MCP `insights_query` |
| `insights.create/update/delete/get/list` | `insights:write/read` | project | `/api/v1/projects/:prj/insights` | |
| `dashboards.*` | `insights:write/read` | project | `/api/v1/projects/:prj/dashboards` | |
| `cohorts.create/update/delete/get/list/materialize`, `cohorts.members` | `cohorts:write/read` | project/env | | |
| `sql.query`, `sql.translate` | `sql:read` | env | `POST /api/v1/environments/:env_id/sql` (`dialect: "ketql" \| "clickhouse"`), `POST …/sql/translate` | KetQL or raw (§10.7); `translate` returns the CH SQL without running it |
| `sql.schema` | `sql:read` | env | `GET /api/v1/environments/:env_id/schema` | editor completion |
| `insights.query_cancel` | `insights:read` | env | `DELETE /api/v1/environments/:env_id/queries/:query_id` | §10.5 |
| `insights.cache_stats`, `insights.cache_clear` | `insights:read`, `insights:write` | env | `GET`/`DELETE /api/v1/environments/:env_id/query_cache` | §10.8 |
| `insights.run` | `insights:read` (+ `sql:read` for SQL insights) | env | `POST /api/v1/environments/:env_id/insights/:id/run` | runs a saved insight |
| `sql.query_result`, `sql.query_cancel` | `sql:read` | env | `GET`/`DELETE /api/v1/environments/:env_id/sql/queries/:query_id` | §10.5 |
| `sql.download`, `sql.estimate`, `sql.column_values`, `sql.history` | `sql:read` | env | `POST …/sql/download`, `POST …/sql/estimate`, `GET …/schema/values`, `GET …/sql/history` | §10.7 |
| `cohorts.duplicate`, `cohorts.import_csv`, `cohorts.create_from_insight` | `cohorts:write` | project/env | | §10.6 |
| `cohorts.size_history`, `cohorts.export`, `cohorts.member_of` | `cohorts:read` | env | `GET …/cohorts/:id/size_history`, `GET …/cohorts/:id/export`, `GET …/users/:user_id/cohorts` | §10.6 |
| `insights.transforms.deploy`, `insights.transforms.test` | `insights:write`, `insights:read` | env | `/api/v1/environments/:env_id/transforms…` | transform scripts only (§10.9); test runs on the sandbox pool against a real result |
| `dashboards.variables_update` | `insights:write` | project | | dashboard-level variables (§10.9) |
| `reports.create/update/delete/get/list`, `reports.run_now`, `report_runs.list/get/share/unshare`, `report_runs.view` (public) | `insights:write/read` (`run_now`, `share`, `unshare`: write) | env | `/api/v1/environments/:env_id/reports…` | §10.9; as built `reports.runs.*` became `report_runs.*` (Op names are `<resource>.<verb>`) |
| `events.capture` | `events:write` | env | `/i/v1/*` with `ket_sk_` (§5); built as `POST /api/v1/environments/:env_id/events` (`historical: true` = backfill) | the bridge's `events.trigger` is the same Op (`Ket.Ingest.ingest_internal`) |
| `events.list_definitions`, `events.update_definition` | `events:read/write` | project | | |
| `events.get_definition`, `events.list_properties`, `events.update_property` **[added]** | `events:read/write` | project | `/api/v1/projects/:project_id/{event,property}-definitions…` | §13 |
| `events.volume` **[added]** | `events:read` | env | `GET /api/v1/environments/:env_id/events/volume` | from `event_hourly` |
| `ingest.get_settings`, `ingest.update_settings` **[added]** | `events:read/write` | env | `/api/v1/environments/:env_id/ingest/settings` | §13 governance, `store_ip`, `bot_policy`, `key_settings` |
| `events.tail` | `events:read` | env | `/socket` topic for the dashboard; `GET /api/v1/environments/:env_id/events/tail` (SSE) for keys | live debugger |
| `users.list` / `users.get` / `users.timeline` / `users.event_counts` / `users.devices` / `users.behavior` | `users:read`; without `pii:read`, PII-tagged property values are masked (OD-26) | env | `/api/v1/environments/:env_id/users…` | `source: "linked"` reads the linked env (§8.6) |
| `users.set_properties` | `users:write` | env | | writes a `$set` event via `Ket.Ingest.ingest_internal` |
| `insights.web`, `insights.web_live`, `insights.release_adoption` | `insights:read` | env | `POST /api/v1/environments/:env_id/web`, `GET …/web/live`, `POST …/release_adoption` | web dashboard tiles and realtime (§10.4), release adoption (§3.3) **[added]** |
| `groups.list` / `groups.get` / `groups.users` / `groups.of_user` / `groups.property_definitions` / `groups.list_types` | `users:read` | env | `/api/v1/environments/:env_id/groups…`, `…/group_types…`, `…/users/:user_id/groups` | §7.3 **[added]** |
| `groups.update_type` | `users:write` | project | `PATCH /api/v1/projects/:project_id/group_types/:group_type` | display names; creates an unknown type (§7.3) **[added]** |
| `users.merge`, `users.unmerge` | `users:write`, confirm `:destructive` | env | | §8.2 |
| `users.kv_get/kv_set/kv_delete/kv_list` | `users:read/write` | env | `/api/v1/…/users/:id/kv…`; `/c/v1/users/:id/kv` is the edge fast path | User Store; `kv_set` takes `if_match` (CAS) and `idem` |
| `computed.define/get/set/delete/list` | `computed:read/write` | project/env | `/api/v1/…/computed…`; `/c/v1` is the edge fast path | |
| `computed.subscribe` | `computed:read` | env | `/c/v1/stream`, `/c/v1/socket` (§11.3) | bridge: not exposed (scripts write values, they do not hold streams) |
| `exports.create/get/list/cancel`, `export_destinations.*` | `data:export` | env | | |
| `ingest.list_warnings` | `events:read` | env | | |

As built (Milestone B, #100): `users.list` (`POST …/users/search`: filters of scope `user`/`cohort`, `search`, keyset paging by last seen), `users.get`, `users.timeline`, `users.event_counts` (per event and per day over `days`), `users.devices` and `users.set_properties` (`POST …/users/properties`, a `$set` event through `Ket.Ingest.append_server/3`, by `app_user_id` or `anonymous_id`) read through `Ket.Users.Read` on the `users`, `user_properties`, `user_devices`, `user_event_counts`, `user_id_overrides` and `events` tables; users are canonical (`ket_canon`). `users.behavior` is `behavior.vector_get`. Added: `events.list` (`POST …/events/search`, `events:read`): stored events newest first with event names, any insight filter, a user, a time range (default the last 30 days) and bots, for the dashboard's event explorer. The PII-tagged values of every read are `"[pii]"` without `pii:read`, and PII-tagged `email`/`name` are then not searchable. As built (review fixes): without `pii:read` a `user`/`event` filter on a PII-tagged key is `403 forbidden` (a match would reveal the value); identifiers (`app_user_id`, `distinct_id`) are not tagged properties and stay readable. A user's profile distinct ids and timeline read `events` by `user_id IN` the canonical user's raw ids (itself plus its merged ids, at most 10,000), which uses `idx_user`, not `ket_canon(user_id) = …`. `source: "linked"` stays on `users.linked_get`.

Added (R-33): `insights.export`, `dashboards.run`, `dashboards.views`, `dashboards.view`, `dashboards.view_save`, `dashboards.view_reset`, `dashboards.widgets`, `dashboards.export`, `sql.build`, `sql.unbuild`, `sql.assist`; permissions and routes in 15 §9.

Every Op supports `dry_run` where it mutates. The agent and MCP get these automatically (01 §9.3). `computed.subscribe` is the one Op the script bridge does not expose, because a script invocation cannot hold a long-lived stream; scripts react to changes through their own hooks instead.

---

## 16. Performance budgets and how each is measured

Reference hardware (OD-39): every node is **4 vCPU / 8 GB / NVMe**. The ingest numbers are for one Ket node with the edge role and CH on its own node. The query numbers are for one CH node (the headline, OD-38) and are also run on a 3-node cluster of the same nodes as a secondary report. Numbers marked *est.* were re-based from the earlier 8 vCPU / 16 GB Ket and 16 vCPU / 64 GB CH references: CPU-bound rows are scaled by core count; latency-bound rows (fsync, point reads, per-core work) are not halved. They are estimates until the benchmarks confirm them. Datasets: `ds-100m` (01 P15) and **`ds-1b`**: 1 env, 1B events over 90 days, 20M users (5M identified, 2M merges), 200 event names (Zipf s = 1.1), 12 properties per event average, 3 % autocapture with element chains. They are generated by `mix ket.bench.gen --dataset ds-1b --seed 42` writing RowBinary directly, and stored as a CH `BACKUP` in bench object storage, so nightly runs restore in minutes instead of regenerating.

| Id | Path | Target (throughput / p50 / p95 / p99 / memory) | Design lever | Benchmark |
|---|---|---|---|---|
| I1 | Ingest packed, 50 ev/req (= 01 P1) | 100k ev/s/node *est.* (CPU-bound, halved); p50 2 ms; p99 10 ms (fsync-bound, unchanged); RSS ≤ 1 GB | §6 pipeline, NIF decode, WAL group commit | `k6/ingest_packed` (pre-encoded fixtures) |
| I2 | Ingest JSON, 1 ev/req (= P2) | 15k req/s *est.* (per-request CPU, halved); p99 8 ms | same | `k6/ingest_json` |
| I3 | KPK decode in the NIF (= P5), per core, so not affected by OD-39 | decode only ≥ 1.5M ev/s/core; full NIF call (decode + context merge + PII + `properties` JSON + term build) ≥ 1M ev/s/core *est.*, web fixture | §4.14 | `bench/wire_decode.exs` (Benchee, calls the NIF) |
| I4 | Full edge CPU per event (decompress→NIF→enrich→RowBinary→WAL) | ≤ 15 µs/event *est.* (was 25 µs with an Elixir decoder and `:json` encode), so I1 uses ≤ 1.5 of 4 cores and leaves the rest for HTTP, WAL, batchers and BEAM overhead | NIF, memoized ids, UA cache, precompiled encoders | `bench/edge_pipeline.exs` |
| I5 | Enrichment: UA hit / miss, geo | ≤ 2 µs / ≤ 500 µs / ≤ 3 µs (per core, unchanged) | ETS LRU, in-memory mmdb | `bench/enrich.exs` |
| I6 | WAL group commit wait | p99 ≤ 4 ms at 100 MB/s append (the I1 rate at ~1 KB/row) | 2 ms / 256 KiB windows | `bench/wal.exs` on NVMe runner |
| I7 | CH insert, 100k-row events batch | p99 ≤ 1 s; ≥ 150k rows/s per CH node (= P4) *est.* (CPU-bound parse, sort and compress; small nodes do slightly better per core than a straight 4× cut). One CH node therefore keeps up with about 1.5 ingest nodes at the I1 peak | large RowBinary blocks | `bench/ch_insert.exs` |
| I8 | Freshness ingest → queryable (= P3) | p50 2 s; p99 5 s (flush-interval bound, unchanged) | 1 s flush | `e2e/freshness` |
| I9 | Dedup cache memory | ≤ 32 MB at I1 (2k batches/s × 300 s window) | 5 min window, 16-byte keys | soak test RSS breakdown |
| I10 | Wire size | KPK+deflate ≤ 45 % of JSON+gzip bytes; KPK raw ≤ 70 % (web fixture) | §4 design | `bench/wire_size` (3 corpora), fails the PR if regressed |
| I11 | Identity merge visible in queries | p99 ≤ 90 s | dictionary lifetime + owner | `e2e/identity_merge` |
| I12 | Ingest with sync event hooks (R-5) | p99 = I1 p99 + the hook's own p99 (no extra Ket overhead > 2 ms) | parallel per-user calls after fsync (§6.9) | `k6/ingest_sync_hooks` with a no-op and a 20 ms hook |
| I13 | NIF fuzzing | 0 crashes in 24 h of `cargo fuzz` before the format freeze; 0 in nightly runs after | §4.14 | `native/ket_wire/fuzz` |
| Q1 | Trends 30 d on 100M (= P15) | p50 1 s; p99 5 s; 8 concurrent *est.* (scan-bound, ~4× fewer cores than the 16 vCPU baseline) | sort key, promoted props | `bench/query_fixtures --dataset ds-100m` |
| Q2 | Trends 30 d DAU, 1 event, 1B-row env | p95 6 s; p99 12 s *est.* | prune by (env, event, date) | `bench/query_fixtures --dataset ds-1b` |
| Q3 | Funnel 3 steps, 30 d, 1B | p95 20 s *est.* (CPU plus spill to NVMe under the 2 GB query cap); sampled 10 %: p95 3 s *est.* | `windowFunnel`, `SAMPLE BY`, external group by | same, `ket_canon` on/off variants |
| Q4 | Retention 8 × week, 1B | p95 16 s *est.* | `retention()` | same |
| Q5 | Paths top-50 edges, 7 d, 1B (sampled default) | p95 20 s *est.* | arrays per session, external sort | same |
| Q6 | Stickiness / lifecycle 30 d, 1B | p95 12 s *est.* | | same |
| Q7 | Rollup-served trend | p95 250 ms *est.* (small scan, mostly fixed overhead, not 4×) | `event_hourly` | same |
| Q8 | Cached insight hit (= P17) | p99 20 ms (no CH, unchanged) | Cachex | `k6/query_cached` |
| Q9 | User profile page (props + summary + devices + counts) | p95 300 ms on 1B *est.* (point reads, latency-bound) | PK reads on aggregates | `bench/query_fixtures users_profile` |
| Q10 | User timeline, 100 latest events | p95 800 ms on 1B *est.* (bloom-index granule reads, partly parallel) | `idx_user` bloom | same |
| Q11 | `profile_for_eval` CH miss | p99 40 ms *est.* (point reads, contention on 4 cores) | one UNION ALL query | `bench/profile_eval.exs` against ds-100m |
| Q12 | Cohort materialization, 10M users | ≤ 4 min *est.* | INSERT SELECT in CH | `bench/cohort_materialize` |
| Q13 | Query compile (AST or KetQL translate) + cache lookup (= P16) | p99 2 ms for AST; p99 5 ms for a 4 KiB KetQL statement (per core, unchanged) | pure functions | `bench/query_compile.exs`, `bench/ketql_translate.exs` |
| Q14 | Heatmap click map, one page, 30 d, 10M points | p95 500 ms *est.* | `heatmap_points` sort key | `bench/query_fixtures heatmap` |
| Q15 | SQL insight transform (`insights.transform`, 10k rows in / out) | p99 ≤ 500 ms *est.* on the sandbox pool, excl. the query | columnar rows, no bridge, sandbox process | `bench/transform.exs` |
| Q16 | Report run, 12 tiles (cached or fresh) | ≤ 60 s *est.* | tiles run under the env CH semaphore | `bench/report_run.exs` |
| C1 | Computed read `/c/v1` hit / miss | 15k req/s *est.* (HTTP CPU-bound, halved); p99 3 ms / 15 ms | ETS + shard owner | `k6/computed_read` |
| C2 | User Store get via `/c/v1` | p99 3 ms (P14 internal 2 ms + HTTP) | shard owner | `k6/kv_read` |
| C3 | Computed push (SSE/WebSocket) | write → delivered p99 ≤ 500 ms; 20k concurrent connections per edge node in ≤ 600 MB *est.* | `:pg` fan-out to subscribed nodes only | `k6/computed_stream` |
| X1 | Batch export to S3 Parquet | ≥ 500k rows/s per CH node *est.* (Parquet encode is CPU-bound) | server-side `s3()` | `bench/export_s3` against Garage in CI |
| S1 | SDK browser bundle / encode | §14.4 | | size-limit, Playwright perf |

The CI gating rules are inherited from 01 §11.3: Benchee median regression > 10 % fails the PR, k6 thresholds are encoded per scenario, and query benchmarks run nightly on the reference CH with the thresholds above. The first benchmark run on the reference hardware replaces every *est.* value with the measured number (it may tighten, never silently loosen). The release perf report publishes measured Q1–Q14 for the 1-node headline and the 3-node cluster (OD-38).

Open questions: none. Answered: both topologies are benchmarked and the 1-node numbers are the headline (OD-38); the reference hardware is 4 vCPU / 8 GB / NVMe (OD-39).

Risks
- The 1B dataset makes nightly runs expensive (≈ 200 GB compressed), and on an 8 GB CH node almost nothing of it stays in page cache, so ds-1b numbers are NVMe-read numbers. Mitigation: restore from backup, run weekly for 1B and nightly for 100M.
- The re-based query budgets on ds-1b (Q3–Q5) come close to the 30 s interactive limit. They already run as async (202) queries after 5 s (§10.5); if measurements exceed 30 s, the planner turns on sampling by default for those kinds above 500M rows.

---

## 17. Cross-dependencies

### 17.1 Needs from 01 (architecture registry) — merged into 01 on 2026-11-20 (UUIDv8 exception §4.2, env vars §10.4, topics §7.2, permissions §4.5)

- **ID-scheme exception**: `usr_` ids are **UUIDv8 name-based** (§8.1), not UUIDv7. The external form (`usr_<26 base32>`) is unchanged. Other plans must not assume `usr_` ids are time-ordered.
- New env vars: `KET_INGEST_MAX_INFLIGHT`, `KET_INGEST_TRUSTED_PROXIES`, `KET_INGEST_SKEW_THRESHOLD_MS`, `KET_WAL_FSYNC`, `KET_GEOIP_AUTO_UPDATE`. Added by the owner answers (not yet in 01): `KET_INGEST_SYNC_HOOK_MAX_MS` (§6.9), `KET_CH_OVERRIDE_DICT_MAX_BYTES` (§8.5, default 512 MiB).
- **Native code exception (OD-34)**: `native/ket_wire` (Rust, rustler) is the one NIF in the ingest path (§4.14). 01 needs to record it next to "server fully made in Elixir" and add the Rust toolchain to the Docker build.
- CH server config shipped by Ket (compose/Helm): `custom_settings_prefixes` includes `SQL_` (the default), the `ket_sql` profile and role, and access-management SQL enabled for the Ket admin user.
- Permissions used: `insights:read/write`, `cohorts:read/write`, `sql:read`, `events:read/write`, `users:read/write`, `pii:read`, `computed:read/write`, `data:export`.
- PubSub topics: `tail:<env_id>:events`, `cmp:<env_id>`, `query:<query_id>`. `:pg` group `{:cmp_sub, env_id}` (§11.3).
- App DB: `environments.identity_link_env_id` (§8.6), `computed_definitions.webhook` (§11.1).

### 17.2 Interfaces this plan provides

```elixir
# generic append used by crash/feedback/AI/flags/scripts plans (WAL + batcher, same guarantees)
@spec Ket.Ingest.append(table :: atom, env_id :: binary, rows :: [map]) :: :ok | {:error, :unavailable}
# internal events (scripts' events.trigger, Ops users.set_properties, importers)
@spec Ket.Ingest.ingest_internal(env_id, [Ket.Ingest.LogicalEvent.t()], opts :: [source: :script | :api | :import, depth: 0..3]) :: {:ok, n} | {:error, Ket.Error.t()}
@spec Ket.Users.Id.derive(env_id, :anonymous | :app_user, String.t()) :: binary
@spec Ket.Users.Identity.canonical(env_id, user_id) :: user_id
@spec Ket.Users.profile_for_eval(env_id, user_id) :: {:ok, Ket.Users.EvalProfile.t()} | {:error, Ket.Error.t()}
@spec Ket.Query.run(Ket.Actor.t(), env_id, ast :: map, opts) :: {:ok, Ket.Query.Result.t()} | {:error, Ket.Error.t()}
@spec Ket.Cohorts.member_of(env_id, user_id) :: [cohort_id]
@spec Ket.Computed.get(env_id, key, subject | nil, opts :: [source: :self | :linked]) :: {:ok, value, version} | {:error, :not_found}
@spec Ket.Users.linked_profile(env_id, app_user_id :: String.t()) :: {:ok, Ket.Users.EvalProfile.t()} | {:error, :no_link | :not_found}
@spec Ket.Query.KetQL.translate(env_id, ketql :: String.t(), params :: map) :: {:ok, %{sql: String.t(), params: map, referenced_views: [atom]}} | {:error, Ket.Error.t()}
@spec Ket.Wire.decode(frame :: binary, opts :: keyword) :: {:ok, Ket.Wire.Batch.t()} | {:error, code :: atom}
```

### 17.3 Interfaces this plan needs

| From | Interface | Used for |
|---|---|---|
| Scripts plan | `Ket.Scripts.Dispatch.run_sync(env_id, [CommittedEvent], deadline_ms) :: %{ok: n, timed_out: n, failed: n}` for sync event hooks (R-5, awaited before the ingest 200); `Ket.Scripts.Dispatch.dispatch(env_id, [CommittedEvent], wal_pos)` (non-blocking, bounded queue, drop-with-counter) for `events.<name>.background`; env snapshot fields `sync_hooked_events :: MapSet` and `background_hooked_events :: MapSet` | event hooks (§6.9). For durable background hooks, the scripts plan decides between Oban rows per event (not viable at high volume on SQLite) and WAL-position replay; ingest exposes `Ket.Ingest.WAL.read_range/3` for the latter. |
| Scripts plan | bridge `events.trigger` → `Ket.Ingest.ingest_internal/3` with `depth` loop guard (≤ 3); `computed.set` → `Ket.Computed.put/5`; `user.kv.*` → `Ket.UserKV`; `ctx.user.linked` (read-only, §8.6) | spec examples 2 and 4 |
| `Ket.Shard` (01) | `record_activity/2`, `merge_user/3`, `user_profile/2` cache using `profile_for_eval/2` | `ctx.userTriggerCount`, flags |
| Flags plan | rows for `flag_exposures` via `Ket.Ingest.append/3`; rules endpoint for SDK local eval; `KetFlagsClient` TS type (05 §19) | SDKs |
| Crash plan | crash endpoint + payload; extra `crash_occurrences` columns via migration; SDK crash capture modules | |
| Feedback plan | feedback endpoint; survey events; `feedback` columns | |
| AI plan | `ai_requests` column semantics; consumes `$ai_interaction`; `/ai/v1` headers `ket-user-id`, `ket-session-id`, `ket-conversation-id`, `ket-user-token` (04 §2.2) that SDK helpers set | satisfaction estimation |
| Compliance plan | DSR delete fan-out across: `events`, `user_properties`, `users`, `user_event_counts`, `user_devices`, `sessions`, `heatmap_points`, `cohort_members`, `crash_occurrences`, `feedback`, `ai_requests`, `flag_exposures`, `user_kv_entries`, `user_kv_changes`, `computed_values`, `user_id_overrides`, export destinations (notify). Every user-keyed CH table has a `user_id` index or key for this. Retention job for aggregate tables (§7.3). Consent and cookieless policy per env. | |
| UI plan | renders AST editors, charts (no coss chart; UI plan picks ECharts/uPlot), user pages (incl. linked-env view), heatmap overlay, SQL editor (Monaco, KetQL mode with translated-SQL panel; 08 §2.4) | |
| Ops plan (08) | org-level outbound webhooks deliver `computed.updated` (OD-84); event volume per env is read from `event_hourly` (there is no metering, R-1) | §11.3 |
| Docs plan | markdown only (R-4): links `packages/wire/SPEC.md`, generated SDK `reference.md` files, reverse-proxy guide, KetQL reference, query AST reference (generated to markdown from OpenApiSpex schemas) | |
| Agent/MCP plan | resource `ket://env/<env_id>/schema` from event/property definitions; `insights_query` tool | |

---

## 18. Spikes and delivery order

| Id | Question | Pass | Fallback |
|---|---|---|---|
| S4 (01) | Rust NIF decoder (OD-34) meets I3 and survives fuzzing | Benchee on web fixture through the NIF; 24 h `cargo fuzz` with no crash | §4 risk ladder: cut term-construction cost, then simplify the format before freeze |
| S3 (01) | Per-env CH user with CONST setting + row policy (TO definer) + `SQL SECURITY DEFINER` views, no `dictGet` | penetration tests: `SETTINGS`, `getSetting`, table functions, `system.*`, joins to base tables all fail, for both KetQL output and raw SQL | one DEFINER view set per env with the env id as a literal (§10.7.4 item 3); the editor ships in v1 either way |
| S-I1 | Override dictionary: `HASHED_ARRAY` (vs `COMPLEX_KEY_HASHED`) keys, `UPDATE_FIELD`+`WHERE`, memory at 5M rows, `ket_canon` cost on 300M rows | Q3 with `ket_canon` within budget; memory ≤ 600 MB | `QUERY` source + full reload; window 30 d |
| S8 (01) | Literal-mapping squash (`transform()`, one mutation per partition per day) on `ds-1b` (2M merges) **on a 3-replica cluster**; lightweight UPDATE if GA on the pinned version | daily squash ≤ 1 h CH time, no read p99 regression > 20 % | weekly squash; or lightweight UPDATE if GA on chosen version |
| S-I3 | JSON column via RowBinary string insert at 500k rows/s; dot-key escaping | meets I7 | `Map(LowCardinality(String), String)` + typed side columns |

Build order within the ingest-and-data track (one v1 release, parallel tracks, no date; OD-88): (1) `Ket.Wire` NIF + vectors + fuzz targets + JSON endpoint; (2) WAL/batcher + `events` + `user_properties`; (3) `@ket/js` core; (4) enrichment; (5) identity + overrides + unmerge; (6) trends/funnels/retention + cohorts + cache; (7) user profile pages + User Store + computed API; (8) MVs (sessions, devices, counts, hourly); (9) ingestion warnings, tail, sync/background event hooks with the scripts track; (10) bench suites wired to CI on the 4 vCPU reference before the format freeze; (11) autocapture and heatmaps, paths/stickiness/lifecycle, groups; (12) KetQL and the SQL editor; (13) computed push (SSE, WebSocket, webhooks) and linked envs; (14) exports; (15) server SDKs, then Android, then iOS.

Open questions (global, for the owner): none. All earlier ones are answered: `usr_` UUIDv8 (registered in 01 §4.2), autocapture with clicks and heatmaps in v1 (OD-13), CH floor 25.8 LTS (OD-32), Rust NIF decoder from the start (OD-34), Android first (OD-11).

Risks (global)
- Identity overrides (dictionary + squash) are the most operationally complex piece. They are isolated behind `ket_canon()` and spikes S-I1/S8, with PostHog's production experience as the precedent.
- JSON column behavior at scale with many envs sharing one table is unproven for Ket's mix (S-I3).
- A native decoder bug can crash a whole edge node (§4.14). Acked data is safe in the WAL, but availability depends on the fuzzing staying green.
- KPK is a custom format that every SDK must implement. Conformance vectors are mandatory, and JSON stays a first-class fallback forever.
