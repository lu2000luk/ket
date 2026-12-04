# 24 — Session replay, web vitals extras, web scripts and early access

Status: v1 plan · 2026-12-04. Owner ruling R-43 (10-decisions Part 2). Roadmap milestone **M · Replay & web** (09, #470–#490), built after K and L. This file is binding for session replay (web and mobile), heatmaps and clickmaps per page, web vitals attribution and p75 alerts, web scripts, and early access features. Where it disagrees with 06 §4 (replay tier "later" and its design sketch), OD-10, 02 §3.1 (mobile heatmaps later, `$web_vitals` shape), 02 §14 (SDK matrix and budgets), 05 §4.4 (the evaluation algorithm) or 19 §1 (UI Kit scope), this file wins; those sections point here.

Why a new file: 06 §4 kept replay as a design sketch with reserved names. R-43 builds it, with mobile, network and console capture, triggers and heatmaps, and adds three web features that share the same SDK loading, size budgets and bootstrap delivery: attribution and alerts on the vitals Ket already measures, free-form scripts on the customer's pages, and early access features on top of flags.

Library facts below come from npm and the projects' docs as of 2026-12-04 (`npm view`: `rrweb`, `@rrweb/record`, `@rrweb/replay`, `@rrweb/rrweb-plugin-console-record` latest `2.3.1`; `web-vitals` latest `6.2.3`). Facts not re-checked against current docs are marked **[verify]**; the build row confirms them before it lands.

## 1. Goals and non-goals

Goals

- **G1 Replay on every platform.** Web sessions recorded with rrweb; Android, iOS, Flutter and React Native recorded as screenshots or wireframes. Inputs and text are masked by default; recording is sampled, needs a minimum duration, and can start on a flag, an event, a URL or an error, keeping the last N seconds before the trigger.
- **G2 Replay shows why.** Network requests and console logs are part of a recording (headers and bodies opt-in and redacted); recordings link both ways to events, errors, AI requests and request traces (R-40 #407).
- **G3 Where people click and scroll.** Click, rage-click and scroll heatmaps and clickmaps per page, drawn over a snapshot of the page taken from a recording.
- **G4 Vitals with causes.** Each web vital carries its attribution (the LCP element, the INP target, the CLS shifts), and p75 per page can alert through the H alert engine (#232).
- **G5 Web scripts.** Free-form JS/TS edited in the dashboard, compiled by the server, versioned, lazy-loaded by `@ket/js` on matching pages, switched on or off and rolled back without a redeploy, with per-script toggles for hash checks, the Ket bridge, CSP/SRI support, flag gating and KEX matching; their errors land in crash reporting.
- **G6 Early access.** Features linked to flags, with stages concept → alpha → beta → GA; a user who opts in gets the feature regardless of the flag's release conditions; waitlists with notify-on-release; stats with linked surveys and feedback; APIs in every SDK, the app API and scripts.
- **G7 Every feature is an Op** (R-3): REST, MCP, the agent and scripts use the one registry.

Non-goals

- No AI summaries of recordings and no playlists (owner: not picked). Filters can be shared as URLs; recordings can be kept past retention (§5.5); neither is a playlist.
- No ready-made early access widget (owner: not picked). Apps render their own UI from the SDK APIs (§18).
- Web scripts are not a UI Kit kind (owner); they reuse the UI Kit compiler steps and `/u/v1/` delivery (19 §6–§7) but have their own model, editor and loader. No templates and no config inputs (owner: not picked).
- No toolbar or in-page editor injected into customer sites.
- No live vendor accounts or real devices in CI: fake servers, emulators and recorded fixtures (R-1 build rules).
- No benchmarks run by agents (owner rule); budgets are design targets.

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| Replay reservations | 06 §4: consent purpose bit 3 `replay`, retention kind `replay`, `object_refs.kind` `replay`, envelope item `ket.replay_segment`, entry `@ket/js/replay`; `packages/sdk-js/src/consent.ts` already knows the purpose | the names are used unchanged |
| Envelope ingest | 06 §2.3, #85: `POST /i/v1/envelope`, streaming parse, WAL blob spool, `Ket.Crashes.Pipeline` as a batcher `prepare` step | replay segments ride the envelope; a `replay_raw` WAL stream and the spool (§5.1) |
| Object storage | `Ket.Storage` (01 §7.6), key layout `<org>/<project>/<env>/<kind>/<yyyy>/<mm>/<id>`; encryption at rest #96 | segment objects (§5.2) |
| Sessions | 02 §7.4 `sessions` (AggregatingMergeTree, SDK-owned UUIDv7 `session_id`) | recordings belong to a session |
| Heatmaps | 02 §3.1, §7.6 `heatmap_points` (`$heatmap` exploded at the edge), insight kind `heatmap`, `$pageleave` max scroll depth, `$dead_click`, `$elements_chain` | heatmaps and clickmaps per page (§8) |
| Web vitals | `packages/sdk-js/src/autocapture/vitals.ts` (`$web_vitals`, one event per view), `Ket.Query.Web`, `/web` view (#285), `web_vitals` tile (21 §7) | attribution (§9) and alerts (§10) |
| Alert engine | 12 §4.2, #232: metric catalog, minute evaluator on all backends, incidents, channel registry | p75 alerts per page (§10) and web script auto-disable alerts (§14) |
| Request traces and SDK tracing | 13 Part B (#256–#259), 21 §6 (#407, #409): `req_` ids in `ket-request-id`, `session.id` on SDK spans, `$trace_id` on events | replay links (§6) |
| UI Kit compiler and delivery | 19 §6–§7 (#374, #375): `Ket.UiKit.Compile` (tsc, esbuild, hashing, SRI, budgets), `GET /u/v1/<sha256>.<ext>`, the lazy loader with nonce and modulepreload+integrity | web script compile and delivery (§11–§12) |
| Script build pipeline | 03 §9 (#52): esm.sh imports resolved and pinned at build | npm imports in web scripts |
| Script HTTP routes | 03 §6 (#59): `http.route` at `/c/v1/fn/<script>/<path>`, access `sk`, `pk`, `pk_verified` | the web script bridge's `ket.call` (§13) |
| Flags | 05 §4.4 (algorithm), §6 (endpoints, SSE, bootstrap), #63–#71: overrides in User KV `$flags.<key>`, local eval payload, OFREP, rollouts, experiments, stale detection | early access evaluation (§16) |
| Messaging | 05 §11.4, #116–#118: channels (email, push, in-app, webhook; more from G), templates, journeys, preference center | waitlist notifications (§17) |
| Surveys and feedback | 06 §3, #90, #91 | linked surveys and feedback per feature (§19) |
| SDKs | 02 §14: `@ket/js` (browser, Node, edge), `@ket/react`, `@ket/next`, Python, Go, Elixir, Android; iOS, React Native, Flutter later (standalone tracing packages from #409) | replay recorders, the web scripts loader, early access APIs |

# Part A — Session replay

## 3. Model

### 3.1 Recordings and segments

- A **recording** (`rpl_`, UUIDv7 made by the SDK) is one tab or app process within one session (`ses_`). A session with three tabs has three recordings; the player shows them as tabs of one session.
- A recording is a sequence of **segments** (`seq` from 0), each a gzip-compressed batch of recorder events covering ≤ 10 s or ≤ 1 MiB raw, whichever comes first.
- Format per platform: `rrweb` (web: rrweb 2.x event JSON) or `ket_mobile` (mobile: §4.5 frames). A recording keeps one format.
- Each segment carries a **summary** the SDK computes while recording (counts, URLs or screens, clicks, console and network entries), so the server indexes without decompressing segments (§5.4). End users are untrusted (R-1): summaries are validated and bounded, and they only describe the sender's own data.

### 3.2 Envelope item `ket.replay_segment`

Segments are sent as envelope items to `POST /i/v1/envelope` (06 §2.3). Item header (JSON):

```json
{ "type": "ket.replay_segment", "length": 48211,
  "recording_id": "rpl_…", "session_id": "ses_…", "seq": 7, "format": "rrweb",
  "ts_start": 1764849600123, "ts_end": 1764849610120, "raw_size": 311204,
  "full_snapshot": true, "trigger": "error", "buffered": false,
  "summary": { "urls": ["https://app.example.com/checkout"], "clicks": 4, "rage_clicks": 1, "dead_clicks": 0,
               "keypresses": 12, "mouse_activity_ms": 6100, "errors": 1, "console": {"error": 1, "warn": 0, "log": 3},
               "logs": [ {"ts": 1764849605000, "kind": "network", "method": "POST", "url": "https://api.example.com/pay",
                          "status": 502, "duration_ms": 811, "size": 120, "request_id": "req_…", "trace_id": "4bf9…"},
                         {"ts": 1764849605100, "kind": "console", "level": "error", "message": "Payment failed"} ] } }
```

The payload is the gzip stream of the segment's events. The envelope header carries the consent bits as every envelope does; segments without bit 3 (`replay`) are dropped at the edge (§23).

### 3.3 Settings and their delivery

Env setting `replay` (Ops `replay_settings.get` and `replay_settings.update`, §21), delivered to SDKs on `GET /f/v1/bootstrap` the way 21 §6.1 delivers `tracing`, so changing it needs no app release:

```json
{
  "enabled": false,
  "web": true, "mobile": true,
  "sample_rate": 0.0,
  "trigger_sample_rate": 1.0,
  "min_duration_ms": 2000,
  "max_duration_ms": 14400000,
  "buffer_s": 30,
  "triggers": { "mode": "any", "flags": [], "events": [], "urls": [], "errors": { "crash": true, "console_error": false, "network_5xx": false } },
  "url_allow": [], "url_deny": [],
  "privacy": { "mask_all_text": true, "mask_all_inputs": true, "unmask_selectors": [], "mask_selectors": [], "block_selectors": [],
               "block_media": true, "canvas": false, "cross_origin_iframes": false, "mobile_mode": "wireframe" },
  "network": { "enabled": true, "headers": false, "bodies": false, "header_allow": [], "body_urls": [], "redact_keys": [], "max_body_bytes": 16384 },
  "console": { "enabled": true, "levels": ["error", "warn", "info", "log"] },
  "quota": { "recordings_per_day": 50000, "bytes_per_day": 21474836480 },
  "retention_days": 30
}
```

- Off by default per env; turning it on needs `replay:admin`. Every change that relaxes privacy (`mask_all_text: false`, `mask_all_inputs: false`, any `unmask_selectors`, `block_media: false`, `canvas: true`, `cross_origin_iframes: true`, `mobile_mode: "screenshot"`, network `headers` or `bodies`, console on) also needs `compliance:admin` and writes an audit entry with the diff (06 §4 rule).
- `client` overrides: per client (`cli_`) the same keys can be narrowed (for example sample 10 % on the marketing site, 100 % on the app); an override can never relax privacy beyond the env.
- Children's mode (06 §5.11) forces `enabled: false`.

## 4. Recording

### 4.1 Web recorder (`@ket/js/replay`)

- **Chunk.** `@ket/js/replay` is a lazy chunk built on `@rrweb/record` 2.3.1 (MIT). The core holds only a loader (≤ 0.4 KB gz inside the core budget) that reads `replay` from the bootstrap, decides sampling and triggers, and imports the chunk only when this session may record. `init(key, {replay: false})` turns it off regardless of the env.
- **Sampling.** Per session from the session uuid (the 02 §14.3 bucket): in sample → record from the start; out of sample → record only into the pre-buffer when triggers exist (§4.3), else load nothing.
- **Segments.** Flush every 10 s, at 1 MiB raw, on `visibilitychange` hidden and on `pagehide` (`fetch(keepalive)` ≤ 64 KiB, else the remainder at the next page load from IndexedDB). Compression with `CompressionStream("gzip")`; browsers without it send uncompressed with `format` flag `raw` and the server compresses.
- **Full snapshots.** rrweb `checkoutEveryNms` = `max(buffer_s × 1000, 60 000)`, so a buffered recording always holds a full snapshot, and the heatmap backdrop (§8.2) has recent snapshots per URL.
- **Recording stops** at `max_duration_ms`, on `reset()`, on consent loss (the buffer is discarded), on opt-out, and when the edge answers `429 replay_quota` (stop for this session).
- **Multi-tab.** Each tab is a recording of the same session; `BroadcastChannel` is not needed because ids are per tab.
- **Iframes.** Same-origin iframes are recorded by rrweb. Cross-origin iframes only with `cross_origin_iframes: true` and `@ket/js` in the child frame (rrweb's cross-origin iframe support **[verify in 2.3.1]**).
- **Public API.** `ket.replay.start()`, `ket.replay.stop()`, `ket.replay.flush()` (uploads the buffer now, counts as a trigger `manual`), `ket.replay.status()` (`off`, `buffering`, `recording`, with the recording id), `ket.replay.url()` (the dashboard link of the current recording at the current time, for support tools).

### 4.2 Privacy defaults and masking

As 06 §4, now binding: `maskAllInputs: true`, all text masked (rrweb `maskTextSelector: "*"` with the masking function keeping length and whitespace), images, video, canvas, iframes and `<object>` blocked unless allow-listed, no network bodies or headers, no console. Selectors and attributes:

- `data-ket-mask` / `.ket-mask` masks a subtree; `data-ket-unmask` unmasks one (only effective when the env allows unmasking, §3.3); `data-ket-block` / `.ket-block` replaces an element by a same-size placeholder; `data-ket-no-capture` subtrees are blocked (the 02 §3.1 rule).
- Passwords, `autocomplete="cc-*"`, `one-time-code` and inputs whose name matches the SDK's sensitive list are masked even when inputs are unmasked.
- Masking happens in the browser before anything is stored or sent; the server never receives the masked text.
- URLs in recordings use the pageview query redaction (02 §3.1 denylist).

### 4.3 Sampling, minimum duration, triggers and pre-buffer

- **Triggers** (`triggers.mode`: `any` or `all`):
  - `flags`: `[{key, variants?}]`: the session's evaluated flag serves one of the variants (any non-off value when omitted); re-checked on flag changes.
  - `events`: `[{event, props?}]`: a captured event with that name, optionally with property equality (`{"plan": ["pro", "team"]}`); no KEX on the client.
  - `urls`: `[{pattern}]`: glob or `re:` regex on the page URL, checked on every page view including SPA routes.
  - `errors`: a crash captured by the SDK (`crash`), `console.error` calls (`console_error`), network responses ≥ 500 or failures (`network_5xx`).
  - Manual: `ket.replay.flush()` and feedback submission (the widget's "include recording" choice, 06 §3.1).
- **Pre-buffer.** While a trigger has not fired, the recorder keeps the last `buffer_s` (default 30, 0..300) in memory (≤ 8 MiB raw; older full snapshot + incrementals dropped first). When a trigger fires and `trigger_sample_rate` admits the session, the buffer is uploaded with `buffered: true` and recording continues to the end of the session. Without a trigger, nothing leaves the browser.
- **Minimum duration.** Segments are held until the recording spans `min_duration_ms` (default 2 s) of activity; a session that ends earlier uploads nothing. Triggered recordings count the buffer toward it.
- **URL allow and deny.** `url_deny` pauses recording on matching pages (a placeholder segment marks the gap); a non-empty `url_allow` records only matching pages.

### 4.4 Network and console capture

Part of the replay chunk (≤ 4 KB gz lazy sub-chunk, loaded only when either is on):

- **Network.** Ket's recorder wraps `fetch` and `XMLHttpRequest` and reads `PerformanceResourceTiming` for timings. Per request: method, URL (query redaction), status, duration, transfer size, initiator, the `ket-request-id` response header when the request went to Ket, the `traceparent` sent (from 21 §6.2 tracing) and the response `traceresponse`. Requests to Ket's own ingest endpoints are not recorded.
  - **Headers** (opt-in): only names in `header_allow` (default list when turned on: `content-type`, `content-length`, `cache-control`, `x-request-id`); `authorization`, `cookie`, `set-cookie`, `proxy-authorization` and names matching `*token*`, `*secret*`, `*key*` are never recorded.
  - **Bodies** (opt-in per URL pattern in `body_urls`): text, JSON and form bodies ≤ `max_body_bytes` (default 16 KiB, ≤ 256 KiB); JSON keys in `redact_keys` plus the built-in list (`password`, `token`, `secret`, `card`, `cvv`, `ssn`, `email`, `phone`, `authorization`) are replaced by `"[redacted]"` before anything leaves the browser; other bodies are recorded as type and size only.
  - The server runs the env's PII policy (06 §5.4.2, #93) over recorded headers and bodies again before storing the summary rows; segment bodies stay as the browser redacted them.
- **Console.** `@rrweb/rrweb-plugin-console-record` 2.3.1 for the chosen levels, messages ≤ 2 KiB, ≤ 1000 entries per minute, stack traces for errors; arguments serialized with depth 3.
- **Summary rows.** Each network request with status ≥ 400 or failed, each request carrying a `ket-request-id`, and each console entry at `warn` or above go into the segment summary `logs` (≤ 500 per segment) for search (§5.3 `replay_logs`); everything is in the segment for the player.

### 4.5 Mobile

| Platform | Package | Recorder | Masking |
|---|---|---|---|
| Android | `packages/sdk-kotlin` (`dev.ket:ket-android`), module `ket-replay` | `wireframe`: View tree and Jetpack Compose semantics tree → JSON frames (type, bounds, colors, text as masked length, images as placeholders); `screenshot`: `PixelCopy` of the window (API 26+), WebP 60 % at half resolution, only when the tree changed | text fields, `password` input types, views tagged `ket_mask` and Compose nodes with `Modifier.ketMask()` drawn over as solid boxes before encoding; WebView content blocked unless `@ket/js` records inside it |
| iOS | `KetReplay` product in `packages/sdk-swift` (SPM) | wireframe from the `UIView` tree; screenshot by `drawHierarchy(in:afterScreenUpdates: false)` | `UITextField`, `UITextView`, secure entry, `.ketMask()` SwiftUI modifier, `ketMask` view flag |
| Flutter | `ket_replay` in `packages/sdk-flutter` | wireframe from the render and semantics trees; screenshot by `RenderRepaintBoundary.toImage` | `TextField`, `KetMask` widget |
| React Native | `@ket/react-native-replay` in `packages/sdk-rn` | native modules reusing the Android and iOS recorders | `<KetMask>` and the native rules |

- **Frames** (`format: "ket_mobile"`): a JSON stream of `{t, kind: "wireframe" | "screenshot" | "touch" | "screen" | "keyboard" | "network" | "log", …}`; screenshots are image entries referenced from the frame stream inside the same gzip payload. Frames are captured at most 1 per second while the screen changes plus one on every screen change and touch.
- **Default mode** is `wireframe` (no pixels, 06 §4); `screenshot` is a privacy relaxation (§3.3).
- **Triggers and pre-buffer** as §4.3, with screen names instead of URLs; the buffer lives in memory (≤ 4 MiB) and in-flight segments in the SDK's disk queue.
- **Network.** Android through the OkHttp interceptor of #409 (`KetOkHttp.install`), iOS `URLSession` (through `KetTracing` when present, else its own `URLProtocol`), Flutter `HttpOverrides` and `KetDioInterceptor`, React Native `fetch`/`XMLHttpRequest`; the same header and body rules as §4.4.
- **Logs.** Android `KetReplayTree` for Timber and `Ket.log()`, iOS `KetReplay.log()`, Flutter `debugPrint` and `FlutterError`, React Native `console`.
- **Packaging.** Android is a module of the full SDK. iOS, Flutter and React Native have no full Ket SDK yet (#43, #137, #45 are Later), so their recorders ship as standalone packages next to the #409 tracing packages and share their transport (envelope over HTTP, disk queue, 02 §4.13 retry rules, the `pk` key and the bootstrap); the full SDKs absorb them when they land, as R-40 decided for tracing.
- **Budgets** (02 §14.4): Android ≤ 80 KB added to the AAR; iOS `KetReplay` ≤ 250 KB arm64 **[verify after measuring]**; Flutter and React Native ≤ 60 KB of Dart or JS each plus their native parts; CPU ≤ 3 % of a main thread on the reference mid-tier device in wireframe mode (design target, harness built, not run).

## 5. Ingest, storage and processing

### 5.1 Edge path

```
POST /i/v1/envelope (item ket.replay_segment)
 → Ket.Keys.authenticate_public → replay rate bucket per env (default 500 segments/s, burst 2000)
 → consent bit 3 and env replay.enabled checks → quota check (recordings and bytes per day, per node counters merged each minute)
 → header and summary validation (sizes, seq ≤ 100 000, ts within the session ± 24 h, summary bounds)
 → payload streamed to the WAL blob spool, gzip integrity checked (raw ≤ 8 MiB per segment)
 → Ket.Ingest.WAL.append(:replay_raw, header + spool ref)       group-commit fsync
 → 200 {"accepted": 1}   (429 replay_quota when over quota; the SDK stops for the session)
```

`Ket.Replay.Pipeline` is the `prepare` step of the `replay_segments` batcher (as the crash pipeline, #87): it uploads the spooled payload to `Ket.Storage`, writes the three tables of §5.3 and checkpoints the WAL after the rows are durable, so a node crash replays the segment and the insert dedupe (`(recording_id, seq)` token) keeps one copy.

### 5.2 Object storage

- Key `<org>/<project>/<env>/replay/<yyyy>/<mm>/<dd>/<recording_id>/<seq>.gz` (01 §7.6 layout with a day level, so retention deletes by day prefix); encrypted at rest with the env's data key (#96).
- `object_refs` rows of kind `replay` per recording (one row per recording, the prefix and total bytes), so DSR and retention find every object.
- Downloads go through `replays.segments` (§21), never presigned URLs to the browser: the Op streams the segment with `Cache-Control: private` after the permission check, so access is audited and revocable.

### 5.3 Analytics tables (ClickHouse, DuckDB, Doris; parity per 11 §4)

```sql
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id
CREATE TABLE IF NOT EXISTS ket.replay_segments {on_cluster}
( env_id UUID, recording_id UUID, session_id UUID, seq UInt32,
  ts_start DateTime64(3, 'UTC'), ts_end DateTime64(3, 'UTC'),
  format LowCardinality(String), full_snapshot Bool, buffered Bool,
  raw_size UInt32, stored_size UInt32, object_key String,
  user_id UUID, app_user_id String, anonymous_id String,
  expires_at DateTime, inserted_at DateTime64(3, 'UTC') )
ENGINE = ReplacingMergeTree(inserted_at)
ORDER BY (env_id, recording_id, seq)
TTL expires_at;

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id
CREATE TABLE IF NOT EXISTS ket.replay_recordings {on_cluster}
( env_id UUID, recording_id UUID,
  session_id SimpleAggregateFunction(any, UUID), user_id SimpleAggregateFunction(any, UUID),
  app_user_id SimpleAggregateFunction(any, String), anonymous_id SimpleAggregateFunction(any, String),
  client_id SimpleAggregateFunction(any, UUID), platform SimpleAggregateFunction(any, LowCardinality(String)),
  format SimpleAggregateFunction(any, LowCardinality(String)),
  start_ts SimpleAggregateFunction(min, DateTime64(3, 'UTC')), end_ts SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  active_ms SimpleAggregateFunction(sum, UInt64), segment_count SimpleAggregateFunction(sum, UInt32),
  bytes SimpleAggregateFunction(sum, UInt64),
  clicks SimpleAggregateFunction(sum, UInt32), rage_clicks SimpleAggregateFunction(sum, UInt32),
  dead_clicks SimpleAggregateFunction(sum, UInt32), keypresses SimpleAggregateFunction(sum, UInt32),
  errors SimpleAggregateFunction(sum, UInt32), console_errors SimpleAggregateFunction(sum, UInt32),
  network_failures SimpleAggregateFunction(sum, UInt32),
  urls SimpleAggregateFunction(groupUniqArrayArray(200), String),
  entry_url AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  exit_url AggregateFunction(argMax, String, DateTime64(3, 'UTC')),
  triggers SimpleAggregateFunction(groupUniqArrayArray(16), LowCardinality(String)),
  browser SimpleAggregateFunction(any, LowCardinality(String)), os SimpleAggregateFunction(any, LowCardinality(String)),
  device_type SimpleAggregateFunction(any, LowCardinality(String)), country SimpleAggregateFunction(any, LowCardinality(String)),
  app_version SimpleAggregateFunction(any, String),
  kept_until SimpleAggregateFunction(max, DateTime),
  expires_at SimpleAggregateFunction(max, DateTime) )
ENGINE = AggregatingMergeTree
ORDER BY (env_id, recording_id)
TTL expires_at;

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id
CREATE TABLE IF NOT EXISTS ket.replay_logs {on_cluster}
( env_id UUID, recording_id UUID, session_id UUID, ts DateTime64(3, 'UTC'), user_id UUID,
  kind LowCardinality(String),               -- network | console
  level LowCardinality(String),              -- console level, or http status class
  method LowCardinality(String), url String, status UInt16, duration_ms UInt32, size UInt32,
  request_id String, trace_id String, message String,
  expires_at DateTime )
ENGINE = MergeTree
ORDER BY (env_id, kind, ts, recording_id)
TTL expires_at;
```

- `replay_recordings` follows the 11 §4.1 merge-table rules for the aggregate columns on DuckDB and Doris (`REPLACE_IF_NOT_NULL`, `SUM`, `MIN`, `MAX`; the URL and trigger arrays as bounded unions), like `sessions`.
- Skip indexes on ClickHouse: `urls` `bloom_filter`, `user_id` `bloom_filter`, `replay_logs.url` `tokenbf_v1`, `request_id` and `trace_id` `bloom_filter`; Doris inverted indexes on the same columns; DuckDB none.
- `expires_at` is `ts_end + retention_days`; `kept_until` (§5.5) moves it.
- `heatmap_points` gains type `3` (dead click) and the columns `screen` (`String`, empty for web) and `viewport_height` (`UInt16`) for §8.

### 5.4 Processing

- **No decompression on the hot path.** The pipeline indexes from the item header and summary only. Segment payloads are opened by the player and by the heatmap snapshot (§8.2).
- **Enrichment.** Browser, OS, device type, country and app version come from the session (the `sessions` row or the first event of the session, looked up once per recording and cached for 30 min), never from the segment.
- **Linking keys.** `user_id` is computed from the distinct ids in the item header with the 02 §8.1 derivation, so recordings join users, events and DSR without a lookup.
- **Activity.** `active_ms` = mouse, touch and key activity from the summary; the list hides recordings with `active_ms` < 1 s unless asked.

### 5.5 Retention, keep and delete

- **Retention kind `replay`** (#94): `retention_days` default 30, 1..365 per env (the 06 §5.5 policy UI). A daily job lists expired recordings from `replay_recordings`, deletes their day prefixes or objects in batches, then lets the TTL drop the rows; objects without rows (a crash between upload and insert) are swept by prefix after 2 days.
- **Keep.** `replays.keep {recording_id, until}` (≤ 365 days from start, `replay:write`) sets `kept_until`; kept recordings show a badge (the daily quota counts ingest, not storage, so keeping costs no quota). This is how a recording for a bug ticket survives; it is not a playlist.
- **Delete.** `replays.delete` (`replay:delete`, audited) removes objects and rows at once.
- **Capacity.** As 06 §4: masked web replay ≈ 20–60 KB per minute gz; wireframe mobile ≈ 10–30 KB per minute; screenshot mobile ≈ 150–400 KB per minute **[verify after measuring]**. The settings page shows bytes per day and the projected storage.

## 6. Links

Recordings link both ways; every link resolves through `replays.for {kind, id}` (the recording and the offset) and `replays.links {recording_id}` (everything in the recording's time range):

| Item | How it joins | Opens at |
|---|---|---|
| Events | `events.session_id` = the recording's session and `ts` in range | the event's time; the event drawer gets "Watch" |
| Crash occurrences and issues | `crash_occurrences.session_id` (exists in the occurrence context) and the occurrence `ts` | 5 s before the error; the issue page lists recordings of its occurrences |
| Feedback | the feedback item's `session_id` and `ts`; the widget's "include recording" flushes the buffer | the submission time |
| AI requests | new column `ai_requests.session_id` (UUID, zero default): set from `$session_id` sent by `@ket/js/ai` and from the `ket-session-id` request header, which server SDKs forward when the app passes the browser's session | the request start |
| Request traces | `req_` ids captured in network entries (`replay_logs.request_id`), and `session.id` on SDK tracing spans (21 §6.1) for traces started in the browser; new `request_traces.links` kind `replay` (13 §15.5) with `{recording_id, offset_ms}` | the request start; the request detail gets "Watch" |
| Users | `replay_recordings.user_id` | the user page gets a Recordings tab |
| Web vitals | `$web_vitals` carries `$session_id`; INP and LCP times are offsets | the INP interaction or the LCP time (§9) |
| Web script errors | the crash occurrence of §14 | 5 s before the error |

The player shows the same links as markers on its timeline (§7).

## 7. Player and list (`apps/web/DESIGN.md`)

- **List** (`/:org/:project/:env/replays`): recordings grouped by session with start, duration, active time, user, entry URL or first screen, platform icons, country, counts (clicks, rage clicks, errors, network failures) and trigger chips. Filters: time, user (id, cohort, property), URL visited (contains, regex), event performed (name with property filters), flag variant at the time, had error, had network failure (status, URL), console message text, platform, device, browser, country, duration and active-time ranges, triggers, kept. Filters are KEX over the recording fields plus `did(event)` and `visited(url)` helpers and map to `replays.list` (§21); the URL holds the filter so it can be shared.
- **Player** (lazy route chunk; `@rrweb/replay` 2.3.1 for web, Ket's mobile renderer for `ket_mobile`: canvas for screenshots, SVG for wireframes):
  - controls: play, pause, speed 0.5–8×, skip inactivity (default on), jump to the next error or rage click, keyboard shortcuts (space, ←/→ 5 s, `j`/`k` next/previous marker), fullscreen;
  - timeline with markers for page views or screens, clicks, rage clicks, errors, network failures, console errors, custom events, comments and linked items, density shaded by activity;
  - side panel tabs: Events (the session's events with properties), Console, Network (waterfall with status, timing, headers and bodies when captured; a `req_` link opens the request trace), Errors (linked occurrences), AI (linked requests), Links, Comments;
  - session header: user (link), device, browser, location, entry and exit, flags at the time, the session's other tabs;
  - comments at a timestamp (`replay_comments`, `rcm_`), with mentions through the 08 notification rules;
  - "Copy link at current time" (`?t=` offset) and "Keep" (§5.5); "Delete" with `replay:delete`; "Export" (a `.ketreplay` zip of segments and metadata, `data:export`, audited).
- **Deep links** from crash issues and occurrences, feedback items, the user page, the events table and drawer, the AI request detail, the request detail (`/requests/$id`) and the web vitals page.
- **Settings** (env settings → Replay): enable, sampling, minimum duration, triggers editor (flags with variant pickers, events with property filters, URL patterns with a tester, error kinds), pre-buffer, URL allow and deny, privacy (each relaxation explains what is recorded and asks for `compliance:admin`), network and console, quota with the last 7 days' usage and projected storage, retention, per-client overrides. A "Masking preview" renders the latest full snapshot of a chosen URL with the current masking rules applied on the server side of the dashboard (§8.2 rebuild), so admins see what will be recorded.
- **Constraints.** No page descriptions (owner rule). Vitest with the mocked API; Playwright screenshot reviews light and dark at 1280 and 1024.

## 8. Heatmaps and clickmaps per page

### 8.1 Layers

On the new page `/:org/:project/:env/heatmaps` (and as the insight kind `heatmap`, 02 §10.3), for one page at a time: URL (exact, a path group of §9.3, or a pattern), viewport bucket (02 §3.1), date range and a segment filter (cohort, property, flag variant, device, country):

| Layer | Source | Shows |
|---|---|---|
| Clicks | `heatmap_points` type 1 | density of every click (02 §3.1) |
| Rage clicks | `heatmap_points` type 2 | density of rage clicks |
| Dead clicks | `heatmap_points` type 3 (new; the dead-click detector adds its point to the heatmap batch) | density of clicks with no effect |
| Scroll | `$pageleave` `$prev_pageview_max_scroll_pct`, `$doc_height` and the new `$viewport_height` | share of page views that reached each depth (5 % bands), the average fold line per viewport bucket |
| Clickmap | `$autocapture` clicks and `$dead_click` with `$elements_chain`, grouped by a stable selector derived in `Ket.Query.Selectors` (id, `data-*` test ids, then tag, classes and `nth-of-type`) | per element: clicks, unique users, click-through rate (clicks / page views), rage share; boxes drawn on matched elements, unmatched selectors listed beside the page |

Mobile (new, overrides 02 §3.1 "mobile heatmaps are later"): Android and the standalone packages send `$heatmap` per screen with `$screen_name`, `$viewport_width` and points relative to the screen; the edge writes them with `screen` set and `pathname` empty. Layers Clicks, Rage clicks and Dead clicks, drawn over a wireframe or screenshot frame of that screen from a recording.

### 8.2 Backdrop

- **From a recording** (default): `replays.page_snapshot {url | screen, viewport_bucket, at?}` picks the newest recording of that page and viewport within the range that has a full snapshot, reads that segment and returns the snapshot plus the scroll height. The dashboard rebuilds it with rrweb's `rebuild` inside a sandboxed iframe with scripts disabled (`sandbox="allow-same-origin"`, no `allow-scripts`); masked text stays masked; external styles and fonts load from the customer's origin as the recording references them. Needs `replay:read`; without it, the backdrop is a neutral page outline and the layers still render.
- **Live page** (opt-in per env, `heatmaps.live_backdrop`): the page in an iframe, when the customer's `frame-ancestors` allows the Ket dashboard origin.
- **Uploaded image**: a screenshot per page and viewport (object kind `heatmap-backdrops`, ≤ 10 MiB).
- The snapshot picker lets the member choose another recording's snapshot (for example a logged-in state).

### 8.3 Ops and queries

`heatmaps.pages` (pages with page views and points in the range, grouped by the §9.3 path groups), `heatmaps.points` (the existing click map query, 02 §10.3, with the new types and the `screen` column), `heatmaps.scroll` (depth histogram and fold), `heatmaps.clickmap` (per selector counts), `replays.page_snapshot`. All `analytics:read` (the snapshot also `replay:read`), all on ClickHouse, DuckDB and Doris through the dialect layer (11 §3).

# Part B — Web vitals extras

## 9. Attribution

### 9.1 Collection

- **Chunk.** `@ket/js` gets the lazy chunk "web vitals attribution" built on `web-vitals` 6.2.3 (`web-vitals/attribution`: `onLCP`, `onINP`, `onCLS`, `onFCP`, `onTTFB` with `reportAllChanges: false`). Env setting `web.vitals_attribution` (default on, delivered on the bootstrap) loads it after `load` in idle time; off, the current `vitals.ts` stays as is.
- **One measurement.** When the chunk is active, the load view's `$web_vitals` values and attribution come from it, and `vitals.ts` keeps measuring only later SPA views (its per-view CLS and INP), where it adds the INP target and the largest CLS source from the entries it already observes (`PerformanceEventTiming.target`, `LayoutShift.sources`). One `$web_vitals` per view either way; values on the load view may differ from today's by the library's rules, which the release notes state.
- **Properties added to `$web_vitals`** (names final at build after checking the 6.2.3 attribution objects **[verify]**):
  - LCP: `$lcp_target` (selector ≤ 255 chars), `$lcp_url` (resource URL, query redacted), `$lcp_ttfb_ms`, `$lcp_load_delay_ms`, `$lcp_load_duration_ms`, `$lcp_render_delay_ms`;
  - INP: `$inp_target`, `$inp_type` (`pointer`, `keyboard`), `$inp_time_ms` (offset from navigation), `$inp_input_delay_ms`, `$inp_processing_ms`, `$inp_presentation_ms`, `$inp_load_state`, `$inp_scripts` (≤ 3 script URLs from Long Animation Frames where the browser has them);
  - CLS: `$cls_target` (largest shift source), `$cls_sources` (≤ 3 selectors), `$cls_time_ms`, `$cls_load_state`;
  - FCP: `$fcp_ttfb_ms`, `$fcp_load_state`; TTFB: `$ttfb_waiting_ms`, `$ttfb_cache_ms`, `$ttfb_dns_ms`, `$ttfb_connect_ms`, `$ttfb_request_ms`;
  - `$vitals_nav_type` (`navigate`, `reload`, `back-forward`, `back-forward-cache`, `prerender`, `restore`).
- **Privacy.** Selectors pass the env's PII detectors at ingest like other properties (#93); `data-ket-mask` elements report `[masked]` instead of their selector text.
- **Budget**: ≤ 5 KB gz lazy (`web-vitals` attribution build plus Ket's adapter) **[verify after measuring]**; the `vitals.ts` line stays ≤ 2 KB.

### 9.2 Queries and UI

- `Ket.Query.Web` gains `:web_vitals_pages` (per page or path group: p75 of each vital, sample count, good / needs improvement / poor shares), `:web_vitals_attribution` (per metric and page: the top targets, elements, sources and scripts with their p75 and counts), and `:web_vitals_trend` (p75 per day per page). Ops `web_vitals.pages`, `web_vitals.attribution`, `web_vitals.trend` (`analytics:read`), three backends.
- `/web` gets a Vitals tab: the pages table with p75 per metric coloured by the thresholds, a page drawer with trend, the attribution tables (for example "LCP element `img.hero` on 71 % of slow loads"), and "Watch a slow session", which opens a linked recording at `$inp_time_ms` or the LCP time (§6). The `web_vitals` dashboard tile (21 §7) gains an attribution breakdown.

### 9.3 Page groups

Env setting `web.page_groups`: ordered `[{name, pattern}]` (glob or `re:`), plus automatic collapsing of numeric, UUID and hash-like path segments to `:id` (on by default). Vitals, heatmaps and alerts group pages by it. Ops `web_settings.get` and `web_settings.update` (`analytics:read` / `analytics:write`).

## 10. p75 alerts per page

- **Metric.** The #232 catalog (12 §4.2) gains `web_vitals.p75` with parameters `metric` (`lcp`, `inp`, `cls`, `fcp`, `ttfb`), `page` (an exact path, a page group, a pattern, or `*` for each page), `device` (`all`, `mobile`, `tablet`, `desktop`), optional `country`, `window` (default 1 h, 15 min..24 h) and `min_samples` (default 100; windows with fewer page views do not evaluate).
- **Conditions.** `above` a threshold (defaults: LCP 2500 ms, INP 200 ms, CLS 0.1, FCP 1800 ms, TTFB 800 ms, the "good" limits; presets for the "poor" limits 4000, 500, 0.25, 3000, 1800), or `regression` against the same window over the previous 7 days by more than a percentage (default 20 %).
- **Each page.** With `page: "*"`, one rule evaluates the top `top_n` pages by page views (default 20, ≤ 100) and opens one incident per page, keyed `web_vitals:<metric>:<page group>`; incidents resolve when p75 stays below the threshold for 2 windows.
- **Evaluation.** Every `eval_interval` (default 5 min, ≥ 1 min) as one grouped query per env for all its vitals rules (the minute evaluator batches them), on all three backends.
- **Where.** "Alert on this page" in the Vitals tab prefills a rule; rules live with the other alert rules (`/alerts`) and use the channel registry; incidents link to the page drawer and to recordings of slow sessions in the window.

# Part C — Web scripts

## 11. Model, compile and versions

### 11.1 Model (app DB)

| Table | Id | Columns |
|---|---|---|
| `web_scripts` | `wsc_` | `project_id`, `slug` (`[a-z0-9-]{1,48}`, unique per project), `name`, `description`, `language` (`ts`, `js`), `files` (draft tree: ≤ 50 files, ≤ 1 MB), `settings` (draft, §12), audit fields, `archived_at` |
| `web_script_versions` | `wsv_` | `web_script_id`, `number` (1, 2, …), `message`, `files` and `settings` frozen, `tree_sha`, `output` (`js`, `css` sha256 names, `sri`, `sizes`, `map_artifact_id`), `diagnostics`, `status` (`ready`, `failed`), `created_by` |
| `web_script_deployments` | (composite key `env_id`, `web_script_id`) | `version_id`, `enabled`, `previous_version_id`, `deployed_by`, `deployed_at`, `disabled_reason` (`manual`, `auto_error_rate`, `kill_switch`) |

Env setting `web_scripts`: `enabled` (the kill switch, default true), `user_props` (properties of the user the bridge may read, default none), `auto_disable` defaults.

### 11.2 Compile

`web_scripts.compile` (on save, or on unsaved files from the editor) runs a `web_script` profile of the UI Kit pipeline (19 §6.1):

1. **Collect** the files; entry `index.ts` (or `.js`); `@ket/web` is a virtual module (§13).
2. **Type-check** TS with `KET_TSC_BIN` against the new types package `@ket/web-script-types` (the bridge, §13) and DOM libs; errors fail the compile unless the script sets `typecheck: false`.
3. **Imports.** npm specifiers resolve through esm.sh and are pinned at compile, as script builds do (03 §9, #52); everything is bundled into the output, so the page never fetches esm.sh. Relative imports, JSON and CSS imports are allowed; CSS becomes a separate hashed file.
4. **Bundle** with `KET_ESBUILD_BIN`: ESM, `--target=es2020`, `--minify`, `--sourcemap=external`, `--metafile`, under `MuonTrap.cmd` with a 10 s timeout.
5. **Hash and store**: files named by sha256, SRI `sha384`, stored in `Ket.Storage`; the source map is stored as a debug artifact (`art_`, 06 §2.5) for the release `web-script:<slug>@<number>` and is never served publicly.
6. **Budget**: default 50 KB gz, raisable per script to 500 KB gz (`budget_kb`); over budget is an editor warning and a deploy error (`web_script_over_budget`).

Compiles are cached by `tree_sha` plus the lock of resolved imports and share `KET_UI_COMPILE_CONCURRENCY` with UI Kit compiles.

### 11.3 Versions, deploy and rollback

- **Save** creates a version from the draft when it compiles. **Deploy** (`web_scripts.deploy {env, version}`, `web_scripts:deploy`) points the env's deployment at a version; on a protected production env it creates an approval request (`apr_`, 05 §5.3), as `scripts:deploy` does.
- **Rollback** (`web_scripts.rollback {env}`) deploys `previous_version_id`; any older version can be deployed too.
- **Enable and disable** (`web_scripts.enable`, `web_scripts.disable`) flip the deployment without changing the version.
- **Propagation.** Deploys, rollbacks, enables, disables and the kill switch reach SDKs through the flags SSE stream (05 §6.4) as a `web_scripts` patch and through the next bootstrap; open pages apply a disable within seconds (§12.4).
- **History.** Every change is audited and shown on the script's history tab with diffs between versions.

## 12. Delivery, matching and toggles

### 12.1 Descriptors

`GET /f/v1/bootstrap` and `POST /f/v1/evaluate` with `include: ["web_scripts"]` return the deployed, enabled scripts that pass the server-side match for this user (§12.2):

```json
{ "web_scripts": [
  { "id": "wsc_…", "v": 7, "js": "5e1b….js", "css": "a07c….css", "sri": { "js": "sha384-…", "css": "sha384-…" },
    "page": "<KIR of the page terms>", "flags": [{"key": "new-nav", "variants": ["on"]}],
    "load": "idle", "spa": "unmount", "bridge": true, "errors": true, "order": 10 } ] }
```

Files are served from `GET /u/v1/<sha256>.<ext>` exactly as UI Kit files (19 §7.2): no auth, immutable caching, CORS `*`, and a hash not deployed in the env answers 404.

### 12.2 Matching (toggle `kex`)

A script's `match` is a KEX expression (05 §3). Its top-level `&&` terms are split by the variables they read:

- **Page terms** over `page.url`, `page.host`, `page.path`, `page.query.<k>`, `page.referrer`, `page.title`: compiled to a client-safe KIR subset (string comparisons, `matches`, `starts_with`, `ends_with`, `contains`, `in`, `&&`, `||`, `!`) and evaluated in the browser on every page view, including SPA routes.
- **Server terms** over `ua.*` (browser, OS, device type, bot), `user.*` (profile properties, cohorts), `geo.*` and `client`: evaluated when the bootstrap is built, with the profile fill of 05 §6.2.
- A term that mixes both scopes is a compile error (`kex_mixed_scope`). With the toggle off, a script matches every page.

### 12.3 Toggles (per script, in `settings`)

| Toggle | Default | Effect |
|---|---|---|
| `sri` (hash check) | on | the loader inserts `<link rel="modulepreload" integrity crossorigin>` and imports through the verified module map (19 §7.3); CSS fetched with `integrity`. Off: plain dynamic `import()`, for proxies that rewrite JS. |
| `bridge` | off | the typed `ket` object (§13) is available through `@ket/web`. Off: importing `@ket/web` is a compile error and nothing is exposed. |
| `csp` | on | the loader adds `ket.init({nonce})` to its `<link>` and `<script>` elements, creates elements through a Trusted Types policy `ket-web-scripts` when the page enforces Trusted Types, and obeys the kill switch; the editor shows the CSP directives the page needs (`script-src 'nonce-…' <ket host>`, `style-src` for CSS files). Off: no nonce or policy, for pages without CSP. |
| `flags` | off | the script loads only while the session's evaluated flags match (`[{key, variants}]`, flags must be `client_visible`); a flag change at runtime loads or unmounts it. |
| `kex` | off | the `match` expression of §12.2. |
| `errors` | on | error capture into crash reporting (§14). |

Other settings: `load` (`immediate`, `dom_ready` default, `idle`, `interaction` on first pointer or key input), `spa` (`unmount`: call the module's exported `unmount()` when the page stops matching; `keep`), `order` (lower first among scripts with the same `load`), `consent` (the purposes the script needs, default `analytics`; without them it does not load), `auto_disable` (§14).

### 12.4 Loader

- **Chunk.** `@ket/js` lazy chunk "web scripts loader" (≤ 2.5 KB gz including the page-term KIR evaluator), imported after the bootstrap only when it lists at least one script; nothing is added to the core beyond reading the descriptor key.
- **Run.** For each matching script in `order`: preload and import the module, then call its default export when it is a function (`export default (ket) => …` is optional sugar; top-level code also works). A module that does not settle within 10 s counts as `timeout`.
- **Kill.** A `web_scripts` patch with the script disabled, or the env kill switch, calls `unmount()` when exported and marks the module dead (its bridge calls throw); scripts cannot be unloaded from a JS realm, so the dashboard says a reload removes it completely.
- **Events.** `$web_script_loaded {id, version, ms}` and `$web_script_failed {id, version, reason: sri | network | error | timeout | consent}`, sampled by `web_scripts.event_sample` (default 0.1; failures always), feed the script's stats.
- **Preview.** `web_scripts.preview_link {script, files | version}` returns a token (`wsp_`, 1 h, allowed origins of the env's clients). Opening the customer's page with `?ket_ws_preview=<token>` makes this browser load the draft compile instead of the deployed version, ignoring match and flags, with a small badge; nothing changes for other visitors.

## 13. The bridge

With `bridge` on, `import { ket } from "@ket/web"` gives a typed object (types in `@ket/web-script-types`, §26); the virtual module reads the bridge the loader registered for the module's own URL (`import.meta.url`), so two scripts cannot read each other's:

- `ket.capture(event, props?)`: tracks through the page's `@ket/js` with `$web_script_id` added.
- `ket.user`: `distinctId`, `appUserId`, `isIdentified`, and `props` limited to the env's `user_props` allowlist (read-only).
- `ket.flags.get(key, fallback)`, `ket.flags.variant(key)`, `ket.flags.onChange(cb)`: the session's evaluated client-visible flags.
- `ket.computed.get(key)`: public computed values (02 §11) the page's key may read.
- `ket.call(script, path, init?)`: calls a server script's `http.route` at `/c/v1/fn/<script>/<path>` with the page's `pk` and the `ket-user-token` when present; only routes whose access is `pk` or `pk_verified` answer (03 §6). Returns the `Response`.
- `ket.consent.has(purpose)`, `ket.storage` (a `localStorage` view namespaced per script), `ket.script` (`id`, `slug`, `version`, `env`), `ket.log(level, …args)` (shown in the preview badge's log and, with `debug`, the console).

The bridge carries the page's identity only; a web script can do nothing the page's `pk` could not (R-1 keeps end users untrusted).

## 14. Errors

- With `errors` on, the loader catches exceptions thrown while evaluating the module and inside bridge callbacks, and window `error` / `unhandledrejection` events whose top frame is the script's `/u/v1/` URL. Each becomes a crash event through the crash module (06 §2.1, loaded on the first error) with tags `web_script` (slug) and `web_script_version`, release `web-script:<slug>@<number>`, and `$session_id`, so it groups into issues, symbolicates with the stored source map (#86) and links to recordings (§6).
- The script page shows its issues, error rate (errors / loads) per version and the load stats.
- **Auto-disable** (opt-in per script, `auto_disable: {error_rate_pct, min_loads, window_min}`, defaults 20 %, 200, 10): a jobs-role check every minute disables the deployment (`disabled_reason: auto_error_rate`), opens an incident through #232 (metric `web_scripts.error_rate`) and notifies the deployer.

# Part D — Early access

## 15. Model and stages

App-DB table `early_access_features` (`eaf_`), per env:

| Column | Meaning |
|---|---|
| `key` (`[a-z0-9-_]{1,64}`), `name`, `description`, `docs_url`, `image_url` | what the app shows |
| `stage` | `concept`, `alpha`, `beta`, `ga`; `archived_at` |
| `flag_id`, `opt_in_variant` | the linked flag (required from `alpha`); the variant served to opted-in users (`true` / `on` for boolean flags) |
| `opt_out_forces_off` | default true: an opted-out user gets the flag's off variant while the stage is `alpha` or `beta` |
| `visibility` | `public` (listed to `pk` SDKs), `targeted` (listed only to users matching `audience`, a KEX expression), `hidden` (opt-in only through the app API and scripts) |
| `waitlist` | `{enabled (default true at concept), auto_enroll_on_release (default true), notify: {on_stages, channels, template_id}}` |
| `survey_id`, `feedback_tag` | linked survey and feedback tag (§19) |
| `ga_action` | `none` (default) or `rollout_full`: moving to GA proposes a change of the flag's default rule to 100 % of the opt-in variant, applied through the flag Ops (`flags:write`, approvals on protected envs) |
| audit fields, `stage_history` | |

- **Stage moves** (`early_access_features.set_stage`) are audited, emit the internal event `$early_access_stage_changed {feature, from, to}` (journeys and webhooks can start from it), and can be scheduled (`at`), running as a flag scheduled change does (05 §5.3).
- **Linking rules.** The flag must bucket by user (`bucket_by` the user unit); linking needs `flags:write` on that flag as well as `early_access:write`; a flag may link to one feature; for `public` and `targeted` features the flag must be `client_visible`.

**Enrollments** live in the User Store under the reserved key `$early.<feature key>` (added to the reserved namespaces of 02 §8, #28): `{s: "in" | "out" | "wait", t, src: "sdk" | "api" | "script" | "member" | "release", stage}`. They follow identity merges like other User KV entries. Each change also tracks `$early_access_enrollment {$feature_key, $enrollment: in | out | wait, $stage, $source}` (a built-in event in `Ket.Events.Builtin`) for stats and history.

## 16. Evaluation (05 §4.4 step 5a)

```
  5  [server] per-user override (05 §4.4, unchanged; an explicit override wins)
  5a [server or local set] if flag has a linked feature f, f.stage ∈ {alpha, beta, ga} and f not archived:
        e = user.kv["$early." + f.key]  (or the payload's opt-in sets, below)
        if e.s == "in"                                       → (f.opt_in_variant, EARLY_ACCESS)
        if e.s == "out" and f.opt_out_forces_off and f.stage ≠ ga → (off, EARLY_ACCESS, detail OPT_OUT)
  6… targets, rules, default (unchanged)
```

- Disabled flags and failed prerequisites still serve off before 5a (steps 3–4): opting in never turns on a switched-off flag.
- **Reason** `EARLY_ACCESS` is new in the reason enum (05 §2.4 `flag_evaluations.reason`, OFREP and SDK results map it to OpenFeature `TARGETING_MATCH` with `ket.reason = EARLY_ACCESS`).
- **Local evaluation** (05 §6.3, #64). A linked flag would need the User Store (server locality). To keep local evaluation, the rules payload carries the feature's opt-in and forced-off unit sets while each holds ≤ `early_access.local_set_max` (default 10 000) units; local evaluators (flags-core, the Go, Elixir and Python SDKs, OFREP) apply step 5a from the sets. Set changes reach server SDKs as stream patches coalesced to ≤ 1 per 5 s per flag. Above the limit the flag turns `server` locality and the flag page says so, as for overrides (05 §10.4).
- **Client SDKs** receive evaluated values as today; an opt-in through the SDK re-evaluates the session's flags in the same call (§18) so the UI updates without a reload.
- **SSR and bootstrap** (05 §6.5): the bootstrap payload reflects enrollments like any evaluation.
- **Experiments and rollouts.** Exposures served with `EARLY_ACCESS` are recorded but excluded from experiment analysis (#68) and from guarded-rollout metrics (#70), since opting in is self-selection; the experiment page shows how many were excluded.
- **Lifecycle** (#71): a flag linked to a feature in `alpha` or `beta` is never reported stale; a `ga` feature whose flag has served one variant to everyone for 14 days suggests "Archive feature and flag".

## 17. Waitlist and release notifications

- **Concept stage.** Features can be listed with stage `concept` and no flag; an opt-in at that stage records `wait` (the waitlist). `early_access_features.waitlist` lists and exports it (CSV; `data:export` for exports with PII).
- **Release.** When a feature leaves `concept` (or reaches any stage in `waitlist.notify.on_stages`), waitlisted users are enrolled (`src: release`) when `auto_enroll_on_release` is on, and every waitlisted user is notified.
- **Channels.** Through the G messaging channels (05 §11.4, #116, and those G adds): email, push, in-app, SMS and webhook as configured; per feature a template (`tpl_`, default "`{{feature.name}}` is now available") with variables `feature.name`, `feature.description`, `feature.docs_url`, `feature.stage`. Sends honour the preference center (#118) under the new category `product_updates` (default opted in for users who joined a waitlist, since they asked), frequency caps, quiet hours and marketing consent rules (05 §12).
- **Manual.** `early_access_features.notify {feature, audience: waitlist | enrolled | all_eligible, template?}` sends on demand (`messaging:send`).
- Journeys can use `$early_access_stage_changed` and `$early_access_enrollment` as triggers for richer flows.

## 18. SDK, app API and scripts

- **Edge endpoints** (edge listener, the flags rate buckets):
  - `POST /f/v1/early_access` (`pk` with optional `ket-user-token`, or `sk` with a context): the features visible to the context with `{key, name, description, docs_url, image_url, stage, enrolled: in | out | wait | null}`; `stages` filter.
  - `POST /f/v1/early_access/enroll` `{feature, enrolled: true | false}`: writes the enrollment (with `pk`, for the request's own identity only; the 01 §4.7 identity rule applies) and returns the re-evaluated flags of the context, so the client updates at once.
- **SDK APIs** in every v1 SDK:
  - `@ket/js` (browser; lazy chunk ≤ 1 KB gz): `ket.earlyAccess.list({stages?})`, `ket.earlyAccess.optIn(key)`, `ket.earlyAccess.optOut(key)`, `ket.earlyAccess.joinWaitlist(key)` (same as opt-in at concept), `ket.earlyAccess.isEnrolled(key)`, `ket.earlyAccess.onChange(cb)`;
  - `@ket/js/node` and `/edge`: the same with an explicit user (`{distinctId}` or `{appUserId}`), using `sk`;
  - `@ket/react`: `useEarlyAccess()` (`{features, optIn, optOut, loading}`) and `useEarlyAccessFeature(key)`; `@ket/next`: server helpers for RSC;
  - Python, Go, Elixir and Android: the same operations in each language's style;
  - iOS, React Native and Flutter: added with their SDK rows (#43, #45, #137); the standalone replay and tracing packages do not carry them.
- **App API Ops** (§21) for every operation, including member-made enrollments from the user page.
- **Scripts.** `utils.earlyAccess` (`features`, `enrollment`, `enroll`, `unenroll`), so a journey step, a webhook handler or a cron can enroll users (for example everyone on the beta plan). Capability `earlyAccess: "read" | "write"`.

## 19. Stats, surveys and feedback

- **Per feature** (`early_access_features.stats`): enrolled now, opt-ins and opt-outs per day, waitlist size, net enrollment, conversion from waitlist to active use, active use (users with the flag served `EARLY_ACCESS` and, optionally, a chosen usage event), retention of enrolled users (the retention insight scoped to the cohort of enrolled users), opt-outs after first use. All from `$early_access_enrollment`, flag exposures and events, on all three backends.
- **Linked survey** (`survey_id`): the survey's targeting gets the condition "enrolled in feature" (KEX `user.early_access("<key>") == "in"`, a new KEX function over the profile) and shows after N days of enrollment or after the first use event (defaults: 7 days); responses appear on the feature page.
- **Feedback.** Feedback items with the tag `early_access:<key>` (set by the app, by the SDK API `ket.feedback.send({…, earlyAccess: key})`, or by triage) are listed on the feature page; an opt-out can ask "why?" through the app's own UI and the SDK sends it as feedback with the tag.
- **Cohorts.** "Enrolled in feature" and "on the waitlist of feature" are cohort conditions (02 §9).

# Part E — Common

## 20. Data model

**Analytics (ClickHouse, DuckDB and Doris; parity per 11 §4, ch-row-policy headers on every new or changed table):**

| Change | Notes |
|---|---|
| `replay_segments`, `replay_recordings`, `replay_logs` | §5.3 |
| `heatmap_points` type 3, columns `screen`, `viewport_height` | §8.1 |
| `ai_requests.session_id` (UUID, zero default) | §6 |
| `request_traces.links` kind `replay` | §6 (no new column) |
| `flag_evaluations.reason` value `EARLY_ACCESS` | §16 (no new column) |
| `$web_vitals` attribution properties, `$pageleave.$viewport_height`, `$web_script_loaded`, `$web_script_failed`, `$early_access_enrollment`, `$early_access_stage_changed` | events properties and built-in names (no new columns) |

**App DB (Postgres, SQLite, Turso; adapter-neutral per 01 §5.3):**

| Table | Id | Notes |
|---|---|---|
| `replay_comments` | `rcm_` | `recording_id`, `offset_ms`, `body`, `author_id`, mentions |
| `web_scripts`, `web_script_versions`, `web_script_deployments` | `wsc_`, `wsv_` | §11.1 |
| `web_script_previews` | `wsp_` | preview tokens (hash, script, files sha, expiry) |
| `early_access_features` | `eaf_` | §15 |
| settings | | env `replay` (with per-client overrides), `web.vitals_attribution`, `web.page_groups`, `heatmaps.live_backdrop`, `web_scripts`, `early_access.local_set_max` (JSON settings columns that exist) |
| User Store | | reserved namespace `$early.` (§15) |

**Objects.** Kinds `replay` (exists, 06) and `heatmap-backdrops` (new) in `Ket.Storage`; web script outputs as `ui-kit` style content-addressed objects (19 §6.1).

**WAL.** Stream `replay_raw` with blob spool references (§5.1); the spool cap and janitor of 06 §2.3 apply to replay blobs too.

## 21. Ops

All are in the Op registry (REST, MCP, the agent's tools, scripts where noted), R-3.

| Op | Permission | Route | What |
|---|---|---|---|
| `replay_settings.get`, `replay_settings.update` | `replay:read` / `replay:admin` (+ `compliance:admin` for relaxations) | `/api/v1/environments/:env_id/replay/settings` | §3.3 |
| `replays.list` | `replay:read` | `GET …/replays` | filters of §7, paged |
| `replays.get` | `replay:read` | `GET …/replays/:recording_id` | summary, session, tabs, links |
| `replays.segments` | `replay:read` | `GET …/replays/:recording_id/segments?from=&to=` | streams segments (audited read) |
| `replays.logs` | `replay:read` | `GET …/replays/:recording_id/logs` | console and network rows |
| `replays.links`, `replays.for` | `replay:read` | `GET …/replays/:recording_id/links`, `GET …/replays/for?kind=&id=` | §6 |
| `replays.keep`, `replays.delete`, `replays.export` | `replay:write` / `replay:delete` / `replay:read` + `data:export` | `POST …/replays/:recording_id/{keep,export}`, `DELETE …/replays/:recording_id` | §5.5, §7 |
| `replays.page_snapshot` | `replay:read` | `GET …/replays/page_snapshot` | §8.2 |
| `replay_comments.list`, `replay_comments.create`, `replay_comments.delete` | `replay:read` / `replay:write` | `…/replays/:recording_id/comments` | §7 |
| `replays.usage` | `replay:read` | `GET …/replays/usage` | recordings and bytes per day, projected storage |
| `heatmaps.pages`, `heatmaps.points`, `heatmaps.scroll`, `heatmaps.clickmap` | `analytics:read` | `…/heatmaps/{pages,points,scroll,clickmap}` | §8.3 |
| `heatmap_backdrops.upload`, `heatmap_backdrops.delete` | `analytics:write` | `…/heatmaps/backdrops` | §8.2 |
| `web_vitals.pages`, `web_vitals.attribution`, `web_vitals.trend` | `analytics:read` | `…/web/vitals/{pages,attribution,trend}` | §9.2 |
| `web_settings.get`, `web_settings.update` | `analytics:read` / `analytics:write` | `…/web/settings` | `vitals_attribution`, `page_groups`, `heatmaps.live_backdrop` |
| `alert_rules.*` (existing, #232) | `alerts:write` | existing | metrics `web_vitals.p75` and `web_scripts.error_rate` (§10, §14) |
| `web_scripts.list`, `web_scripts.get`, `web_scripts.versions`, `web_scripts.stats` | `web_scripts:read` | `/api/v1/projects/:prj/web_scripts…` | §11, §14 |
| `web_scripts.create`, `web_scripts.update`, `web_scripts.compile`, `web_scripts.save_version`, `web_scripts.archive` | `web_scripts:write` | `/api/v1/projects/:prj/web_scripts…` | §11.2 |
| `web_scripts.deploy`, `web_scripts.rollback`, `web_scripts.enable`, `web_scripts.disable` | `web_scripts:deploy` | `/api/v1/environments/:env_id/web_scripts/:id/{deploy,rollback,enable,disable}` | §11.3 |
| `web_scripts.preview_link` | `web_scripts:write` | `POST …/web_scripts/:id/preview_link` | §12.4 |
| `web_script_settings.get`, `web_script_settings.update` | `web_scripts:read` / `web_scripts:deploy` | `/api/v1/environments/:env_id/web_scripts/settings` | kill switch, `user_props`, event sampling |
| `early_access_features.list`, `early_access_features.get`, `early_access_features.stats`, `early_access_features.waitlist` | `early_access:read` (`data:export` for PII exports) | `/api/v1/environments/:env_id/early_access…` | §15, §17, §19 |
| `early_access_features.create`, `early_access_features.update`, `early_access_features.set_stage`, `early_access_features.archive` | `early_access:write` (+ `flags:write` on the linked flag) | same | §15 |
| `early_access_features.delete` | `early_access:delete` | same | removes the feature; enrollments stay in the User Store until `purge_enrollments: true` |
| `early_access_features.notify` | `early_access:write` + `messaging:send` | `POST …/early_access/:id/notify` | §17 |
| `early_access.user_features` | `early_access:read` | `GET …/users/:user/early_access` | a user's enrollments (user page) |
| `early_access.enroll`, `early_access.unenroll` | `early_access:write` | `POST …/users/:user/early_access/:key/{enroll,unenroll}` | member, API or script enrollment (scripts: `utils.earlyAccess`) |

## 22. Permissions

- New permission resources (01 §4.5):
  - `replay` (`read`, `write`, `delete`, `admin`): watching recordings shows what end users did, so `replay:read` is separate from `analytics:read`. Built-in grants: owner, admin and project_admin all four; developer and analyst `read` and `write`; viewers none.
  - `web_scripts` (`read`, `write`, `deploy`, `delete`): deploying JS onto the customer's pages. Owner, admin, project_admin all; developer `read`, `write`, `deploy`; analyst and viewer `read`. Production envs may require approval for `web_scripts:deploy` (env protection, 01 §4.5).
  - `early_access` (`read`, `write`, `delete`): owner, admin, project_admin and developer all; analyst `read` and `write`; viewer `read`.
- Privacy relaxations of replay need `compliance:admin` as well (§3.3). Unmasked values in replay summaries (network URLs, console messages) are masked for members without `pii:read` like any response.
- Public endpoints: replay ingest and the early access edge endpoints use `pk`/`sk` keys with the `sdk` surface; `/u/v1/` stays unauthenticated and hash-addressed.

## 23. Privacy, PII, DSR and consent

- **Consent.** Recording needs consent purpose `replay` (bit 3, 06 §5.3.1) on top of `analytics`; the SDK records nothing without it, discards its buffer when it is withdrawn, and the edge drops segments without it (#22). Web vitals attribution, heatmaps and early access follow `analytics`; web scripts load only with their declared purposes (§12.3).
- **Masking at the source.** Text, inputs and media are masked or blocked in the browser and on the device before upload (§4.2, §4.5); network headers and bodies are opt-in, allow-listed and redacted on the client, then passed through the env PII policy on the server (§4.4).
- **Children's mode** (06 §5.11) disables replay and early access notifications for affected users.
- **DSR.** Registered stores (06 §5.6.2): `replay_segments`, `replay_recordings`, `replay_logs` (subject columns in §5.3), the `replay` objects (deleted through `object_refs`), `replay_comments` (by recording), the `$early.` User Store keys, `$early_access_enrollment` events, `ai_requests.session_id` rows with their requests. Erase deletes objects and rows; export includes recording metadata, logs and the segment files (with a player link note) and enrollments. The DSR suppression watermark drops segments arriving after an erase (06 §5.6.5).
- **Retention.** Kind `replay` (default 30 days, §5.5); kept recordings end at `kept_until`.
- **Web scripts** run on the customer's pages with the customer's authority; the bridge exposes only the page identity, flags, allow-listed user properties and `pk`-level routes (§13).
- **Early access** stores only enrollment state; waitlist exports with PII need `data:export`.

## 24. Limits (defaults; env or instance settings)

| Area | Limit |
|---|---|
| Replay ingest | 500 segments/s per env (burst 2000); segment ≤ 1 MiB compressed, ≤ 8 MiB raw; summary ≤ 500 log rows and ≤ 200 URLs; quota 50 000 recordings and 20 GiB per env per day; recording ≤ 4 h; ≤ 100 000 segments per recording |
| Replay client | buffer ≤ 300 s and ≤ 8 MiB (web), ≤ 4 MiB (mobile); network body ≤ 256 KiB; console ≤ 1000 entries/min, ≤ 2 KiB per message |
| Replay reads | `replays.segments` ≤ 64 MiB per call; ≤ 20 concurrent segment streams per member |
| Heatmaps | ≤ 1000 selectors per clickmap; backdrop upload ≤ 10 MiB |
| Vitals alerts | `top_n` ≤ 100 pages per rule; ≤ 200 vitals rules per env; `eval_interval` ≥ 1 min |
| Web scripts | ≤ 100 scripts per project, ≤ 30 deployed per env, ≤ 50 files and 1 MB of sources per script, output ≤ 500 KB gz, compile 10 s; ≤ 20 scripts loaded per page |
| Early access | ≤ 200 features per env; opt-in sets in the rules payload ≤ 10 000 units per flag; enroll endpoint shares the flags `pk` buckets (05 §6.2) plus 10 enrollments per minute per user |

## 25. Dashboard (08, `apps/web/DESIGN.md`)

- **Replays** in the Product area: list and player (§7); a Recordings tab on user pages; "Watch" actions on events, crash issues and occurrences, feedback, AI requests and request traces; replay settings in env settings.
- **Heatmaps** in the Web area: page picker with page groups, viewport switcher, layer toggles (Clicks, Rage, Dead, Scroll, Clickmap) with an opacity slider, segment filters, backdrop picker (recording snapshot, live, upload), element table for the clickmap.
- **Web vitals**: the Vitals tab of `/web` with pages, drawer, attribution tables and "Alert on this page" (§9.2, §10).
- **Web scripts** (`/:org/:project/:env/web-scripts`): list with status per env, version, loads, error rate; the editor (Monaco with `@ket/web-script-types`, file tree, compile diagnostics as markers, size meter from the metafile), the settings panel with the six toggles as switches and their fields (KEX editor with page and server variable autocomplete and the scope split shown, flag and variant pickers, load timing, SPA mode, consent purposes, auto-disable), Preview on my site, Versions with diffs, Deploy / Rollback / Disable per env (approval state on protected envs), Errors (issues of the script), Stats (loads, failures by reason, load time), the env kill switch with confirmation.
- **Early access** (`/:org/:project/:env/early-access`): features as a board by stage with drag between stages (a confirmation lists who will be notified), the feature editor (flag link with locality note, opt-in variant, visibility and audience, waitlist and notification template, survey and feedback tag, GA action), feature page with stats, waitlist table and export, linked survey results and feedback; the flag page shows the linked feature and the `EARLY_ACCESS` share of evaluations; the user page lists enrollments with enroll and unenroll actions.
- **Constraints.** No page descriptions (owner rule). Vitest with the mocked API; Playwright screenshot reviews light and dark at 1280 and 1024.

## 26. Scripts and types

Scripts get `utils.replay` (read: recordings of a user or session, links, the dashboard URL at an offset, for example to put a link in a support ticket), `utils.earlyAccess` (§18) and `utils.webScripts` (list, enable, disable, deploy a version: for example disabling a script from an alert handler). Capabilities `replay: "read"`, `earlyAccess: "read" | "write"`, `webScripts: "read" | "deploy"`; `capabilities("all")` includes them (R-26). No new hook families (K owns hook additions); the internal events of §15 and §12.4 reach scripts through `events.trigger` like any event.

Types (added to `packages/script-types/index.d.ts` and the 03 §7 block together by #488; shown here unchecked until then; hooks-dts stays green because none of these are hooks):

```ts nocheck planned script API (R-43): lands in packages/script-types/index.d.ts and the 03 §7 block with #488
interface ReplaySummary {
  readonly recordingId: string; readonly sessionId: string; readonly userId: string | null;
  readonly startTs: EpochMs; readonly endTs: EpochMs; readonly activeMs: number;
  readonly platform: string; readonly entryUrl: string | null; readonly errors: number; readonly url: string;
}
interface ReplayUtils {
  list(q: { user?: UserRef; sessionId?: string; from?: EpochMs; to?: EpochMs; hadError?: boolean; limit?: number }): Promise<ReplaySummary[]>;
  get(recordingId: string): Promise<ReplaySummary | null>;
  /** Dashboard link at an offset (ms from the start), or at an absolute time. */
  link(recordingId: string, at?: { offsetMs?: number; ts?: EpochMs }): string;
  for(item: { kind: "event" | "crash" | "feedback" | "ai_request" | "request"; id: string }): Promise<{ recording: ReplaySummary; offsetMs: number } | null>;
}
type EarlyAccessStage = "concept" | "alpha" | "beta" | "ga";
type Enrollment = "in" | "out" | "wait" | null;
interface EarlyAccessFeature { readonly key: string; readonly name: string; readonly stage: EarlyAccessStage; readonly flagKey: string | null; readonly visibility: "public" | "targeted" | "hidden" }
interface EarlyAccessUtils {
  features(opts?: { stages?: ReadonlyArray<EarlyAccessStage> }): Promise<EarlyAccessFeature[]>;
  enrollment(user: UserRef, key: string): Promise<Enrollment>;
  enroll(user: UserRef, key: string): Promise<Enrollment>;
  unenroll(user: UserRef, key: string): Promise<Enrollment>;
}
interface WebScriptInfo { readonly id: string; readonly slug: string; readonly version: number | null; readonly enabled: boolean }
interface WebScriptsUtils {
  list(): Promise<WebScriptInfo[]>;
  enable(slug: string): Promise<WebScriptInfo>;
  disable(slug: string, reason?: string): Promise<WebScriptInfo>;
  deploy(slug: string, version: number): Promise<WebScriptInfo>;
}
interface Utils { replay: ReplayUtils; earlyAccess: EarlyAccessUtils; webScripts: WebScriptsUtils }
interface Capabilities { replay?: "read"; earlyAccess?: "read" | "write"; webScripts?: "read" | "deploy" }
```

The browser bridge types live in the new package `packages/web-script-types` (`@ket/web-script-types`), published with `@ket/js`:

```ts nocheck planned browser bridge types (R-43): packages/web-script-types/index.d.ts with #482
declare module "@ket/web" {
  type Json = string | number | boolean | null | Json[] | { [k: string]: Json };
  export interface KetBridge {
    capture(event: string, props?: Record<string, Json>): void;
    readonly user: { readonly distinctId: string; readonly appUserId: string | null; readonly isIdentified: boolean; readonly props: Readonly<Record<string, Json>> };
    readonly flags: {
      get<T extends Json>(key: string, fallback: T): T;
      variant(key: string): string | null;
      onChange(cb: (keys: string[]) => void): () => void;
    };
    readonly computed: { get<T extends Json>(key: string): Promise<T | null> };
    call(script: string, path: string, init?: RequestInit): Promise<Response>;
    readonly consent: { has(purpose: "analytics" | "marketing" | "personalization" | "replay" | "ai_logging"): boolean };
    readonly storage: Pick<Storage, "getItem" | "setItem" | "removeItem">;
    readonly script: { readonly id: string; readonly slug: string; readonly version: number; readonly env: string };
    log(level: "debug" | "info" | "warn" | "error", ...args: unknown[]): void;
  }
  export const ket: KetBridge;
}
```

The `@ket/js` public types (02 §14.3) gain `replay` (`start`, `stop`, `flush`, `status`, `url`) and `earlyAccess` (§18) and the `init` options `replay?: boolean` and `nonce?: string` (exists for UI Kit).

## 27. SDK size budgets (02 §14.4, `scripts/ci/sdk-size.mjs`)

New lines, each a row in `scripts/ci/sdk-size.mjs` added by its build row:

| Line | Budget | Row |
|---|---|---|
| + replay loader (inside the core budget) | ≤ 0.4 KB gz | #471 |
| + replay recorder (lazy, `@rrweb/record` 2.3.1) | ≤ 45 KB gz **[verify against the 2.3.1 record build]** | #471 |
| + replay network and console (lazy) | ≤ 4 KB gz | #472 |
| + web vitals attribution (lazy, `web-vitals` 6.2.3) | ≤ 5 KB gz **[verify]** | #479 |
| + web scripts loader (lazy) | ≤ 2.5 KB gz | #482 |
| + early access (lazy) | ≤ 1 KB gz | #486 |
| Mobile replay | Android ≤ 80 KB added to the AAR; iOS ≤ 250 KB arm64 **[verify]**; Flutter and React Native ≤ 60 KB each | CI size report (#473, #474) |

The core budget (16 KB gz) does not change; the replay loader fits in it.

## 28. Test plan (fakes, emulators and fixtures only)

- **Ingest and storage.** Envelope parsing of `ket.replay_segment` (valid, truncated gzip, oversize, bad summary bounds, missing consent bit 3, quota `429`); WAL crash between spool and insert replays once (dedupe on `(recording_id, seq)`); objects encrypted at rest; the three tables on ClickHouse, DuckDB and Doris through the shared suite with ch-row-policy green; `replay_recordings` aggregates equal across backends for a fixture of 1000 segments.
- **Retention and DSR.** Expired recordings lose objects and rows; kept recordings survive until `kept_until`; orphan sweep; DSR erase by distinct id removes objects, rows, comments and enrollments on all three backends; export contains segments; the suppression watermark drops late segments.
- **Web recorder** (Playwright on fixture pages): masking defaults (no input value, no text, blocked media leave the page: asserted on the uploaded payloads), unmask and block selectors, sensitive inputs always masked; sampling by session bucket; minimum duration drops short sessions; each trigger kind with a 30 s buffer (the uploaded recording starts ≤ `buffer_s` before the trigger); consent withdrawal discards the buffer; `pagehide` flush; SPA URL triggers; multi-tab; `size-limit` lines.
- **Network and console.** Header allowlist and the never-recorded headers; body capture only on `body_urls` with built-in and custom key redaction; `ket-request-id` captured; console levels and limits; server PII pass on summary rows.
- **Mobile.** Android: Robolectric and instrumented tests for wireframe frames, screenshot masking (pixels inside masked bounds are solid), triggers, buffer and OkHttp capture on an emulator. iOS, Flutter and React Native packages: unit tests with a mock envelope endpoint for frames, masking and transport (each runs only when its opt-in toolchain is installed, owner rule).
- **Player.** Vitest with recorded fixture segments (web and both mobile modes): seeking, skip inactivity, markers from summaries, network panel with a `req_` link; Playwright screenshot reviews.
- **Links.** Each row of §6 resolves both ways on fixture data, including `ai_requests.session_id` from `@ket/js/ai` and the `ket-session-id` header, and request-trace `replay` links.
- **Heatmaps.** Click, rage and dead layers from `heatmap_points` (new type and `screen`); scroll histogram from `$pageleave`; clickmap selector derivation goldens from `$elements_chain` fixtures and matching inside a rebuilt snapshot; the backdrop iframe runs no script (a fixture snapshot with an inline script does not execute); mobile heatmaps per screen; three backends.
- **Vitals.** The attribution chunk against the `web-vitals` test pages: one `$web_vitals` per view, attribution properties present, masked targets masked; SPA views keep `vitals.ts` values with target fields; queries per page and attribution on three backends; alert rules fire and resolve per page with `min_samples`, `top_n` and regression mode on fixtures.
- **Web scripts.** Compile goldens (TS errors, esm.sh import pinned and bundled, CSS split, budget error, `kex_mixed_scope`, bridge import refused when off); deploy, rollback, enable, disable and kill switch reach an open fixture page within 5 s through the stream; Playwright on a page with a strict CSP nonce and Trusted Types: SRI on loads, a tampered file fails SRI and reports `sri`, nonce off fails as expected; page terms re-evaluated on SPA routes; server terms with profile fill; flag gating loads and unmounts on flag change; `ket.call` reaches a `pk_verified` route and is refused by an `sk` route; errors become crash events with the version release and symbolicated frames; auto-disable fires on a fixture error rate; preview token works only for the previewing browser.
- **Early access.** Step 5a in the Elixir evaluator, flags-core and the Go, Elixir and Python local evaluators against shared vectors (the `packages/flag-vectors` set gains early access cases: opt-in, opt-out forced off, GA ignores opt-out, disabled flag stays off, prerequisite fails first, override wins); local sets within and above `local_set_max` (locality switches to `server`); enrollment through `pk` changes the returned flags in one call; identity merge carries enrollments; waitlist auto-enroll and notifications through a fake channel with preference and consent rules; experiments exclude `EARLY_ACCESS` exposures; stale detection rules; stats on three backends; SDK API tests per SDK against a mock edge.
- **Scripts.** `utils.replay`, `utils.earlyAccess` and `utils.webScripts` with capability refusals; plan-types and hooks-dts green after the types land.
- **Dashboard.** Vitest with the mocked API for the replay list filters, player panels, settings relaxation flow, heatmap layers, web script editor and toggles, early access board and editor; screenshot reviews.

## 29. Docs (markdown, R-4)

- `docs/guides/session-replay.md`: enabling, privacy defaults and masking attributes, sampling, minimum duration, triggers and the pre-buffer, network and console capture with redaction, consent, retention and keep, quotas and storage estimates, links, DSR.
- `docs/sdks/replay.md` and a replay section per SDK guide (web, Android, and the standalone iOS, Flutter and React Native packages), with masking APIs and size budgets.
- `docs/guides/heatmaps.md`: layers, backdrops, page groups, mobile heatmaps.
- `docs/guides/web-vitals.md`: metrics, attribution properties, page groups, p75 alerts with examples.
- `docs/guides/web-scripts.md`: editor, compile and imports, versions and rollback, the six toggles, CSP and SRI setup, the bridge API, errors and auto-disable, preview.
- `docs/guides/early-access.md`: stages, flags and evaluation (step 5a, locality), waitlists and notifications, SDK APIs per SDK, building your own UI (examples for React, plain JS and Android), stats, surveys and feedback.

## 30. Risks and open questions (defaults chosen)

Risks

- Replay can capture special-category or children's data. Mitigation: mask-everything defaults enforced on the client, relaxations behind `compliance:admin` with audit, consent bit 3, children's mode off-switch, short default retention.
- Replay is the largest storage user. Mitigation: sampling and triggers default to recording nothing until configured, per-day quotas, the projected storage on the settings page, day-prefix deletion.
- The rrweb recorder costs ~45 KB on pages that record. Mitigation: loaded only for sessions in sample or with triggers, never in the core.
- Web scripts run arbitrary JS on the customer's pages. Mitigation: trusted authors (R-1), deploy permission and production approvals, SRI, CSP nonce, kill switch, auto-disable, preview before deploy.
- Early access opt-ins can push a flag to server locality. Mitigation: opt-in sets in the local payload up to 10 000 units, and the flag page says when the limit is crossed.

Open questions (owner), with the defaults this plan implements

1. A recording is per tab (or app process) within a session, with its own `rpl_` id; the player groups a session's tabs.
2. Segments carry a client-computed summary; the server indexes from it and never decompresses on the hot path.
3. Segment downloads go through an audited Op, not presigned URLs.
4. Replay settings are off per env; `sample_rate` defaults to 0 and triggers to errors only, so enabling replay records error sessions with a 30 s buffer until an admin raises sampling.
5. Mobile defaults to wireframe mode; screenshots are a privacy relaxation.
6. Network capture is on (URLs, methods, status, timing) when replay is on; headers and bodies are off; console is off by default and a relaxation (06 §4).
7. Mobile heatmaps per screen are added (they were Later in 02 §3.1), drawn over recording frames.
8. Heatmap backdrops come from recording snapshots by default; live iframes are opt-in per env; uploads are allowed.
9. Recordings can be kept up to 365 days ("Keep") and commented on at a timestamp; exports need `data:export`.
10. Web vitals attribution is on by default; the load view uses `web-vitals` 6.2.3 attribution, SPA views keep Ket's own measurement with target fields.
11. Page groups collapse id-like path segments by default and accept custom patterns; vitals, heatmaps and alerts share them.
12. p75 alerts need 100 samples per window by default, evaluate every 5 minutes, and can fan out to the top 20 pages.
13. Web scripts live in the dashboard and app DB (with Ops), not in the project git repo; npm imports are bundled at compile through esm.sh.
14. Web script toggle defaults: SRI on, bridge off, CSP on, flags off, KEX off, errors on; KEX terms split into page terms (browser) and server terms (bootstrap), and mixed terms are refused.
15. Web scripts get preview links, auto-disable on error rate (opt-in) and production deploy approvals.
16. Early access opt-ins live in the User Store (`$early.<key>`); an explicit per-user override still wins; opt-outs force off during alpha and beta; GA ignores opt-outs.
17. Linked flags must bucket by user and be `client_visible` for public features; opt-in sets up to 10 000 units ship in the local evaluation payload.
18. `EARLY_ACCESS` exposures are excluded from experiment and guarded-rollout analysis.
19. Waitlist users are auto-enrolled at release by default and notified through the G channels under the new preference category `product_updates`.
20. Early access SDK APIs ship in every v1 SDK now and in iOS, React Native and Flutter with their SDK rows.
21. New permission resources `replay`, `web_scripts` and `early_access`; no new hook families (scripts use `events.trigger` on the new internal events).
22. Rows #470–#490 do not join the v1 release gate (#128), as the K rows do not: milestone M is built after K and L.
