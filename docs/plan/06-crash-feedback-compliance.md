# 06: Crash reporting, feedback, session replay, legal compliance

Status: draft v2 · 2026-11-20 · owner: principal engineer · updated to the owner answers in 10-decisions Part 2 (R-1..R-6, OD-01..OD-88), which override anything below.
Scope: `Ket.Crashes`, `Ket.Feedback`, `Ket.Replay` (design only, tier "later", OD-10), `Ket.Compliance`, plus the compliance parts of `Ket.Audit`. Follows `01-architecture.md` (§15 naming, §16 glossary, §11 budgets). Interfaces this file needs from other subsystems are listed in §9 and are not designed here.

Deployment model (R-1): Ket is self-hosted only. One owner per install; every dashboard member and script author is a trusted admin. End users of the customer's app (public-key traffic: SDKs, widgets, Sentry SDKs, minidumps) stay untrusted, and every protection against them in this file stays. Compliance here means **the self-hoster's compliance as data controller** (or processor for its own customers): Ket provides controls and markdown templates, not vendor certifications. Tiers are only **v1** and **later** (R-2). Every Op in this file is reachable through the secret-key app REST API (R-3).

Markers: **[added]** = not in the owner's spec, added for competitive parity. **[verify]** = a fact to re-check before code depends on it. **[spike C-Sn]** = a time-boxed experiment in this plan (§8). Nothing in this file is legal advice. Every "legal" statement describes what the product must make possible. Self-hosters stay responsible for their own legal basis and notices.

---

## 0. Decisions at a glance

| # | Decision | Choice | Why |
|---|---|---|---|
| C1 | Crash/feedback/attachment transport | The **Sentry envelope wire format** (newline-delimited JSON headers with length-prefixed payloads), used both for Ket's own item types and for Sentry SDK compatibility | A proven, documented framing ([spec](https://develop.sentry.dev/sdk/data-model/envelopes/)). One parser serves Ket SDKs and every existing Sentry SDK (platform coverage for free). |
| C2 | Symbolication engine | Our own Rust sidecar **`ket-symbolizer`** built on getsentry's `symbolic` crates (MIT) and the `proguard` crate (BSD-3-Clause). It runs under MuonTrap and is called over a UDS, the same pattern as workerd. | Symbolicator is **FSL-1.1-MIT, which forbids "Competing Use"** ([LICENSE](https://github.com/getsentry/symbolicator/blob/master/LICENSE.md)), and Ket competes with Sentry, so we cannot ship it. `symbolic` is MIT ([repo](https://github.com/getsentry/symbolic)) and `proguard` is BSD-3 ([Cargo.toml](https://docs.rs/crate/proguard/5.10.3/source/Cargo.toml)). We use a sidecar rather than a NIF because minidumps arrive from end-user devices (untrusted) and debug files can be malformed or huge; parsing them must not be able to crash the BEAM. |
| C3 | Crash processing | It runs **after the WAL ack** in a bounded in-process pipeline on the receiving edge node. It is **not one Oban job per crash**: Oban on SQLite tops out around 500 jobs/s (01 §7.5), and crashes reach 5k/s. Oban is used only for artifact processing, reprocessing, alerts and DSR. | Keeps ingest p99 independent of symbolication. The WAL already provides durability. |
| C4 | Grouping | Deterministic fingerprint (§2.6). `issue_id` is derived from `(env_id, grouping_version, fingerprint)` as a **UUIDv8**, so the hot path needs no lookup. Merges go through a small ETS map. | No synchronous DB call, no create race. Accepted deviation from the UUIDv7 rule (ADR-03). |
| C5 | Feedback store | The app DB `feedback` table is the source of truth (workflow state). A ClickHouse mirror `feedback_texts` serves search, analytics and AI clustering. | The app DB forbids full-text search (01 §5.3). Feedback volume is low. |
| C6 | Consent | Purposes are a bitmask carried on every SDK payload and **enforced again at the edge**. Modes are `opt_in`, `opt_out`, `cookieless` and `auto` (decided by region; the default, OD-20). Cookieless is never a default; `auto` maps the EEA to `opt_in` (OD-21). GPC is honored by default. | Defense in depth: the server never trusts that the SDK behaved. |
| C7 | PII at ingest | `Ket.Compliance.PII`: a pure-Elixir binary pre-scan plus validators (Luhn, mod-97, …). Actions are redact, hash, drop or flag. It runs in `Ket.Ingest.Enrich` before the WAL. | Data that never lands needs no deletion. Pure Elixir first, Rust NIF only if spike C-S2 fails. |
| C8 | DSR erasure | Coalesced **lightweight `DELETE`** per (env, table) every 15 min, which makes rows invisible within 1 h. A weekly `ALTER TABLE … APPLY DELETED MASK IN PARTITION` removes them physically within 30 days. An ETS erasure watermark at the edge drops late-arriving events, and a +24 h sweep catches stragglers. | Lightweight delete is a mutation that only masks rows; physical removal happens at merge time ([DELETE docs](https://clickhouse.com/docs/sql-reference/statements/delete), [APPLY DELETED MASK](https://clickhouse.com/docs/sql-reference/statements/alter/apply-deleted-mask)). |
| C9 | DSR coverage | Every store that holds user-linked data implements the `Ket.Compliance.DSR.Store` behaviour. A CI test fails if any CH table or app-DB table with subject columns is neither registered nor explicitly exempt. | Coverage holds by construction instead of by memory. |
| C10 | Object storage encryption | `Ket.Storage.Encrypted`: chunked AES-256-GCM with a per-env data key, wrapped by the env-var keyring or a KMS/Vault KEK (both v1, OD-25). Deleting the env key crypto-shreds its objects, backups included. | Backups cannot be edited, but they can be made unreadable. |
| C11 | Session replay | rrweb-based, privacy-masked by default, segments in object storage with a CH index. Tier **later** for web and mobile (OD-10), with the design ready here. | Biggest storage cost in the product. |

---

## 1. Feature inventory and tiers

Every server-side capability below (reads, workflow actions, settings, DSR, exports) is an Op in the shared registry, so scripts, the dashboard, MCP/agent and the secret-key app REST API all reach it (R-3, ADR-31; Op list in §2.13 and §7). Nothing is script-only or dashboard-only. SDK-side pieces (capture, widget, banner) are client code that calls those same endpoints.

| Area | Feature | Tier | Notes |
|---|---|---|---|
| Crash | Error/exception capture: browser JS, Node/Bun/Deno/Workers, React error boundary | v1 | `@ket/js`, `@ket/react` |
| | Python, Go, Elixir/Erlang (Logger handler) server SDKs **[added]** | v1 | Elixir SDK is cheap for us and good dogfooding |
| | **Sentry SDK compatibility** (DSN points at Ket; envelope ingest) **[added]** | v1 | Covers every platform Sentry supports, including iOS and Android, before the native SDKs land (OD-11) |
| | Android (Kotlin, incl. ANR) native SDK | v1, built first (OD-11) | Native crash capture via a vetted library (§2.1) |
| | iOS (Swift) native SDK | v1, built after Android (OD-11) | |
| | Android NDK / desktop native minidumps, Unity/Unreal | later | Server side ready in v1 (minidump processing) |
| | OpenTelemetry exception events ingest **[added]** | later | OTLP logs/spans with `exception.*` attributes |
| | Stack traces with source context, in-app detection | v1 | |
| | JS source maps (upload via CLI, debug IDs) | v1 | |
| | Bundler plugins (Vite, webpack, Rollup, esbuild via unplugin) **[added]** | v1 | Auto debug-ID injection plus upload |
| | Source map fetch from public URLs (opt-in) **[added]** | v1 | Through `Ket.Egress` SSRF guard: the URL comes from end-user crash payloads, so the guard stays on even though admin connectors may reach private networks (OD-29) |
| | dSYM / ELF / PDB / Breakpad native symbolication | v1 | `ket-symbolizer` |
| | ProGuard/R8 deobfuscation | v1 | |
| | Minidump processing (stackwalk + CFI) | v1 | |
| | Grouping/fingerprinting, SDK fingerprint override | v1 | |
| | Server-side fingerprint rules and stack-trace (in-app) rules **[added]** | v1 | |
| | Merge / unmerge issues **[added]** | v1 (merge) / later (unmerge) | |
| | Similar-issue suggestions (embeddings) **[added]** | later | |
| | Issues workflow: assign, resolve (now / in release / next release), ignore (forever / until count / until date / until users), comments, activity | v1 | |
| | Regressions (auto-reopen) | v1 | |
| | Ownership rules (path/URL/tag → member) **[added]** | v1 | |
| | External tracker links (GitHub, Linear, Jira) **[added]** | v1 | |
| | Releases, deploy markers, semver ordering | v1 | |
| | Release health: crash-free sessions/users, adoption | v1 | |
| | Suspect commits **[added]** | v1 (R-32) | from release commits imported from a linked forge (14 §5) |
| | Breadcrumbs (SDK ring buffer) + **last analytics events before the crash** **[added]** | v1 | Ket already has the events |
| | **Flags active at crash time** (from flag exposures in the session) **[added]** | v1 | A differentiator |
| | Attachments | v1 | Object storage |
| | Priority 1–5 (`crash.report` hook `ctx.setPriority`) | v1 | 5 = most urgent (OD-06) |
| | `crash.report` JS hook (sync; `crash.report.background` async, R-5) | v1 | Owned by the scripting plan; ctx defined here |
| | Built-in alert rules: new issue, regression, frequency, users affected, priority ≥ n | v1 | |
| | Channels: Discord, Slack, email, generic signed webhook | v1 | Channels are shared with `Ket.Alerts` |
| | PagerDuty Events v2 (trigger + auto-resolve), MS Teams **[added]** | v1 | |
| | Inbound filters (browser extensions, localhost, legacy browsers, message regex, release) **[added]** | v1 | |
| | Client-side sampling, per-env crash rate limits, spike protection **[added]** | v1 | Protects the install from end-user floods on public keys; not a quota |
| | Reprocessing after a late artifact upload **[added]** | v1 | |
| | `$crash` slim event into `events` (cohorts like "users who crashed") **[added]** | v1 | |
| Feedback | In-app feedback API (`/i/v1` envelope item) | v1 | |
| | Feedback widget (vanilla + React), screenshot, annotate, blur | v1 | |
| | Crash report dialog ("tell us what happened") **[added]** | v1 | Links to `crs_` |
| | Linking to session, crash/issue, AI conversation/message, event | v1 | |
| | Feedback inbox: status, assignee, tags, priority | v1 | |
| | AI triage: category, sentiment, urgency, language, summary **[added]** | v1, **off by default** (OD-28) | Uses the self-hoster's provider through `Ket.AI.Proxy` |
| | AI clustering + cluster summaries + link cluster → issue **[added]** | v1, off by default (needs triage on) | |
| | Satisfaction estimates stored as `source = estimated` feedback (heuristic, learned model, LLM judge) and prefilled `<AIFeedback>` widget | v1 (OD-12) | Owner-listed. Estimator owned by the AI plan |
| | Surveys: NPS, CSAT, CES, open text, targeting via flags/cohorts **[added]** | v1 | |
| | Feedback → webhook / Slack / issue tracker **[added]** | v1 | |
| Replay | Web session replay (rrweb), privacy masking, replay-on-error buffer **[added]** | later (OD-10) | Design in §4 |
| | Replay linked from crash/feedback at the timestamp | later | |
| | Mobile replay (wireframe/screenshot) **[added]** | later (OD-10) | |
| Compliance | Consent states in SDKs, server-side enforcement | v1 | |
| | Consent mode `auto` by region as the default (OD-20) | v1 | EEA → `opt_in`; cookieless is never a default (OD-21) |
| | Cookieless mode (no device storage, daily-rotating server hash) | v1 | Opt-in per env |
| | GPC honor (`navigator.globalPrivacyControl`, `Sec-GPC`) | v1 | Required for CCPA |
| | IAB TCF v2.2 / Google Consent Mode v2 signal consumption **[added]** | v1 | Read only; Ket is not a TCF vendor |
| | Cookie banner component (vanilla web component + `@coss`-style shadcn registry item) | v1 | |
| | Consent proof ledger (`consent_records`), kept pseudonymized 5 years after erasure (OD-22) **[added]** | v1 | |
| | IP anonymization (drop / truncate / full), geo precision, UA reduction | v1 | |
| | PII detection and redaction at ingest, custom detectors, review queue | v1 | |
| | PII masking in reads for members without `pii:read` (OD-26) | v1 | §5.4.3 |
| | Retention policies per data type, CH TTL, object purge | v1 | |
| | Legal hold **[added]** | later | |
| | DSAR: export (access/portability) and erase across CH, app DB, object storage, AI logs | v1 | |
| | DSAR: object/restrict (suppression list), rectify | v1 | |
| | DSAR self-service API with `ket_sk_` plus completion webhook **[added]** | v1 | |
| | Completion certificate per DSR **[added]** | v1 | |
| | Data residency | v1 (docs) | Residency = where the self-hoster deploys; checklist in the compliance guide (§5.7) |
| | Encryption at rest (secrets, sensitive objects) and in transit | v1 | |
| | Key management: env-var keyring default, KMS/Vault option (OD-25) | v1 | §5.8 |
| | Per-env crypto-shredding (env deletion) | v1 | |
| | Audit log: mutations, sensitive reads, export | v1 | Base table in 01 |
| | Tamper-evident audit checkpoints, SIEM streaming (S3/webhook) **[added]** | v1 | |
| | Access reviews (members, keys, last use) **[added]** | v1 | |
| | AI: prompt-logging modes and opt-out, AI disclosure, agent provenance | v1 | |
| | Children's data mode (env and per-user) | v1 | |
| | ADMT/automated-decision inventory for scripts and flags **[added]** | later | CPPA ADMT rules apply from 2027-01-01 |
| | Self-hoster compliance kit (markdown in the repo, R-4): TOMs generated from controls, DPA/Art 28 template for self-hosters that act as processors, subprocessor list generated from configured providers, RoPA/DPIA templates, privacy-notice generator **[added]** | v1 | §5.13 |
| | Compliance center UI + evidence export | v1 | |

Open questions
- None. Mobile crash reporting is Sentry-SDK compatibility in v1, then the Android native SDK, then iOS (OD-11).

Risks
- Sentry compatibility invites "drop-in replacement" expectations (performance traces, profiles, check-ins). We accept `event`, `attachment`, `session(s)`, `feedback`/`user_report` and `client_report` items. Other item types are counted and dropped with an `unsupported_item` client report.

---

## 2. Crash reporting

### 2.1 Capture per platform

| Platform | Package | Capture mechanism | Tier |
|---|---|---|---|
| Browser | `@ket/js` (crash module lazy-split from core) | `window.onerror`, `unhandledrejection`, `console.error` (opt-in), `ReportingObserver` (deprecations, CSP), wrapped `fetch`/XHR for HTTP-error breadcrumbs | v1 |
| React | `@ket/react` | `<KetErrorBoundary fallback>` plus React 19 `onUncaughtError`/`onCaughtError` root options | v1 |
| Node / Bun / Deno | `@ket/js/node` | `process.on('uncaughtExceptionMonitor')`, `unhandledRejection`, framework middlewares (Express, Fastify, Hono, Next.js `instrumentation.ts`), source context read from disk | v1 |
| Workers (CF, Vercel Edge) | `@ket/js/workers` | wrapper around the `fetch`/`scheduled` handler, `ctx.waitUntil` flush | v1 |
| Python | `ket` (PyPI) | `sys.excepthook`, `threading.excepthook`, `logging` handler, ASGI/WSGI middleware | v1 |
| Go | `sdk-go` | `defer ket.Recover()`, `net/http` middleware, `errors.Unwrap`/`errors.Join` chains | v1 |
| Elixir/Erlang **[added]** | Hex `ket_sdk` | `:logger` handler (crash reports, `{:EXIT}`), Plug/Phoenix error handler, Oban telemetry | v1 |
| iOS (Swift) | `sdk-swift` | NSException + Mach exceptions + signals via KSCrash (MIT) **[verify license/maintenance; alt PLCrashReporter]**. Report written on crash, sent on next launch. | v1, after Android (OD-11) |
| Android | `sdk-kotlin` | `Thread.setDefaultUncaughtExceptionHandler`, ANR watchdog (main looper blocked > 5 s), `ApplicationExitInfo` (API 30+) | v1, first native SDK (OD-11) |
| Android NDK / desktop native | — | Crashpad/Breakpad minidumps uploaded as attachments | later |
| Anything else | any Sentry SDK | DSN → Ket (§2.2.3) | v1 |

Browser details **[added]**: the browser SDK listens with `addEventListener("error" | "unhandledrejection")` (handlers the app set keep working); `ket.captureException(err, props)` sends a handled crash (`props.tags`, `fingerprint`, `level`, `handled`; the rest in `extra`) and `ket.captureMessage` a `message` item; `Error.cause` chains become several exceptions, innermost first. `$active_flags` (05 §7.1) goes in `extra.$active_flags`, since `contexts` keeps only its named keys. The same crash (type, message, top frame) is sent at most once per 5 s and at most 30 per minute; the offline queue is 30 crashes in localStorage (only with consent to store, never with the user token, which is added to the envelope header at send for the crash's own user). React 19 roots get `onUncaughtError`/`onCaughtError` through `ketRootErrorHandlers(ket)` in `@ket/react`.

SDK rules (all platforms):

- Capture is **non-blocking**. Serialization happens off the main thread where the platform allows it. Mobile writes crash files on crash and sends them on next launch.
- Offline queue: up to 30 envelopes or 5 MB on disk, FIFO drop. A `client_report` item tells the server what was dropped.
- `beforeSend(event) => event | null` hook in the SDK, plus `sampleRate` (default 1.0) and `ignoreErrors: (string|RegExp)[]`.
- Identity on crashes follows consent (§5.3). With `analytics` denied, crashes are sent without `anonymous_id`/`app_user_id`, and the edge drops the IP.

Node / edge, as built **[added]**: one `uncaughtException` listener also sees unhandled rejections in Node's default mode (origin `unhandledRejection`); after capturing it prints the error and exits 1 once the crash is sent (at most 2 s), unless another listener exists. `unhandledRejections: "capture"` adds an `unhandledRejection` listener instead (the process keeps running). Server crashes carry the request scope's ids and request (method, path without query, user agent) and `extra.$active_flags` (flags read in the scope, else in the process, ≤ 50). Source context is off by default. Delivery keeps 30 envelopes in memory and reports drops in a `client_report` item. The Workers wrapper is `wrapFetch` in `@ket/js/edge` (`@ket/js/workers` is an alias entry).

### 2.2 Wire format

#### 2.2.1 Envelope framing (shared by Ket SDKs and Sentry SDKs)

Endpoint: `POST /i/v1/envelope` on the edge (port 8081). Auth is `Authorization: Bearer ket_pk_…`, `?api_key=`, or `dsn` in the envelope header. `Content-Encoding: zstd | gzip | br | identity`. Body `Content-Type: application/x-ket-envelope` (also accepts `application/x-sentry-envelope`).

Grammar (identical to Sentry's, [spec](https://develop.sentry.dev/sdk/data-model/envelopes/)):

```
Envelope = Header "\n" { ItemHeader "\n" Payload "\n" }      ; final "\n" optional
Header, ItemHeader = single-line UTF-8 JSON object, no embedded 0x0A
Payload = exactly ItemHeader.length bytes   (length REQUIRED for Ket SDKs; optional per Sentry spec → read to next 0x0A)
```

Byte example: a crash with one 10-byte attachment (`\n` = 0x0A):

```
7B 22 73 64 6B 22 3A ...                       {"sdk":{"name":"ket.js","version":"1.0.0"},"sent_at":"2026-11-20T10:00:00.000Z","consent":3}\n
                                               {"type":"ket.crash","length":4182,"content_type":"application/json"}\n
<4182 bytes JSON, §2.2.2>                      \n
                                               {"type":"attachment","length":10,"filename":"state.json","content_type":"application/json","attachment_type":"event.attachment"}\n
<10 bytes>                                     \n
```

Envelope header keys: `sdk {name, version}`, `sent_at` (RFC 3339; used for clock-skew correction), `dsn` (Sentry compatibility), `consent` (u16 bitmask, §5.3.2; **Ket extension**, absent → the env default mode decides), `event_id` (UUID; the crash id), `user_token` (**Ket extension**: the Ket user token of 01 §4.7; the edge verifies it and marks crash, feedback and session rows `identity_verified`; absent or invalid → stored unverified, never rejected).

Item types accepted:

| `type` | Payload | Max size (decompressed) | Handler |
|---|---|---|---|
| `ket.crash` | JSON §2.2.2 | 1 MiB | `Ket.Crashes.Ingest` |
| `ket.feedback` | JSON §3.2 | 64 KiB | `Ket.Feedback.Ingest` |
| `ket.session` | JSON `{sid, status, seq, started, duration_ms, errors, release, client}` | 4 KiB | release health |
| `attachment` | bytes | 20 MiB default (env-configurable ≤ 100 MiB); `attachment_type: event.minidump` ≤ 100 MiB | spooled, then `Ket.Storage` |
| `client_report` | JSON (dropped counts by reason) | 16 KiB | metrics only |
| `event` (Sentry) | Sentry event JSON | 1 MiB | `Ket.Crashes.SentryCompat.normalize/1` → `ket.crash` |
| `session`, `sessions` (Sentry) | Sentry session / aggregates | 64 KiB | mapped to `ket.session` |
| `feedback`, `user_report` (Sentry) | Sentry feedback | 64 KiB | mapped to `ket.feedback` |
| anything else | — | — | skipped, counted in `ket_crash_unsupported_items_total` |

Envelope limits: 25 MiB compressed / 120 MiB decompressed per request. A decompression-ratio guard aborts above 100:1 (zip-bomb protection). The streaming parser never holds more than 1 MiB of any item in memory: attachment items are streamed straight to the WAL blob spool (§2.3).

Why not KPK: crashes are rare, nested and large. KPK (ingest plan) optimizes many small flat events. KPK MAY carry an opaque `envelope` item (zstd bytes of an envelope) so a batching SDK can piggyback a crash. That is a cross-dependency, not a requirement.

#### 2.2.2 `ket.crash` item JSON (SDK → edge)

```jsonc
{
  "event_id": "0193f1c2-…",            // UUIDv7 from the SDK; dedupe key
  "timestamp": 1763632800123,           // epoch ms (client clock; corrected with sent_at)
  "platform": "javascript",             // javascript|node|python|go|cocoa|java|native|elixir|other
  "level": "error",                     // debug|info|warning|error|fatal
  "handled": false,
  "release": "web@1.4.2", "dist": "a1b2c3",
  "client": "web",                      // client slug; must match the key's bound client if one is bound
  "fingerprint": ["{{ default }}", "checkout"],   // optional override
  "exception": [                        // innermost (cause) first, outermost last (Sentry order)
    { "type": "TypeError", "value": "x is undefined",
      "mechanism": { "type": "onerror", "handled": false },
      "stacktrace": { "frames": [       // oldest call first, crashing frame last
        { "abs_path": "https://app.example.com/assets/index-4f9a.js", "function": "e",
          "lineno": 1, "colno": 18342, "in_app": true,
          "debug_id": "c941d872-…" } ] } }
  ],
  "message": null,                      // for captureMessage
  "threads": [],                        // native: [{id, name, crashed, stacktrace}]
  "debug_meta": { "images": [ { "type": "macho", "debug_id": "…", "code_file": "…", "image_addr": "0x1000", "image_size": 4096 } ] },
  "breadcrumbs": [ { "ts": 1763632799000, "type": "http", "category": "fetch", "level": "info",
                     "message": "GET /api/cart 500", "data": { "status": 500 } } ],   // ≤ 100
  "contexts": { "os": {…}, "browser": {…}, "device": {…}, "app": {…}, "runtime": {…}, "trace": { "trace_id": "…" } },
  "tags": { "route": "/checkout" },     // ≤ 50, key ≤ 32 B, value ≤ 200 B
  "extra": { },                         // ≤ 16 KiB serialized
  "request": { "method": "POST", "url": "…", "headers": { } },   // Cookie/Authorization stripped at edge regardless
  "user": { "app_user_id": "u_123", "anonymous_id": "a_…" },      // subject to consent
  "session_id": "…", "ai": { "conversation_id": "…", "message_id": "…" }  // optional links
}
```

Normalization at the edge (`Ket.Crashes.Normalize`, pure, < 50 µs for a 5 KB event):
- Truncation: `exception` ≤ 10, frames ≤ 250 per stack (keep 50 oldest + 200 newest), strings ≤ 8 KiB.
- Clock-skew correction: `ts = received_at - (sent_at - timestamp)` when `|skew| > 60 s`.
- `client` resolution: key binding wins over the payload. `platform` is cross-checked against the client's `platform`.
- **PII scrub** (`Ket.Compliance.PII.scrub/3`, §5.4) runs on `exception[].value`, `message`, breadcrumb `message`/`data`, `extra`, `request.url` query, request headers and `tags`.

#### 2.2.3 Sentry SDK compatibility [added, v1]

- DSN given to customers: `https://<ket_pk_…>@<edge-host>/i/v1/sentry/<n>` where `<n>` is a per-env numeric alias (`environments.settings.sentry_project_number`). Sentry SDKs then POST to `/i/v1/sentry/api/<n>/envelope/` (and legacy `/store/`), with auth in `X-Sentry-Auth: Sentry sentry_key=…` or `?sentry_key=`. **[verify that major SDKs (JS, Python, Cocoa, Android, .NET) accept a non-hex 37-char key and a path prefix in the DSN; fallback: issue a 32-hex alias key mapped to the pk]**
- `Ket.Crashes.SentryCompat` maps Sentry event fields to `ket.crash` (fields are largely 1:1 by design), `user.id` → `app_user_id`, `environment` tag → kept as tag (Ket env comes from the key), `exception.values[]` → `exception[]`.
- The response mirrors Sentry's (`{"id": "<event_id>"}`). Rate limiting returns `429` with `X-Sentry-Rate-Limits` so SDKs back off correctly.
- As built (Milestone E): verified. The JS (node, browser), Python, Go and .NET SDKs accept the `ket_pk_` key and the path prefix (recordings in `server/test/fixtures/sentry`); whether Cocoa and Android do is not verifiable here. CI (`sentry-sdk` job) sends live errors with `@sentry/node` 11.11.0, `sentry-sdk` 2.74.0, `sentry-go` v0.50.0 and `Sentry` (NuGet) 6.12.1 to a composed Ket and waits for each event id in `crash_occurrences`. Cocoa (8.40.0 shape) and Android (7.20.0 shape) are covered offline by hand-built envelopes for errors, attachments and sessions (no macOS runners or emulators, owner ruling).

### 2.3 Edge ingest path

```
POST /i/v1/envelope
 → Ket.Keys.authenticate_public (ETS)                    ≤ 5 µs
 → Ket.Ingest.RateLimit (crash bucket per env; default 1k crashes/s, burst 5k)
 → Ket.Crashes.Envelope.stream_parse (Bandit body chunks; zstd/gzip streaming inflate)
     ├─ JSON items: decode (Jason) → Normalize → Compliance.Consent.enforce → PII.scrub
     │              → Compliance.Suppression.drop?  (DSR watermark, §5.6.5)
     └─ attachment items: stream to WAL blob spool  wal/blobs/<seg>/<att_id>  (fsync with group commit)
 → Ket.Ingest.WAL.append(:crash_raw, record)              group-commit fsync
 → 200 {"id": "<event_id>"}   (Sentry shape)  | Ket SDK: {"accepted": n}
 → in-memory handoff to Ket.Crashes.Pipeline (local node)
```

- The crash WAL stream is `crash_raw`. A record is the normalized event (term_to_binary, zstd) plus attachment spool references. The pipeline checkpoints the WAL only after the final CH rows are durably inserted (§2.4), so a node crash replays the crash. Dedupe uses `event_id` (the CH insert dedup token plus a 10-minute in-memory Bloom filter of `event_id`s per env for SDK retries).
- Blob spool: attachments are fsynced into the WAL dir before the ack, then uploaded to `Ket.Storage` by the pipeline (key `org/prj/env/attachments/yyyy/mm/att_…`, or `crash-dumps/…` for minidumps). The spool is capped at `KET_CRASH_SPOOL_MAX_BYTES` (default 5 GiB), above which attachments get `413`-style per-item drops (recorded via `client_report`) while the crash itself is still accepted.
- **[added]** Per-environment attachment limits: `attachment_max_bytes` (default 20 MiB) and `minidump_max_bytes` (default 100 MiB), each 0..100 MiB, stored in the environment's `settings.crashes` and cached per edge node for 10 s (cleared over PubSub on change). Ops `crash_settings.get` (`crashes:read`) and `crash_settings.update` (`crashes:admin`). An item over its limit is skipped as `item_too_large`.
- **[added]** Spool janitor: until the pipeline uploads attachments (#89), `Ket.Crashes.Janitor` (an edge role process, since the spool is local disk) deletes spooled files older than `KET_CRASH_SPOOL_RETENTION_S` (default 7 days) every 10 minutes and releases their bytes, so the cap frees instead of dropping every later attachment; it emits `[:ket, :crashes, :spool]` (`bytes`, `files`). Op `crashes.spool_status` (org-scoped, `instance:read`) returns each edge node's usage, cap, file count, oldest file and retention.
- **[added]** Raw occurrence reads before grouping (#87): `crashes.list` (newest first, filters time range / platform / level / release, `limit` ≤ 200 + `after` → `next` cursor) and `crashes.get` (one occurrence with its normalized `payload`), both `crashes:read`, reading `crash_occurrences FINAL`. Without `pii:read`, `distinct_id` and the payload's `user` ids are null.
- `$crash` slim event `{crash_id, issue_id, exception_type, handled, level, release}` is appended to the `events` WAL after grouping (in the pipeline, not at the edge).

### 2.4 Processing pipeline (`Ket.Crashes.Pipeline`)

A bounded consumer per edge node (it is plain processes: `Task.Supervisor` + a demand counter, no GenStage dependency needed). Default max in-flight is 256 crashes per node (`KET_CRASH_PIPELINE_INFLIGHT`, sized for the 4 vCPU / 8 GB reference node, OD-39). When full, the pipeline stops pulling from the WAL; the WAL keeps accepting (disk-bound), so ingest latency is unaffected.

Per crash:
1. **Needs symbolication?** It does if any frame has `debug_id`, or if `platform ∈ {javascript}` with minified frames (heuristics: `colno > 0` and line ≤ 5, or a known artifact for `release + abs_path`), or `platform ∈ {cocoa, native}` with `instruction_addr`, or `java` with obfuscated class names and a ProGuard UUID in `debug_meta`.
2. If yes, `Ket.Crashes.Symbolicator.symbolicate(event, deadline: 30_000)`. This picks a node with role `jobs` (local if present) via `Ket.Cluster.call(:jobs, {env_id, release}, …)`. Routing by `(env_id, release)` hash keeps the caches for one release warm on one node. On timeout or failure: keep the unsymbolicated frames, set `symbolication = failed`, and store `raw_payload` for reprocessing.
3. **Grouping** (§2.6): fingerprint → `issue_id` (deterministic, then the merge map).
4. **Issue upsert (async)**: if `issue_id` is not in the node-local Cachex `known_issues` (TTL 1 h), send `{:seen, issue_id, first_seen_meta}` to `Ket.Crashes.IssueWriter`. That is a per-node coalescing writer: every 250 ms it runs one tx with `INSERT … ON CONFLICT DO NOTHING` for new issues and `UPDATE issues SET last_seen_at = max(...), times_seen = times_seen + n` for touched ones. Writes per tx ≤ 500 rows; if the coalescing window holds more, it splits.
5. **Issue state check**: `Ket.Crashes.IssueState.get(issue_id)` (Cachex, TTL 60 s, invalidated on PubSub `iss:<env_id>`). If `resolved` and the regression criteria hold (§2.7.2), emit `{:regressed, issue_id, release}` to IssueWriter (status → `unresolved`, `regressed_at`, activity row).
6. **Default priority** (§2.9.2).
7. **`crash.report` hook** if the env has an active deployment for it (ETS bitmap check, as for events). It is a **sync** hook (R-5): invoked through `Ket.Scripts.invoke/3` and awaited by the pipeline with a 5 s deadline, because its effects change the stored row and the alerts. The pipeline runs after the WAL ack, so "sync" never blocks the SDK request. On timeout or error the defaults are kept. A script that registers `crash.report.background` instead gets the async variant: it is invoked after step 9, does not delay the row or alerts, and its `crash.*` effects are rejected at deploy (a warning names `issues.update` through the bridge as the way to change the issue afterwards). The same rule applies to `crash.issueCreated` / `crash.regressed`.
8. **Apply effects** (sync variant only): priority, tags, assignee, `skipAlerts`.
9. Append the final `crash_occurrences` row (and the `object_refs` rows for attachments) to the CH batchers. Append `$crash` to events.
10. **Alerts** (§2.10): evaluate the compiled rules (ETS snapshot) against `{occurrence, issue_state, counters}`.
11. Checkpoint the WAL offset once batcher flush ack covers this record. The batcher tracks the WAL ranges it carries, the same mechanism as 01 §6.3.

Ordering: per issue there is no ordering guarantee across nodes. Regression detection and "new issue" alerts are idempotent through the IssueWriter (`ON CONFLICT DO NOTHING ... RETURNING` tells whether this node created the row; only the creator fires `new_issue`). Alert dedupe is in Oban `unique` (§2.10).

Reprocessing [v1]: on artifact upload, `Ket.Crashes.Jobs.Reprocess` (Oban `symbolicate` queue, unique per `{env, release}`) selects `crash_occurrences` with `symbolication IN ('missing','failed')` for that release in the last 7 days (LIMIT 10k). It re-runs steps 2–3 from `raw_payload` and inserts a new row with the same `id`. The table is a `ReplacingMergeTree(version)` keyed on id within the sort key (§2.12.1), so the newer version wins. When re-grouping moves the occurrence to a new issue, the old issue's counters converge through the CH stats (they are derived from occurrences).

As built (Milestone E, #87): the pipeline is the `prepare` step of the edge node's `crash_occurrences` batcher (`Ket.Ingest.Batcher` option, wired by `Ket.Roles` through `Ket.Ingest.WAL.children/2`), not a separate consumer: the batcher reads the `crash_raw` records, `Ket.Crashes.Pipeline.prepare/2` groups each one (steps 1, 3, 6; step 2 is a seam for #86) before it is encoded, and the batcher's checkpoint after the ClickHouse insert is step 11. Grouping is deterministic, so a replayed batch encodes to the same rows and the insert dedupe token holds. Step 4-5 go to `Ket.Crashes.IssueWriter` (casts, a 250 ms coalesced transaction per 500 issues); the regression check runs inside that transaction against the issue row (no separate `IssueState` cache), which reports `{:issue_created, env, id}` / `{:issue_regressed, env, id, release}` on PubSub `iss:<env_id>` for #88's alerts. The `$crash` slim event is buffered by the writer and sent through `Ket.Ingest.ingest_internal/3` (event uuid = crash id, so a replay dedupes). A record that fails to process stays ungrouped (zero `issue_id`).

### 2.5 Symbolication (`ket-symbolizer`)

#### 2.5.1 Decision

| Option | Verdict |
|---|---|
| Symbolicator (Sentry's service) | **Rejected.** FSL-1.1 "Competing Use" clause ([LICENSE](https://github.com/getsentry/symbolicator/blob/master/LICENSE.md)). Heavy service with its own caching and storage model. |
| Pure Elixir | Feasible for JS source maps only (VLQ decode). Native formats (DWARF, PDB, Mach-O, CFI unwinding, Swift/C++ demangling) would take years. Rejected as the main path. |
| Rustler NIF with `symbolic` | Rejected. Minidumps come from end-user devices (untrusted), debug files can be malformed or multi-GiB, and large memory maps would live inside the BEAM: an abort, OOM or runaway loop takes the node down, and dirty-scheduler starvation would hit unrelated work. |
| **Rust sidecar with `symbolic` + `proguard`** | **Chosen.** Process isolation, cgroup memory cap, the same supervision pattern as workerd (MuonTrap), MIT/BSD licenses. The UDS hop (~0.1 ms) is negligible next to symbolication cost. |

Crates (pin at kickoff): `symbolic-sourcemapcache` (pre-indexed SourceMapCache format), `symbolic-symcache`, `symbolic-debuginfo` (Mach-O/ELF/PE/PDB/PPDB/Breakpad/WASM), `symbolic-demangle`, `symbolic-il2cpp` (later), `proguard` (BSD-3), and `minidump-processor` / `minidump-unwind` from rust-minidump (MIT **[verify]**) for minidump stackwalking. The `symbolic` README lists sourcemap, symcache, debuginfo, demangle and il2cpp support ([repo](https://github.com/getsentry/symbolic)).

Location: `native/symbolizer/` (new top-level dir, Cargo workspace; built in the Docker multi-stage image; Rust toolchain pinned in `mise.toml`). This is a cross-dependency on 01 §3.1.

#### 2.5.2 Process model

- On every node with role `jobs`: `Ket.Crashes.Symbolizer.Supervisor` starts **one** `ket-symbolizer` process via `MuonTrap.Daemon`, with a cgroup of `memory.max` 1.5 GiB and `cpu.max` 2 cores by default, sized for the 4 vCPU / 8 GB reference node (OD-39) where the BEAM and often CH share the box (env `KET_SYMBOLIZER_MEMORY_MAX`, `KET_SYMBOLIZER_THREADS`; raise both on dedicated `jobs` nodes). It uses an internal Tokio runtime with a CPU worker pool of `threads`.
- It listens on `unix:/run/ket/symbolizer.sock`. Elixir calls it with Finch (HTTP/1.1, pool of 16 conns).
- Cache dir: `/var/lib/ket/symcache` (LRU by atime, cap `KET_SYMCACHE_MAX_BYTES` default 10 GiB). Caches are mmapped.
- No network: the sidecar never fetches. Elixir passes **local file paths** of caches it has already ensured exist (`Ket.Crashes.Artifacts.ensure_local/2` downloads from `Ket.Storage` into the cache dir with singleflight per artifact). That keeps object-store credentials and the SSRF surface out of the sidecar.
- Watchdog: per-request deadline in the request. If the process stops answering `/health` for 2 s, MuonTrap kills and restarts it (target < 500 ms). In-flight requests fail and the pipeline falls back to unsymbolicated frames.

#### 2.5.3 Protocol (Elixir → sidecar)

```
POST /v1/symbolicate          content-type: application/json
{
  "deadline_ms": 25000,
  "kind": "js" | "native" | "jvm",
  "modules": [                     // resolved by Elixir: which cache file serves which frames
     { "ref": "m0", "type": "sourcemapcache", "path": "/var/lib/ket/symcache/ab/…smc",
       "match": { "abs_path": "~/assets/index-4f9a.js" } },
     { "ref": "m1", "type": "symcache", "path": "…", "image_addr": "0x100000", "image_size": 3145728,
       "debug_id": "…" },
     { "ref": "m2", "type": "proguard", "path": "…" }
  ],
  "stacktraces": [ { "frames": [ { "module_ref": "m0", "lineno": 1, "colno": 18342, "function": "e" },
                                 { "module_ref": "m1", "instruction_addr": "0x10004a2c" } ] } ],
  "source_context_lines": 5
}
→ 200
{
  "stacktraces": [ { "frames": [ { "status": "symbolicated", "function": "applyCoupon",
       "filename": "src/cart/coupon.ts", "lineno": 88, "colno": 12, "inlined": false,
       "pre_context": ["…"], "context_line": "…", "post_context": ["…"] } ] } ],   // inlined frames expanded in place
  "timings_us": { "total": 842 }
}

POST /v1/process-artifact     {"type": "sourcemap|dsym|elf|pdb|breakpad|proguard", "input": "<path>", "output_dir": "<path>"}
→ {"outputs": [{"type": "sourcemapcache", "path": "…", "debug_id": "…", "code_file": "…"}], "features": ["symtab","debug","unwind","sources"]}

POST /v1/minidump             {"dump_path": "…", "modules_lookup": "callback-free: Elixir pre-resolves after a first /v1/minidump/modules pass"}
```

Minidump is two-pass. `/v1/minidump/modules` lists the modules (debug_id, code_file); Elixir resolves the caches; then `/v1/minidump/stackwalk` gets the CFI + symcache paths. This keeps the sidecar free of callbacks.

Source context for JS comes from `sourcesContent` inside the SourceMapCache. For native/JVM it comes from uploaded source bundles (v1, `type: "source_bundle"`).

As built (Milestone E, #86): spike C-S1 skipped, default JSON over HTTP/1.1 on the UDS (`tiny_http` 0.12.0 in the sidecar, Finch in Elixir); crates pinned `symbolic` 13.9.0 (`sourcemapcache`, `symcache`, `debuginfo`, `demangle`) and `proguard` 5.10.5 (its `ProguardCache` is the `.pgc` format), Rust 1.100, in `native/symbolizer/` (`#![forbid(unsafe_code)]`; `cargo deny` also allows MPL-2.0 for symbolic-debuginfo's Breakpad parser deps). Decided here:
- `/health` answers `{status, version, boot, cache_format}`; `boot` is the nonce `Ket.Crashes.Symbolizer` passes per lifetime (as for workerd).
- `/v1/symbolicate`: each output frame carries `input` (the index of the request frame it came from) so inlined expansions merge back; frames stay oldest call first (the payload order), an inlined callee after its caller with `inlined: true`. Native frames carry `caller: true` for return addresses (looked up at addr - 1); `image_addr` is subtracted before the SymCache lookup. Frame `status`: `symbolicated`, `missing` (no module), `not_found`, `malformed` (unreadable cache), `timeout` (past `deadline_ms`). Source context lines are clipped to 1000 bytes, at most 10 each side.
- `/v1/process-artifact` also takes `minified` (the minified JS file of a source map, for scope names) and answers `{outputs: [{type, path, debug_id, code_id, arch, file_format, features, size_bytes}], cache_format}`; a fat archive gives one output per object. Errors are `{error: {code, message}}` with 400 / 404 / 413 / 422 (`malformed_artifact`).
- Paths: every input and output path must be absolute, without `..`, under the `--allow` dirs (the symcache work dir and the FS object store). Caches are mmapped (`ByteView`), the mapped set capped by `KET_SYMCACHE_MAX_BYTES`.
- Minidump endpoints (`/v1/minidump*`, rust-minidump) are not built: minidump capture is tier "later" (§2.1).
- Routing: ready sidecars join the cluster group `:ket_symbolizer`; `Ket.Crashes.Symbolicator.symbolicate/2` (for the #87 pipeline) uses the local one, else hashes `{env_id, release}` over the group, and returns `{status, event}` with status `none | ok | partial | missing | failed`. Added Ops `crashes.symbolicate` (a dry run on a posted event, `crashes:read`) and `crashes.symbolizer_status` (per jobs node, `instance:read`).

#### 2.5.4 Debug artifacts

- Upload: `ket sourcemaps inject ./dist` (CLI writes `//# debugId=<uuid>` into each JS file and `"debugId"` into its map, the same convention Sentry uses; the TC39/ECMA-426 standardization status of `debugId` is **[verify]**). Then `ket sourcemaps upload --release web@1.4.2 ./dist`.
- The CLI creates an **artifact bundle**: a zip with `manifest.json` (`{files: {path: {type: "minified_source"|"source_map", debug_id?, url?}}}`). It calls Op `artifacts.create_upload` → presigned PUT (S3) or the streaming endpoint (FS), then `artifacts.finalize`.
- `Ket.Crashes.Jobs.ProcessArtifact` (Oban `symbolicate`, one job per bundle or debug file) downloads it, calls `/v1/process-artifact`, stores the outputs at `…/debug-artifacts/yyyy/mm/art_….smc|.symc|.pgc`, and writes `debug_artifacts` rows. Artifacts are **project-level** (built once, used by every env). The lookup index is project-scoped.
- Lookup order (JS): (1) `debug_id`, (2) `release + dist + abs_path` normalized to `~/<path>`, (3) `release + abs_path` without dist, (4) public URL fetch if enabled (v1). Native/JVM: `debug_id` only.
- Lookup cache: Cachex `art_idx` keyed `{project_id, debug_id | {release, dist, path}}`, TTL 10 min, **negative TTL 60 s** (so a crash storm on a release without maps costs one app-DB query per minute per key). Busted on PubSub `art:<project_id>` at finalize.
- Size limits: source map bundle ≤ 500 MiB, single debug file ≤ 2 GiB (dSYM). Artifact retention defaults to 180 days after last use. `debug_artifacts.last_used_at` is updated by the coalescing writer at most hourly.

As built (Milestone E, #86):
- Uploads have their own row, `debug_artifact_uploads` (`aup_`): `artifacts.create_upload` (`type`: `bundle`, `sourcemap`, `proguard`, `dsym`, `macho`, `elf`, `pe`, `pdb`, `breakpad`, `wasm`) returns a presigned `PUT /api/v1/uploads/<token>` link (1 h, `Ket.Storage.presign_put/4`, served by `KetWeb.Uploads` on the public listener, byte cap enforced while streaming); `artifacts.finalize` queues `Ket.Crashes.Jobs.ProcessArtifact` (Oban queue `symbolicate`, 2 per jobs node); the added `artifacts.get_upload` reports `pending`, `queued`, `processing`, `done` or `failed` (with the error). Added `artifacts.get`. Originals live at `<org>/<prj>/project/debug-uploads/…`, caches at `<org>/<prj>/project/debug-artifacts/<yyyy>/<mm>/art_….smc|.symc|.pgc`.
- `debug_artifacts.debug_id` is text (lowercase UUID, `-<age>` for a non-zero Breakpad age; the mapping UUID for ProGuard) so both dialects compare it alike; added columns `upload_id`, `code_id`, `arch`.
- Bundle manifest: `{files: {<zip path>: {type, url?, debug_id?, headers?: {"debug-id", "sourcemap"}}}, release?, dist?}` (Sentry's artifact bundle shape); a map is paired with the minified file whose `sourcemap` header names it, else a shared debug id, else `<file>.map`. At most 10,000 entries and 2 GiB unpacked. `ket sourcemaps inject|upload` (and the added `ket debug-files upload`) write it; inject derives the debug id from the file's SHA-256, so re-runs are stable.
- Lookup cache: ETS per jobs node (owned by `Ket.Crashes.Symbolizer`) instead of Cachex, same TTLs, cleared over PubSub on finalize and delete. `last_used_at` is set directly, at most hourly per artifact and node; `Ket.Crashes.Jobs.PruneArtifacts` (daily 04:13 UTC) applies the 180-day retention and removes uploads left without artifacts and uploads never finalized after a day.
- shortcut: caches are read in place from the FS object store (`Ket.Storage.local_path/1`); `ensure_local/2` (download plus LRU in `KET_SYMCACHE_DIR`) arrives with `Ket.Storage.S3`. Reprocessing on upload (`Jobs.Reprocess`) belongs to the pipeline (#87): `Ket.Crashes.Artifacts.changed/1` broadcasts `{:art_changed, project_id}` on `ket:artifacts` for it.

Forges (R-32, 14 §6): a `github`, `gitlab`, `bitbucket`, `gitea` or `forgejo` integration with `artifact_source` pulls debug files from release assets and CI artifacts by matching rules and feeds them to `artifacts.create_upload` / `ProcessArtifact` unchanged, deduped by SHA-256.

Decided (formerly open)
- Sentry CLI uploads (`sentry-cli sourcemaps upload` against Ket's URL) through an emulation of Sentry's chunk-upload API: v1, behind the Sentry compatibility flag (about 1 week). The native path stays `ket sourcemaps upload` / Op `artifacts.create_upload`, also callable from the app API.
- Public symbol servers (Microsoft, Apple, Android NDK) for system frames: later. Until then system frames stay unsymbolicated and are excluded from grouping.

Risks
- `symbolic` is maintained by a competitor for its own use. API churn is likely and the crates are not designed for third parties. Mitigation: pin versions, vendor via `cargo vendor`, golden-output tests per artifact type in `native/symbolizer/tests/fixtures`.
- Two native toolchains (Rust for the symbolizer, plus workerd's prebuilt binary) enlarge the build. Mitigation: prebuilt `ket-symbolizer` binaries per target in CI, cached.

### 2.6 Grouping / fingerprinting (`Ket.Crashes.Grouping`)

Algorithm `grouping_version = 1` (pure function, ≥ 50k events/s/core, bench `bench/fingerprint`):

1. If the event has a `fingerprint` array, expand `{{ default }}` to the default components below and hash the resulting component list.
2. Else if any exception has frames: components = for each exception (outermost 3): `type` + the **in-app frames** of its stack (all frames if none is in-app), newest 30. Each frame contributes:
   - JS/Node: `normalize_path(filename)` + `function`. Path normalization: strip scheme/host/query/fragment, replace `[.-][0-9a-f]{6,}(?=\.)` hash segments with `<h>`, collapse `node_modules/<pkg>@<ver>` → `node_modules/<pkg>`.
   - Python/Elixir/Go: `module` + `function`.
   - JVM: `module` (class) + `function`. Lambda/synthetic suffixes (`$lambda$\d+`, `$\d+`) are normalized.
   - Native: demangled `function` without parameters/templates (`foo::bar<T>(int)` → `foo::bar`). Frames without symbols contribute `package` (image basename) only.
   - Line and column numbers are **excluded** (stable across releases).
3. Else (message only): `level` + `normalize_message(message)`. Placeholders replace UUIDs, hex ≥ 8, numbers, emails, IPs, ISO timestamps and quoted strings > 16 chars.
4. `fingerprint = binary_part(:crypto.hash(:sha256, :erlang.term_to_binary({1, components}, [:deterministic])), 0, 16)`.
5. `issue_id = uuidv8(sha256(env_id <> <<grouping_version>> <> fingerprint))`. Set the version nibble to 8 and the variant to `10`. This is the C4 deviation from UUIDv7.
6. Merge map: `issue_fingerprints` rows `(env_id, fingerprint) → issue_id` that differ from the derived id (only merges create them). Snapshot kind `:crash_merges` in `:ket_cfg`, usually empty, loaded per env.

v1 additions (all compiled into the env snapshot and versioned via `config_version`):
- **Fingerprint rules**: `match: {type?, value_regex?, path_glob?, function_glob?, tag?}` → `fingerprint: ["…", "{{ default }}"]`.
- **Stack-trace rules**: `path_glob/function_glob/package` → `+app | -app | -group` (mark in-app, mark library, exclude from grouping).
- Changing rules does not re-group history. New occurrences follow the new rules. A rule change shows the "would re-group N issues in the last 24 h" preview through `dry_run`.

New-issue storm guard: when an env sees > 100 new issue ids in 60 s (counter in `Ket.Shard` owner `{env_id, :crash_new_issues}`), further new fingerprints in that window are assigned to a per-env catch-all issue `fingerprint = "overflow"`. A banner explains that grouping is degraded (prevents an app-DB write storm from random messages).

As built (Milestone E, #87): the components are as listed, plus: a server-side fingerprint rule wins over the SDK `fingerprint`; `{{ type }}`, `{{ value }}`, `{{ transaction }}` and `{{ level }}` expand too; native events without exception frames use the crashed thread's frames; an exception without frames contributes `level`, `type` and the normalized value; pnpm's `node_modules/.pnpm/<pkg>@<ver>` collapses like `node_modules/<pkg>@<ver>`. `fingerprint` is stored as 32 hex chars in the app DB; `iss_` is `Ket.ID.derive_issue(env_id, fingerprint)` (01 §4.2, the version is inside the fingerprint hash). Rules live in the environment's `settings.crash_grouping` (`fingerprint_rules`, `stack_rules`, `ownership_rules`), cached per node for 10 s with PubSub invalidation, together with the merge map. The storm guard counts ids new to the node (an ETS table preloaded with the issues seen in the last hour) per env and minute, not a `Ket.Shard` owner; the catch-all issue's fingerprint is the hash of `["ket:overflow"]` and issue views carry `overflow: true` for the banner. The golden corpus is the recorded Sentry SDK events plus hand-built cases (`test/fixtures/grouping`), not 5k traces.

### 2.7 Issues, releases, regressions, release health

#### 2.7.1 Issue state machine

```
             resolve(now|in_release R|in_next_release)
 unresolved ───────────────────────────────────────────▶ resolved
     ▲  ▲                                                   │
     │  └──── regression (new occurrence matches criteria) ─┘
     │
     └─ unignore / condition met ◀── ignored(forever | until_count N | until_date D | until_users N)
```

- `status ∈ {unresolved, resolved, ignored}`. `substatus ∈ {new, ongoing, regressed, escalating (v1)}`. `new` lasts 7 days after first seen.
- Assignment: `assignee_member_id` (teams later). Ownership rules (v1) auto-assign on issue creation in the IssueWriter.
- Ignored issues still record occurrences. They are hidden from the default list and do not alert. `until_*` conditions are checked by `Ket.Crashes.Jobs.IgnoreConditions` every minute against CH stats (only for ignored issues with conditions; there are few).
- Comments and activities in `issue_activities` (status changes, assignment, merges, regressions, links). Every mutation is an Op and audited.

#### 2.7.2 Regression criteria

On an occurrence for a `resolved` issue:
- `resolved now` → regress if `occurrence.ts > resolved_at + 60 s` (grace for in-flight events).
- `in_release R` → regress if `release` is known and `release_order(release) > release_order(R)`.
- `in_next_release` → stored as `in_release` with the first release seen after resolve. Until a newer release appears, occurrences from releases ≤ the current release do not regress.
- `release_order`: semver if both parse (`pkg@1.2.3+build`), else the `releases.first_seen_at` order.

#### 2.7.3 Releases and deploys

- `releases` (project-level: `version`, `first_seen_at`; commits, notes, URL and source when a forge is linked, 14 §5, R-32). Created implicitly on first crash or session, or explicitly by the CLI (`ket releases new`, `ket releases deploy --env production`).
- `release_deploys` (env-level): deploy markers shown on charts. A release's "adoption" = share of sessions in the last 24 h.

#### 2.7.4 Release health [v1]

- The SDK sends `ket.session` items: `init` (status `ok`, seq 0), updates on error (`errors += 1`, status `errored`), on crash (`crashed`), on clean end (`exited`). Mobile marks the previous session `abnormal` if it did not end and did not crash (OOM/watchdog kill).
- Row in CH `release_sessions` (§2.12.1). The enum order is chosen so that `max(status)` is the worst status.
- Crash-free sessions = `1 - uniqIf(session_id, worst = 'crashed') / uniq(session_id)` over the window. Crash-free users is the same over `user_id`. Served from the `release_health_daily` aggregate. `uniq` is approximate (HLL, ~1–2 % error) and is labeled "≈" in the UI. Exact values are available for ranges ≤ 7 days via `uniqExact` on the raw table.
- Analytics sessions (`ses_`, analytics plan) and release-health sessions share the same `session_id` when the SDK has one. Release-health status tracking is an addition, not a second session concept.


As built (Milestone E, #87): `in_next_release` is stored as `{mode: in_next_release, release: <the issue's last release at resolve>}` and regresses on an occurrence after the resolve from a newer release (without a known release it is stored as `now`); `in_release R` regresses on an occurrence after the resolve from a release ordered after R. Releases are created by the issue writer from crashes and session items. Session items (`session`, `sessions`, `ket.session`) are parsed at the edge (`Ket.Crashes.Sessions`) into `{:crash_session, columns}` WAL entries for the `release_sessions` batcher; a Sentry `ok` update with errors counts as `errored`, and `sessions` aggregates become one row per counted session with a deterministic synthetic id (at most 1000 per envelope, the rest counted as `session_dropped`; session items are shed under WAL pressure like crashes). Implicit release creation (crashes, sessions) stops at 10 000 releases per project; `releases.create` is not capped. Deploy URLs must be http(s). `release_health_daily` (CH 0087) is fed by a materialized view. Added (Milestone E): `ignored_at` and `merged_into_id` on `issues`, `issues.links` for tracker links, the sweep job `Ket.Crashes.Jobs.IgnoreConditions` (every minute; also ages `new` and `regressed` to `ongoing` after 7 days).

### 2.8 Breadcrumbs, context and attachments

- SDK ring buffer: 100 breadcrumbs (types `navigation`, `http`, `click`, `console`, `log`, `ui`, `custom`, `event`). Every `ket.capture()` analytics call is pushed as type `event` automatically, so breadcrumbs and analytics agree.
- Issue detail "Before the crash" panel **[added]**: `Ket.Query` reads `events` for `session_id` within `[ts - 5 min, ts]`, LIMIT 200. That gives the server-side truth even for events the SDK buffer has lost.
- "Flags at crash time" **[added, v1]**: last `$flag_exposure` per flag in the session before `ts` (from `flag_exposures`).
- "AI context" **[added]**: if `ai.conversation_id` is set, link to the conversation in the AI observability UI (AI plan). Also link the `ai_request` that immediately preceded the crash in the same session.
- Attachments: `object_refs` + the `attachments` array column. Download through Op `attachments.get` → presigned GET (5 min) with `crashes:read`. Minidump/attachment retention follows the `attachments` policy (default 30 days), separate from occurrences (90 days).

As built (Milestone E, #89):
- Breadcrumbs are stored in the normalized payload (≤ 100, newest kept) and returned per event by `crashes.get` (`payload.breadcrumbs`) and by the added Op `crashes.context` (`crashes:read`), which also returns "Before the crash" (`events_before`: the session's events in `[ts - 5 min, ts]`, newest first, ≤ 200, the user's when there is no session), "Flags at crash time" and "AI context" (`ai.conversation_id` / `message_id` plus the user's latest `ai_requests` row in the same 5 minutes, as an `air_` id; `ai_requests` has no session column).
- Flags at crash time: the pipeline keeps the SDK's `extra.$active_flags` (≤ 50, string/boolean/number variants as strings) as the payload's `flags` and adds it to the `$crash` event as `$active_flags`. `crashes.context` merges it with the latest `flag_exposures` variant per flag of the crash's user (crash day and the day before, first exposed before `ts`; `flag_exposures` is per user and day, not per session) and joins each key to the flag (`flg_` id, name) and its env version: the exposed `flag_version`, else the env revision in force at `ts` (`Ket.Flags.Store.versions_at/3`), plus the current version.
- Attachments: the pipeline step (`Ket.Crashes.Attachments.store/2`) uploads each spooled file to `Ket.Storage` (`attachments/` or `crash-dumps/` for `event.minidump`, dated by the `att_` id so a replay names the same key), deletes the spool file and releases its bytes; payload entries gain `key` and `stored`. A failed upload stays in the spool for the janitor, which now also sweeps partial objects of interrupted uploads. `attachments.get` (`crashes:read`, `audit_read`, refused for agents without an explicit `pii:read`) returns a 5-minute `Ket.Storage.presign_get/3` link. Retention: `Ket.Crashes.Jobs.PruneAttachments` daily deletes objects older than 30 days (fixed default until 06 §5.5 retention policies). Not built: the `object_refs` table and the `attachments` array column (the payload's `attachments` holds the keys); the uploads run inside the batcher's prepare step (fine for the FS backend; revisit with S3).

### 2.9 `crash.report` hook and priority

#### 2.9.1 Context type (requested additions; the only declaration is 03 §7)

The `crash.report` context is `CrashContext` in `@ket/script-types` (03 §7). This plan publishes no TypeScript of its own. Requested and merged:

| Requested | Landed in 03 §7 as |
|---|---|
| Sentry-schema frame/exception names | `StackFrame {function, filename, module, lineno, colno, inApp}`, `CrashException {type, value, frames}` |
| `level` incl. `debug`/`info`, `handled`, `symbolicated` | `ctx.crash.level`, `.handled`, `.symbolicated` |
| `fullContent` ≤ 256 KiB (PII-scrubbed) | `ctx.crash.fullContent` (this plan owns the renderer) |
| `issue.shortId`, `newInRelease`, 24 h counts | `ctx.issue.shortId`, `.newInRelease`, `.occurrences24h`, `.users24h` (issue is `ctx.issue`, not `ctx.crash.issue`) |
| `assignTo(email)` | `ctx.assign(member)` (`mem_…` or email) |
| `skipAlerts()` | `ctx.skipAlerts()` |
| `ctx.client` as `cli_` id | `ctx.client` is the **slug** (`ClientSlug`); `ctx.clients("server")` returns the slug and throws `unknown_client` on typos, so `===` works and typos fail loudly |
| `HookUser` | `HookUser = User & {counts, flags, offers}` |
| `utils.toDiscordWebhookFile` | `utils.file(name, content)` + `utils.discordWebhook(url, {content, files})` |

Effects use the single wire shape of 03 §7: `{"t":"crash.set_priority","v":5}`, `{"t":"crash.add_tags","v":{…}}`, `{"t":"crash.assign","v":"a@b.c"}`, `{"t":"crash.ignore","v":{"until_ms":null}}`, `{"t":"crash.skip_alerts","v":true}`. The last effect of each type wins (tags merge).

`ctx.crash.fullContent` format (stable, documented): `"<type>: <value>\n  at <function> (<filename>:<lineno>:<colno>)\n…\n\nRelease: …\nClient: …\nUser: <app_user_id or 'anonymous'>\nURL: …\nBreadcrumbs:\n  [hh:mm:ss.mmm] <type> <message>\n…"`. The owner's example sends it to Discord as a file through `utils.file("crash.txt", ctx.crash.fullContent)` (03 §8). Discord's webhook body field is `content`, not `message`, and attachments are multipart `files[n]`; `utils.discordWebhook` builds that request **[verify Discord upload limit for webhooks]**.

Invocation filter (deployment-level config, evaluated in Elixir before invoking, saves invocations): `{min_level?, new_or_regressed_only?, clients?: [slug], max_per_issue_per_minute?: n}`. Defaults: all occurrences, `max_per_issue_per_minute: 60`.

#### 2.9.2 Priority semantics

- `1..5`, **5 = most urgent** (OD-06; the owner's example marks a server crash as 5).
- Default occurrence priority without a hook: `fatal` or unhandled on a `server`-platform client = 4; other unhandled = 3; handled `error` = 2; `warning` and below = 1. 5 is reserved for hooks, rules and manual triage.
- Issue priority = manual override if set (`issues.priority_override`), else `max(occurrence priority over the last 24 h)`. The IssueWriter keeps it in `issues.priority` with coalesced updates.
- Alert rules can filter on `priority ≥ n` (§2.10).

As built (Milestone E, #88): the call site is `Ket.Crashes.Alerts`, after the issue writer's commit (so `ctx.issue` is the stored row): the pipeline attaches a report to each grouped occurrence of an env with `crash.*` hooks or alert rules, the writer keeps at most 10 per issue and 256 per flush, and one task per flush runs, per occurrence in time order, the invocation filter, `crash.report` (sync, awaited) and its `.background`, plus `crash.issueCreated` / `crash.regressed` for the first occurrence of a created / regressed issue, then the alert rules. The ctx is built by `Ket.Crashes.Report` (`client`, `crash` incl. `fullContent` and attachment metadata, `issue` incl. `shortId`, `isNew`, `isRegression`, `newInRelease`, 24 h counts from ClickHouse, `user` as `HookUser`); `symbolicated` is `none` until #86 and `attachments[].read()` waits for #89. Effects: `crash.set_priority` raises `issues.priority` to at least the value (the override still wins in views) and is the occurrence priority the rules see; the occurrence row in ClickHouse keeps its default priority. `crash.add_tags` is recorded as a `tags` issue activity (issues have no tag column); `crash.assign` / `crash.ignore` go through `issues.update` as actor `script`. Both effect shapes are read: `v` (above) and the shim's named fields (`tags`, `member`, `until_ms`). The invocation filter is stored with the crash settings (`crash_settings.get/update` field `report_filter`). Elixir hooks get `Ket.Hooks.API.discord_webhook/4` (the `utils.discordWebhook` request built in Elixir); owner example 3 runs end to end in `test/ket/crashes/owner_example_3_test.exs`.

### 2.10 Alerting

- Rules: `crash_alert_rules` (env-level, id prefix `alr_`). Compiled into snapshot kind `:crash_alerts`.
- Conditions (any/all): `new_issue`, `regression`, `frequency {count ≥ N in window W}`, `users {unique users ≥ N in W}`, `priority_at_least p`, `issue_escalating` (v1: rate ≥ 3× its 7-day baseline). Filters: `level`, `client`, `release`, `tag k=v`, `handled`.
- Counters for frequency/users: owner-routed in `Ket.Shard` with key `{env_id, {:iss, issue_id}}`. They are per-minute buckets (count plus a HyperLogLog of 2^10 registers for users), kept in memory, bootstrapped from CH `issue_stats_hourly` when an owner starts, and allowed to be approximate. This needs `Ket.Shard` to accept non-user keys (§9).
- Actions → channels via `Ket.Alerts.Channels` (shared with insight alerts; Alerts plan): `discord`, `slack` (incoming webhook or app token), `email` (SMTP), `webhook` (signed with **Standard Webhooks** headers `webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<base64>`, identical to management webhooks, 08 §3.3, 01 D18), `pagerduty` (Events API v2 `trigger` with `dedup_key = iss_…`; `resolve` sent when the issue is resolved), `msteams` (Workflows webhook **[verify after Office 365 connector retirement]**).
- As built (Milestone E, #89): the `pagerduty` and `msteams` sinks are `Ket.Crashes.Sinks.PagerDuty` (Events API v2, `dedup_key` = `iss_` id, severity from priority: 5 critical, 4 error, 3 warning, else info; `region` us/eu) and `Ket.Crashes.Sinks.Teams` (an Adaptive Card 1.4 `message` posted to a Teams Workflows webhook, since Office 365 connector webhooks are retired), each `deliver(config, alert, opts)` through `Ket.Egress`, errors `upstream_error` with `details.retryable`. Tested against local fakes; #88 wires them into rules and secrets.
- Throttle: each (rule, issue) fires at most once per `action_interval` (default 30 min). Implemented as Oban `unique: [period: interval, keys: [:rule_id, :issue_id]]` on `Ket.Crashes.Jobs.Notify` (queue `webhooks`). So the job count is bounded by distinct (rule, issue, interval), not by crash volume.
- Digest mode (v1): email digest of new issues per `WindowUnit` (hour, day, week, ...; 01 §4.9, default hour or day).
- Scripts can alert on their own (`utils.discordWebhook` in `crash.report`). `skipAlerts()` lets a script fully replace built-in alerts for an occurrence.

As built (Milestone E, #88): `Ket.Crashes.AlertRules` validates and caches the rules (10 s per node, cleared on change); `Ket.Crashes.Alerts` evaluates them per occurrence after the `crash.report` hooks; `Ket.Crashes.Jobs.Notify` sends one action per job; `Ket.Alerts.Channels` (new context `Ket.Alerts`) holds the channel senders. Deviations: (1) frequency / users / escalation counts are one ClickHouse query per env and flush over `crash_occurrences` (`Ket.Crashes.Occurrences.alert_counts/5`: `countIf` / `uniqIf` per window, ≤ 7 days), not shard counters: exact across nodes without `Ket.Shard` non-user keys or a bootstrap, approximate only for rows still in the batcher; windows are 60..86400 s. `issue_escalating` uses the issue's average hour over the last 7 days as the baseline (≥ 5 events in the last hour and ≥ 3× the baseline). (2) Actions are inline per rule, not channel ids (no shared channel registry exists yet): `discord {url | url_secret, mention?, attach?}`, `slack {url | url_secret}` or `{token_secret, channel}` (`chat.postMessage`; no file upload), `email {to}` (SMTP via `KET_SMTP_URL`, `smtp[s]://[user:pass@]host[:port][?from=]`, STARTTLS when offered, `Ket.Alerts.SMTP`), `webhook {url | url_secret, secret?}` (Standard Webhooks signature with the named secret), `pagerduty {routing_key_secret, severity?}` (`dedup_key` = the issue id; `resolve` sent when the issue is resolved), `msteams {url | url_secret}` (Adaptive Card message); `*_secret` name project secrets, resolved when the job runs. (3) The throttle is a per-node cache in front of the Oban uniqueness, keyed per action (`[:rule_id, :issue_id, :action]`), so a failed action retries alone. (4) Digest: a rule's `digest` (`hour | day | week`) turns its email actions into one mail per window of the issues created in it (`Ket.Crashes.Jobs.Digest`, hourly cron); its other actions still fire per alert. Channels are tested against local fakes (Bandit on port 0, an in-test SMTP server), never real services.

Added (owner fix, 2026-12-01): a `script {script, job}` action, the 12 §4.3 `script_job` route rather than a new hook family: its Notify job runs the deployed script's `jobs.run:<job>` handler from inside the job (`Ket.Scripts.Dispatch.run_job/4`, logged as an invocation) with ctx `{user: null, job: {id: "alert:<job id>", name, args: <the alert's data: rule, issue, crash, reasons, 24 h counts, link>, enqueuedAt}, invocation: {attempt}}`, under the rule's throttle; a missing or failed handler fails the job, so it retries. Op `crash_alert_rules.deliveries` lists a rule's Notify jobs (newest first, while Oban keeps them) as the delivery history with state, attempts and the last error; `crash_alert_rules.test` runs a script action with the sample alert. The dashboard picks secrets and script jobs from lists, and "New script from template" starts a `jobs.run:crash-alert` script in a new tab.

Channel registry and incidents (R-30, 12 §4): notification channels become integrations (`int_`), and a rule action may name one (`{"integration": "<name or int_ id>"}`) next to the inline actions above, which keep working. Crash rules and the new ops alert rules (`alert_rules`) share incidents (`inc_`, dedup key = the `iss_` id for crash rules), routing, quiet hours and the senders in `Ket.Alerts.Channels`, which gain ntfy, Gotify, Matrix, Mattermost, Telegram, Grafana IRM, Alertmanager, external workflows and `script_job`, plus native resolves on alert sinks. `action_interval_s` maps to the route's repeat interval and `notify_resolved` defaults to false for crash rules, so today's behaviour is unchanged.

Imported crashes (R-30, 12 §10.2): a `sentry` or `glitchtip` integration pulls issues and events from sentry.io, self-hosted Sentry or GlitchTip (history, then webhooks or 2 min polling), converts each API event back to the ingest event shape and runs it through this pipeline (no symbolication: frames arrive symbolicated); one source issue = one Ket issue (fingerprint `["$import", <integration>, <issue id>]`, `external_ref` kept), occurrences dedupe on the client `event_id`, and resolve/ignore can sync back with `PUT /api/0/organizations/{org}/issues/{id}/`.

### 2.11 Clients registry

- The `clients` table (01 §4.6) is the registry. Crash-specific use:
  - `ctx.client`, `ctx.clients(slug)`: the slug → id map is included in every invoke body (project clients are small; it lives in the env snapshot). No bridge call.
  - The client's `platform` picks the default symbolication kind and in-app heuristics. The issue list filters by client.
  - A key bound to a client forces `client` (a public key cannot claim to be `server`). An unbound `ket_sk_` may set any client slug of the project. An unbound `ket_pk_` may set only clients whose `platform` registry entry has category `client` (built-ins `web`, `ios`, `android`, `desktop`; project-defined platforms default to category `other`, 01 §4.8). This prevents a browser from spoofing the `server` client that the owner's example pages `@everyone` for.

As built (Milestone E, #88): resolved in `Ket.Crashes.Ingest` from the env's ingest config (`Ket.Ingest.EnvConfig` gained `pk_clients`, the clients a publishable key may claim); the payload keeps the resolved slug (`client`, null when none) and the row its `client_id`. The `platform` cross-check of §2.2.2 is not enforced.

### 2.12 Storage

#### 2.12.1 ClickHouse (`priv/ch/migrations/`)

Each table carries a DSR declaration comment, checked by CI (§5.6.2).

```sql
-- 0060_crash_occurrences.sql
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete
CREATE TABLE IF NOT EXISTS ket.crash_occurrences {on_cluster}
(
  env_id           UUID,
  issue_id         UUID,
  ts               DateTime64(3, 'UTC'),
  id               UUID,                                   -- crs_
  version          UInt32,                                 -- 0 = first write; reprocessing increments
  fingerprint      FixedString(16),
  grouping_version UInt8,
  received_at      DateTime64(3, 'UTC'),
  client_id        UUID,
  platform         LowCardinality(String),
  level            Enum8('debug'=1,'info'=2,'warning'=3,'error'=4,'fatal'=5),
  handled          Bool,
  priority         UInt8,
  release          LowCardinality(String),
  dist             LowCardinality(String),
  exception_type   String,
  exception_value  String CODEC(ZSTD(3)),
  culprit          String,                                 -- "module.function (file)" of top in-app frame
  transaction      String,                                 -- route / screen
  user_id          UUID,
  app_user_id      String,
  anonymous_id     String,
  identity_verified UInt8,                                 -- 01 §4.7; 1 for ket_sk_ traffic or a valid user token
  session_id       UUID,
  device_id        UUID,
  os_name          LowCardinality(String),
  os_version       LowCardinality(String),
  browser_name     LowCardinality(String),
  browser_version  LowCardinality(String),
  device_model     LowCardinality(String),
  country          LowCardinality(FixedString(2)),
  tags             Map(LowCardinality(String), String),
  symbolication    Enum8('none'=0,'ok'=1,'partial'=2,'missing'=3,'failed'=4),
  attachments      Array(Tuple(id UUID, name String, content_type LowCardinality(String), size UInt64)),
  payload          String CODEC(ZSTD(3)),                  -- normalized + symbolicated event JSON
  raw_payload      String CODEC(ZSTD(3)),                  -- pre-symbolication event, only if symbolication != ok
  retention_days   UInt16,
  INDEX idx_app_user app_user_id TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_anon     anonymous_id TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_type     exception_type TYPE tokenbf_v1(8192, 3, 0) GRANULARITY 4,
  INDEX idx_release  release TYPE set(256) GRANULARITY 4
)
ENGINE = {replacing_engine}(version)
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, issue_id, ts, id)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;      -- [verify per 01 §6.3]

-- 0061_issue_stats_hourly.sql
-- ket:dsr exempt=aggregate (uniq sketch only; no raw identifiers)
CREATE TABLE IF NOT EXISTS ket.issue_stats_hourly {on_cluster}
(
  env_id         UUID,
  issue_id       UUID,
  hour           DateTime('UTC'),
  release        LowCardinality(String),
  occurrences    SimpleAggregateFunction(sum, UInt64),
  users          AggregateFunction(uniq, UUID),
  first_seen     SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_seen      SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  max_priority   SimpleAggregateFunction(max, UInt8),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {aggregating_engine}
PARTITION BY toYYYYMM(hour)
ORDER BY (env_id, issue_id, hour, release)
TTL hour + toIntervalDay(retention_days);

CREATE MATERIALIZED VIEW IF NOT EXISTS ket.issue_stats_hourly_mv {on_cluster} TO ket.issue_stats_hourly AS
SELECT env_id, issue_id, toStartOfHour(ts) AS hour, release,
       count() AS occurrences, uniqState(user_id) AS users,
       min(ts) AS first_seen, max(ts) AS last_seen, max(priority) AS max_priority,
       max(retention_days) AS retention_days
FROM ket.crash_occurrences WHERE version = 0
GROUP BY env_id, issue_id, hour, release;

-- 0062_release_sessions.sql
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS ket.release_sessions {on_cluster}
(
  env_id         UUID,
  release        LowCardinality(String),
  ts             DateTime64(3, 'UTC'),
  session_id     UUID,
  client_id      UUID,
  user_id        UUID,
  status         Enum8('ok'=1,'exited'=2,'errored'=3,'abnormal'=4,'crashed'=5),   -- max() = worst
  seq            UInt32,
  errors         UInt16,
  duration_ms    UInt32,
  retention_days UInt16
)
ENGINE = {engine}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, release, toDate(ts), session_id, seq)
TTL toDateTime(ts) + toIntervalDay(retention_days);

-- release_health_daily: AggregatingMergeTree, uniqState(session_id), uniqStateIf(session_id, status='crashed'),
-- uniqStateIf(session_id, status>='errored'), uniqState(user_id), uniqStateIf(user_id, status='crashed'),
-- keyed (env_id, release, client_id, day). ket:dsr exempt=aggregate

-- 0063_object_refs.sql  (shared by crashes, feedback, replay, AI bodies, exports)
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete_objects_then_rows
CREATE TABLE IF NOT EXISTS ket.object_refs {on_cluster}
(
  env_id         UUID,
  kind           LowCardinality(String),   -- attachments|crash-dumps|feedback-media|replay|ai-bodies|exports
  ts             DateTime64(3, 'UTC'),
  key            String,
  size           UInt64,
  owner_id       UUID,                     -- crs_/fbk_/ses_/air_/exr_
  user_id        UUID,
  app_user_id    String,
  anonymous_id   String,
  encrypted_kid  LowCardinality(String),   -- env data key id ('' = not app-encrypted)
  retention_days UInt16
)
ENGINE = {engine}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, kind, ts, key)
TTL toDateTime(ts) + toIntervalDay(retention_days + 7);   -- refs outlive objects so the purge job can find them
```

`{replacing_engine}` / `{aggregating_engine}` are new migration template variables (ReplacingMergeTree / ReplicatedReplacingMergeTree, etc.). This is a cross-dependency on 01 §6.4. Detail and list queries on `crash_occurrences` use `FINAL` only when `version > 0` rows may exist for that issue (the IssueWriter keeps an `issues.reprocessed` flag). That avoids `FINAL` cost on the common path.

#### 2.12.2 App DB (`priv/repo/migrations/`, Postgres shown, adapter-neutral rules apply)

```sql
CREATE TABLE releases (
  id            uuid PRIMARY KEY,                 -- rel_
  project_id    uuid NOT NULL REFERENCES projects(id),
  version       text NOT NULL,                    -- "web@1.4.2"
  semver_sort   text,                             -- zero-padded sortable form, null if not semver
  first_seen_at timestamp(6) NOT NULL,
  inserted_at   timestamp(6) NOT NULL,
  updated_at    timestamp(6) NOT NULL,
  UNIQUE (project_id, version)
);

CREATE TABLE release_deploys (
  id          uuid PRIMARY KEY,
  release_id  uuid NOT NULL REFERENCES releases(id),
  env_id      uuid NOT NULL REFERENCES environments(id),
  deployed_at timestamp(6) NOT NULL,
  url         text,
  inserted_at timestamp(6) NOT NULL
);

CREATE TABLE project_counters (                   -- short ids without sequences
  project_id  uuid PRIMARY KEY REFERENCES projects(id),
  next_issue  bigint NOT NULL DEFAULT 1
);

CREATE TABLE issues (
  id                  uuid PRIMARY KEY,           -- iss_ (UUIDv8 deterministic, §2.6)
  env_id              uuid NOT NULL REFERENCES environments(id),
  project_id          uuid NOT NULL,
  short_number        bigint NOT NULL,            -- shown as <PROJECT_SLUG>-<n>
  fingerprint         bytea NOT NULL,             -- 16 bytes
  grouping_version    smallint NOT NULL,
  title               text NOT NULL,              -- "TypeError: x is undefined"
  culprit             text,
  platform            text NOT NULL,
  level               text NOT NULL,
  status              text NOT NULL CHECK (status IN ('unresolved','resolved','ignored')),
  substatus           text NOT NULL,
  resolution          jsonb,                      -- {"mode":"in_release","release":"web@1.4.3"}
  ignore_condition    jsonb,
  priority            smallint NOT NULL,
  priority_override   smallint,
  assignee_member_id  uuid REFERENCES members(id),
  first_seen_at       timestamp(6) NOT NULL,
  last_seen_at        timestamp(6) NOT NULL,      -- coalesced (≤ 10 s stale)
  times_seen          bigint NOT NULL DEFAULT 0,  -- coalesced, approximate; CH is exact
  first_release       text,
  last_release        text,
  resolved_at         timestamp(6),
  regressed_at        timestamp(6),
  reprocessed         boolean NOT NULL DEFAULT false,
  inserted_at         timestamp(6) NOT NULL,
  updated_at          timestamp(6) NOT NULL,
  UNIQUE (project_id, short_number)
);
CREATE INDEX issues_list ON issues (env_id, status, last_seen_at DESC, id);
CREATE INDEX issues_assignee ON issues (assignee_member_id, status);

CREATE TABLE issue_fingerprints (                 -- only for merges
  env_id      uuid NOT NULL,
  fingerprint bytea NOT NULL,
  issue_id    uuid NOT NULL REFERENCES issues(id),
  inserted_at timestamp(6) NOT NULL,
  PRIMARY KEY (env_id, fingerprint)
);

CREATE TABLE issue_activities (
  id          uuid PRIMARY KEY,
  issue_id    uuid NOT NULL REFERENCES issues(id),
  kind        text NOT NULL,                      -- comment|status|assign|merge|regression|link|priority
  actor_kind  text NOT NULL,
  actor_id    text,
  data        jsonb NOT NULL DEFAULT '{}',
  inserted_at timestamp(6) NOT NULL
);
CREATE INDEX issue_activities_issue ON issue_activities (issue_id, id);

CREATE TABLE debug_artifacts (
  id            uuid PRIMARY KEY,                 -- art_
  project_id    uuid NOT NULL REFERENCES projects(id),
  kind          text NOT NULL,                    -- sourcemap|minified_source|dsym|elf|pdb|breakpad|proguard|source_bundle
  debug_id      uuid,
  release       text,
  dist          text,
  path          text,                             -- normalized "~/assets/index-4f9a.js"
  code_file     text,
  storage_key   text NOT NULL,                    -- original
  cache_key     text,                             -- processed (smc/symc/pgc)
  cache_format  smallint,                         -- bumped when symbolizer cache format changes → lazy reprocess
  size_bytes    bigint NOT NULL,
  features      jsonb NOT NULL DEFAULT '[]',
  last_used_at  timestamp(6),
  inserted_at   timestamp(6) NOT NULL,
  deleted_at    timestamp(6)
);
CREATE INDEX debug_artifacts_by_debug_id ON debug_artifacts (project_id, debug_id);
CREATE INDEX debug_artifacts_by_path ON debug_artifacts (project_id, release, path, dist);

CREATE TABLE crash_alert_rules (
  id              uuid PRIMARY KEY,               -- alr_
  env_id          uuid NOT NULL REFERENCES environments(id),
  name            text NOT NULL,
  match           text NOT NULL CHECK (match IN ('any','all')),
  conditions      jsonb NOT NULL,                 -- [{"type":"frequency","count":100,"window_s":3600}, ...]
  filters         jsonb NOT NULL DEFAULT '[]',
  actions         jsonb NOT NULL,                 -- [{"channel_id":"…"},{"type":"pagerduty","routing_key_secret":"sec_…"}]
  action_interval_s integer NOT NULL DEFAULT 1800,
  enabled         boolean NOT NULL DEFAULT true,
  created_by      text,
  inserted_at     timestamp(6) NOT NULL,
  updated_at      timestamp(6) NOT NULL
);
```

SQLite mapping follows 01 §5.3 (`uuid`→BLOB, `jsonb`→TEXT, `bytea`→BLOB, `timestamp(6)`→TEXT). Short numbers come from `UPDATE project_counters SET next_issue = next_issue + $n WHERE project_id = $p RETURNING next_issue` inside the IssueWriter tx. That is a row lock, not an advisory lock, and it is allowed on both dialects.

### 2.13 Ops (all generated into REST, MCP and agent tools)

Every Op here is in the Op registry, so it is served by the secret-key app REST API (`ket_sk_`, scoped by key permissions) as well as the dashboard, MCP and agent tools (R-3). Scripts reach the same Ops through the bridge. Nothing in crash reporting is dashboard-only: issue workflow, merges, rules, artifacts, alert rules and reprocessing are all Ops.

| Op | Permission | Confirm | Notes |
|---|---|---|---|
| `issues.list` / `issues.get` | `issues:read` | never | filters: status, substatus, level, client, release, assignee, priority≥, query (`is:` / `release:` / `tag:` mini-language) |
| `issues.update` (status, resolution, ignore, assignee, priority_override) | `issues:write` | never | bulk variant `issues.bulk_update` (≤ 1000 ids) |
| `issues.merge` | `issues:write` | destructive | v1 |
| `issues.comment` | `issues:write` | never | |
| `crashes.list` / `crashes.get` | `crashes:read` | never | PII-classified fields are masked for callers without `pii:read` (§5.4.3, OD-26) |
| `attachments.get` | `crashes:read` | never | presigned URL; audited as a sensitive read |
| `releases.create` / `releases.deploy` / `releases.list` | `releases:write` / `releases:read` | never | |
| `release_health.get` | `releases:read` | never | crash-free sessions/users and adoption per release and client |
| `artifacts.create_upload` / `artifacts.finalize` / `artifacts.list` / `artifacts.delete` | `artifacts:write` / `artifacts:read` | delete: destructive | |
| `crash_alert_rules.create/update/delete/list/test` | `alerts:write` / `alerts:read` | delete: destructive | `test` sends a sample notification |
| `grouping_rules.update` | `issues:admin` | production | `dry_run` returns the regroup preview |
| `crashes.reprocess` | `issues:admin` | always | v1 |


Added (Milestone E, #88): `crash_alert_rules.get` beside the listed `create/update/delete/list/test` (`test` has risk `egress`; `delete` is destructive), and `crash_settings.get/update` field `report_filter`.

Added (Milestone E, #89): `crashes.context` (`crashes:read`, §2.8 as built) and `attachments.get` (`GET /api/v1/environments/:env_id/crashes/:crash_id/attachments/:id`).

Added (Milestone E, #87): `issues.activities` (`issues:read`, paged), `issues.link` (`issues:write`, GitHub / Linear / Jira / other URLs, at most 20), `releases.deploys` (`releases:read`, env deploy markers), `grouping_rules.get` (`issues:read`), `ownership_rules.get` / `ownership_rules.update` (`issues:read` / `issues:admin`), and an `issue_id` filter on `crashes.list`. `issues.merge` has risk `destructive` (no unmerge). Not built here: `crash_alert_rules.*` (#88), `attachments.get` (#89), `artifacts.*` and `crashes.reprocess` (#86). `issue_stats_hourly` is not built: issue counts read `crash_occurrences` directly, whose sort key starts with `(env_id, issue_id)`.

Decided (formerly open)
- Deterministic UUIDv8 issue ids for `iss_` only (C4, ADR-03).
- Issue state stays per environment (01). "Resolve in all environments" is a bulk action over the project's environments that calls `issues.bulk_update` once per env; it is available in the UI and, like every Op, through the app API.

Risks
- Grouping quality decides whether the product feels good or noisy. Mitigation: a golden corpus of about 5k real-world stack traces (public crash datasets plus dogfooding) with expected groupings, run in CI on every grouping change. Changes ship as a new `grouping_version`, never by editing v1 in place.
- Holding crashes in the pipeline while `crash.report` runs (≤ 5 s) increases per-node in-flight memory. The bound is 256 in-flight × ≤ 1 MiB = 256 MiB worst case on the 8 GB reference node. Raise `KET_CRASH_PIPELINE_INFLIGHT` only on larger nodes.

---

## 3. Feedback (`Ket.Feedback`)

R-44 (25 §10): the feedback inbox becomes one support inbox of tickets (`Ket.Support`); each feedback row creates a ticket of type `feedback`, and the workflow fields (status, assignee, priority, tags) move to the ticket and stay readable through the `feedback.*` Ops. Triage, clusters (generalized into `Ket.Clusters`, 25 §17.1), surveys and NPS stay as below; email-in is built by 25 §12.2.

### 3.1 Capture surfaces

- **API**: `ket.feedback.send({message, kind?, rating?, email?, screenshot?: Blob, attachments?, links?: {crashId?, eventId?, conversationId?, messageId?, aiRequestId?}, metadata?})` → envelope item `ket.feedback` (+ `attachment` items). It goes to the same `/i/v1/envelope` endpoint. Server SDKs can submit with `ket_sk_` on behalf of any user.
- **Widget** (`@ket/js/feedback`, lazy chunk ≤ 14 KB gz excluding screenshot lib; `@ket/react` `<FeedbackButton/>`, `useFeedback()`): floating trigger or programmatic `open()`. Fields come from the dashboard (kinds, the configurable sentiment options of §3.6, email field on/off, required consent text) and are fetched at open time from `GET /i/v1/feedback/config` (§3.6). Shadow DOM, themable via CSS variables, i18n bundles, keyboard-accessible (focus trap, `aria-modal`, Esc), WCAG 2.2 AA contrast.
- **Screenshot**: DOM capture via `modern-screenshot` or `html-to-image` (both MIT) **[verify current maintenance; pick one at kickoff]**, lazy-loaded only when the user ticks "include screenshot". Elements with `data-ket-mask` / `[data-ket-block]` (and all `input[type=password]`, plus every input by default) are blurred or removed **before** rasterizing. The image is encoded as WebP ≤ 1600 px wide, ≤ 2 MiB. Annotation (draw, arrow, blur box) is v1. Native SDKs use `UIGraphicsImageRenderer` / `PixelCopy` with the same mask API (v1).
- **Crash report dialog** **[added]**: `ket.showReportDialog({crashId})` (or automatic after an unhandled crash, opt-in) is the widget pre-linked to `crs_…`.
- **Email-in** (later): `feedback+<env-token>@inbound…` parsing.
- **Estimated feedback**: the AI plan's `Ket.AI.Satisfaction` calls `Ket.Feedback.record_estimate/2` (§9). It is stored with `source = 'estimated'`, `estimated_score` and `rating = null`, and is never shown as "the user said". Estimates are readable only through members' sessions and secret-key Ops (`feedback.list` with `source=estimated`), never through public keys (OD-60).

As built (Milestone E, #90 widget): the widget lives in `packages/ui` (`@ket/ui/feedback`, framework-free Shadow DOM; `@ket/ui/feedback/react` with `useFeedbackWidget` and `<FeedbackButton client>`). `@ket/js` adds `ket.feedback.send/config/open/close` and `ket.showReportDialog({crashId?})` (default the last crash the page sent; the init option `feedback: {crashDialog: true}` opens it after each unhandled crash), all lazy chunks, and `@ket/js/feedback` re-exports the widget; `@ket/react` has `<FeedbackButton/>` (its own widget on the provider's client) and `useFeedback()`. `send` takes no `attachments` (the server keeps only the screenshot) and does not queue: it rejects with a `FeedbackError` (status, code, `retryAfter`) and the widget lets the user retry. Identifiers go only with a consent grant, as for crashes. Widget sources are `widget` and `crash_dialog`. Spike C-S5 skipped (Milestone E ruling): the default is `modern-screenshot` 4.7.0 (MIT, maintained), capturing the visible viewport; redaction runs on the clones before rasterizing (masked elements keep only a filled box); WebP, JPEG where the browser cannot encode WebP. Added: i18n bundles en/de/fr/es/it, `colorScheme` light/dark/auto, a `mask` selector option, `data-ket-unmask` (never for passwords), pixelating blur boxes, and the `kinds`/`options` subsets. The widget size is a harness line in `scripts/ci/sdk-size.mjs` (14 KB gz without the screenshot library), not measured here. Not built: the shadcn registry item (needs §5.3.5 hosting).

### 3.2 `ket.feedback` item JSON

```jsonc
{
  "feedback_id": "0193…",                // UUIDv7, dedupe
  "timestamp": 1763632800123,
  "kind": "bug",                         // bug|idea|praise|question|other (dashboard-configurable set)
  "sentiment": "positive",               // optional; the `value` key of a configured sentiment option (§3.6)
  "rating": 4, "rating_scale": 5,        // optional; numeric survey scales only (5, 10 NPS-like), not sentiment
  "message": "Coupon field does nothing", // ≤ 10,000 chars
  "email": "x@y.z",                      // optional; only if the widget showed the field and the user typed it
  "url": "https://app.example.com/checkout",
  "session_id": "…", "user": { "app_user_id": "u_123", "anonymous_id": "a_…" },
  "links": { "crash_id": "…", "event_id": "…", "ai": { "conversation_id": "…", "message_id": "…", "ai_request_id": "…" } },
  "screenshot_attachment": "state.webp", // filename of an attachment item in the same envelope
  "metadata": { "plan": "free" },        // ≤ 4 KiB
  "client": "web", "release": "web@1.4.2"
}
```

Edge path: auth → rate limit (feedback bucket: 10/min per anonymous_id and 100/s per env, default) → consent enforce (feedback is treated as user-initiated: allowed under `necessary`, but identifiers are stripped if `analytics` is denied, unless the user typed an email) → PII scrub of `message` per the env policy (default `flag_only` for contact data in feedback, because users often write their email on purpose; secrets are always redacted) → WAL stream `feedback` → ack.

Consumer `Ket.Feedback.Writer` (per node, coalescing): every 200 ms or 200 rows, one app-DB tx inserts `feedback` rows. It appends the CH `feedback_texts` rows and `$feedback` events, uploads the screenshot to `feedback-media` plus `object_refs`, then invokes `feedback.submitted` if deployed. That hook is sync (R-5): the writer awaits it (5 s deadline, per row, in parallel across the batch) and applies its effects (`feedback.set_category`, `feedback.add_tags`, `feedback.set_sentiment`) in one follow-up update before dispatching the `feedback.created` webhook / Slack. `feedback.submitted.background` is the async variant: it does not delay dispatch and its effects are rejected at deploy, as for `crash.report.background` (§2.4).

As built (Milestone E, #90): items arrive on the crash envelope path (`Ket.Crashes.Ingest` hands them to `Ket.Feedback.Ingest`): `ket.feedback`, Sentry `feedback` (`contexts.feedback`) and the legacy `user_report` (its crash's event id doubles as the feedback id, one report per crash), at most 10 per envelope. An item in the same envelope as a crash, or naming one (`links.crash_id`, a UUID or `crs_` id), gets `crash_id` and source `crash_dialog`. The feedback row and its after-write job (`Ket.Feedback.Jobs.Submitted`, queue `default`) are inserted in one app-DB transaction at the edge instead of a WAL stream and a per-node coalescing writer (feedback volume is low; the job is durable and retried). The job runs the sync hook (awaited) and its effects, queues `feedback.created` (deduplicated per row), writes the ClickHouse mirrors (existing `feedback` for SQL and exports, plus `feedback_texts`) with the effects applied, then the `$feedback` event through the edge server-ingest path. The screenshot is uploaded to `Ket.Storage` at the edge (PNG, JPEG or WebP by magic bytes, ≤ 5 MiB; the spool copy is deleted). Each envelope still costs one crash-bucket token; each item also takes the feedback bucket. Added: Op `feedback.create` (server/script submission, ids verified), the `feedback` live-tail stream, and a `category` column (the `feedback.set_category` effect and inbox field; `ai_category` stays triage's). Seams: PII scrubbing of `message` (#93) and client binding are not built.

### 3.3 Storage

```sql
CREATE TABLE feedback (
  id               uuid PRIMARY KEY,               -- fbk_
  env_id           uuid NOT NULL REFERENCES environments(id),
  client_id        uuid,
  source           text NOT NULL,                  -- feedback_source registry key (01 §4.8); built-ins widget, api, crash_dialog, survey, estimated, email
  kind             text NOT NULL,
  rating           smallint,
  rating_scale     smallint,
  sentiment_value  text,                           -- option `value` chosen at submit time (06 §3.6), frozen
  sentiment_label  text,                           -- label shown at submit time, frozen
  sentiment_score  real,                           -- option `score` at submit time, frozen
  estimated_score  real,                           -- 0..1, source = 'estimated' only
  message          text,
  contact_email    bytea,                          -- encrypted via Ket.Vault (PII)
  url              text,
  user_id          uuid, app_user_id text, anonymous_id text, session_id uuid,
  identity_verified boolean NOT NULL DEFAULT false, -- 01 §4.7
  crash_id         uuid, issue_id uuid, event_id uuid,
  ai_conversation_id uuid, ai_message_id uuid, ai_request_id uuid,
  screenshot_key   text,
  metadata         jsonb NOT NULL DEFAULT '{}',
  status           text NOT NULL DEFAULT 'new' CHECK (status IN ('new','triaged','in_progress','closed','spam')),
  assignee_member_id uuid,
  priority         smallint,                       -- 1..5, same semantics as crashes
  tags             jsonb NOT NULL DEFAULT '[]',
  ai_category      text,
  ai_sentiment_value text, ai_sentiment_score real, -- a configured option value (§3.6), score frozen at triage
  ai_urgency       smallint, ai_summary text, ai_language text,
  cluster_id       uuid,                           -- fcl_
  inserted_at      timestamp(6) NOT NULL,
  updated_at       timestamp(6) NOT NULL,
  deleted_at       timestamp(6)
);
CREATE INDEX feedback_inbox ON feedback (env_id, status, id DESC);
CREATE INDEX feedback_by_user ON feedback (env_id, app_user_id);
CREATE INDEX feedback_by_cluster ON feedback (cluster_id, id DESC);

CREATE TABLE feedback_clusters (
  id            uuid PRIMARY KEY,                  -- fcl_  (new prefix, §9)
  env_id        uuid NOT NULL REFERENCES environments(id),
  title         text NOT NULL,                     -- LLM-generated, editable
  summary       text,
  size          integer NOT NULL DEFAULT 0,
  issue_id      uuid,                              -- optional link to a crash issue
  status        text NOT NULL DEFAULT 'open',
  inserted_at   timestamp(6) NOT NULL,
  updated_at    timestamp(6) NOT NULL
);
```

```sql
-- CH 0070_feedback_texts.sql
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete
CREATE TABLE IF NOT EXISTS ket.feedback_texts {on_cluster}
(
  env_id UUID, ts DateTime64(3,'UTC'), feedback_id UUID,
  user_id UUID, app_user_id String, anonymous_id String,
  kind LowCardinality(String), rating Nullable(Int16), source LowCardinality(String),
  sentiment_value LowCardinality(String), sentiment_score Nullable(Float32),
  message String CODEC(ZSTD(3)),
  embedding_model LowCardinality(String),
  embedding Array(Float32),              -- empty until triage job fills via insert of a new version
  version UInt32,
  retention_days UInt16,
  INDEX idx_msg lower(message) TYPE ngrambf_v1(3, 65536, 3, 0) GRANULARITY 1
)
ENGINE = {replacing_engine}(version)
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, ts, feedback_id)
TTL toDateTime(ts) + toIntervalDay(retention_days);
```

As built (Milestone E, review fixes): the `feedback` row id is always a server-minted UUIDv7 (`fbk_`), so the
inbox is chronological; the client's `feedback_id` (Sentry `event_id`, `user_report` crash id) is stored as
`client_key`, unique per `(env_id, client_key)`, and only dedupes. A partial unique index on
`(env_id, ai_message_id) WHERE source = 'estimated'` keeps one estimated row per message. `url` keeps only absolute
http(s) URLs, NUL bytes are stripped from text (refused in metadata), and `email_field: false` / `screenshots: false`
are enforced at the edge. `Ket.Feedback.erase_subject/2` deletes a person's rows and screenshots (the DSR store of
#93 calls it); retention purge of app-DB rows and encryption of `feedback-media` stay open for #93.

### 3.4 AI triage and clustering [added, v1]

- **Off by default** (OD-28): feedback text goes to a third-party model provider, so an admin turns it on per env (`feedback.ai_triage`, Op `feedback_settings.update`). It requires an AI provider (04 §4.1) plus a model alias `feedback_triage` (and `embeddings` for clustering) configured by the self-hoster. Self-hosted Ket has no built-in model, and calls go through `Ket.AI.Proxy` so they are logged and budgeted like any other AI call (`$ai_request` with `feature = "feedback_triage"`).
- `Ket.Feedback.Jobs.Triage` (Oban `ai_async`) batches 20 feedback items per LLM call with a JSON-schema output `{id, category, sentiment (an enum of the env's configured option values, §3.6), urgency 1–5, language, summary ≤ 140 chars, is_spam}`. Results are applied in one tx. The budget cap per env per day defaults to 2,000 items, and anything beyond stays untriaged (visible).
- Embedding + clustering: embeddings are written to `feedback_texts` (new version row). Online assignment uses CH brute-force `cosineDistance` against cluster centroids per env (centroids are ≤ 1k per env and held in Elixir memory per job). Join if similarity ≥ 0.82 (tunable), else start a new cluster. A nightly `Ket.Feedback.Jobs.Recluster` recomputes centroids, merges clusters with centroid similarity ≥ 0.9, and regenerates titles/summaries for clusters that changed by > 20 %. There is no vector DB: a per-env feedback corpus (≤ 1M rows) scans in well under a second in CH.
- Suggested links: a cluster whose message centroid is close to an issue's title embedding gets "Possibly related to WEB-123". A human confirms; nothing auto-links.
- Privacy: triage sends feedback text to the customer's chosen provider. That needs the env setting `feedback.ai_triage = true` and is listed in the env's generated subprocessor/notice text (§5.13). PII redaction runs before sending (`Ket.Compliance.PII.scrub(text, :ai_outbound)`).

As built (Milestone E, #91): `Ket.AI` already depends on `Ket.Feedback`, so the model calls live in
`Ket.AI.FeedbackTriage` with the jobs `Ket.AI.Jobs.FeedbackTriage` (queue `ai_async`; a per-minute sweep of envs with
rows submitted in the last 24 h, or one env from the added Op `feedback.triage`, older rows included) and
`Ket.AI.Jobs.FeedbackRecluster` (04:13 UTC); the data side is `Ket.Feedback.Triage` and `Ket.Feedback.Clusters`.
Calls go through `Ket.AI.Internal` (`purpose = "feedback_triage"`) on the env's `feedback_triage` chat alias and
`embeddings` embedding alias. The model answers plain JSON (no provider-specific structured output) with `id` the
item's number in the prompt; invalid fields become null, rows the answer leaves out are still marked
(`ai_triaged_at`), an upstream failure marks nothing. `is_spam` moves a `new` row to `spam`. Settings added to
`feedback_settings`: `ai_triage_daily_cap` (default 2,000) and `cluster_threshold` (0.82). Centroids are stored in
the app DB (`feedback_clusters.centroid`, running means, loaded per batch) instead of recomputed from ClickHouse on
every job; the nightly pass recomputes them from `feedback_texts` embeddings. A re-mirror of a triaged row keeps its
newest stored embedding. A member-edited title (`title_edited`) is never regenerated. PII redaction uses the proxy's
detectors (`Ket.AI.Redact.PII`) until `Ket.Compliance.PII.scrub/2` exists (#93). Suggested issue links are not built:
no crash issue table with title embeddings exists yet; `feedback_clusters.link_issue` links by hand.

### 3.5 Surveys [added, v1]

- `surveys` (`srv_`, project definition + env state): types `nps`, `csat`, `ces`, `rating`, `single_choice`, `multi_choice`, `open_text` (a `rating`/`csat` question may carry its own `sentiment_options` override, §3.6), multi-question with branching (v1.1).
- Targeting reuses `Ket.Flags` rule compilation (cohorts, properties, percentage). A survey is evaluated like a flag at `/f/v1/evaluate` (`surveys: [...]` in the response) and rate-limited per user (no more than one survey per 14 days by default, via user KV `$survey_last_shown`).
- Responses are `ket.feedback` items with `source = 'survey'`, `metadata.survey_id`, and a `$survey_response` event for analytics (NPS trend insight template).

As built (Milestone E, #91): `Ket.Feedback.Surveys`; tables `surveys` (project definition, `key` unique per project,
`questions` JSON) and `survey_states` (per env: `status` draft, active, paused, completed; `targeting`
`{when: KEX, percentage}`; `starts_at` / `ends_at`). The survey type is per question (the survey's `type` is its
first question's): `nps` 0..10, `csat` 1..5, `ces` 1..7, `rating` 1..`scale`, `single_choice`, `multi_choice`,
`open_text`. Targeting is a KEX boolean compiled by `Ket.Flags.Expr` over the flag context
(`Ket.Flags.Snapshot.context/3` fills a verified caller's props, cohorts and User Store) plus a hashed percentage.
`/f/v1/evaluate` serves surveys only when the body asks `include: ["surveys"]`; at most one per user per
`survey_cooldown_days` (added setting, default 14); serving one writes `$survey_last_shown`, a response writes
`$survey.<srv_id>` and that survey is never served to the user again. A response carries `metadata.survey_id` and
`metadata.answers` (`{question_id: answer}`, validated per type, required questions enforced; without answers,
`rating` and `message` fill the first scored and open-text questions); the first answered scored question sets
`rating`/`rating_scale` and `sentiment` resolves against the first question carrying `sentiment_options`; responses are accepted while the survey is active or paused. `feedback.survey_id` is a
column (and CH `feedback.survey_id`). `$survey_response` carries `$survey_id`, `rating`, `rating_scale`,
`nps_category`, sentiment and `answers`. Ops: `surveys.list/get/create/update/delete/set_state/results/evaluate`
(`surveys:read|write`); `surveys.results` computes NPS (promoters 9-10, detractors 0-6), CSAT (% of 4-5), averages
and choice counts in Elixir over at most 100,000 responses.

As built (owner item 3h, 2026-12-01): questions take optional `other` (choice types: an "Other" choice, value
`other`, its text answered as `"<id>.other"`, ≤ 500 chars), `none` (multi_choice: an exclusive "None of these",
value `none`), `display` (`rating`: `numbers` or `stars`), `placeholder` (`open_text`) and `logic` (branching, no
longer "v1.1"): ≤ 10 rules `{if, value?, goto}` checked in order after the question; `if` is `answered` / `skipped`
on any type, `eq` `neq` `lt` `lte` `gt` `gte` with a score on the scale, `is` / `is_not` with a choice value (a
multi_choice `is` = includes); `goto` is a later question id (forward only, so no loops) or `end`.
`Ket.Feedback.Surveys.path/2` walks it: questions off the respondent's path are not required and their answers are
dropped. The SDK renders surveys: `@ket/ui/survey` (`createSurvey`: Shadow DOM, one question per step, the same
logic walk, the widget look `--ket-fb-*` with the env's `look` now also in the served `feedback_config`, i18n en/de/
fr/es/it) and `@ket/js` `ket.surveys.check()/show()/close()` (`/f/v1/evaluate` with `include: ["surveys"]`,
answers sent through `ket.feedback.send` with `source = "survey"`; `surveys.auto` shows one after init). The
in-app messages renderer of #214 (OXU-387) reuses this module instead of building a second one. Test responses: Op
`surveys.submit_test` (`surveys:write`) stores a response with `metadata.test = true` (only that Op sets it; a
client's flag is dropped), in any survey state, without a user; `surveys.results` leaves test responses out unless
`include_test` and counts them in `test_responses`, and `feedback.list` lists them only with `include_test`; the
after-write job skips them entirely (no hook, webhook, ClickHouse mirror, `$feedback` or `$survey_response`, no one
marked answered) and AI triage and clustering never take them.

Imported surveys (R-32, 14 Part B): a survey may be linked to a form on Google Forms, Typeform, Tally, Jotform, SurveyMonkey, Formbricks, LimeSurvey or Fillout (or any tool through the `form_webhook` kind); its questions map to the types above and its responses are imported as `source = 'survey'` feedback items with `metadata.import`, so results, the inbox, triage, cohorts and the `feedback.surveyResponse` hook treat them like native responses.

### 3.6 Configurable sentiment options [added, v1; owner ruling R-10]

The set of sentiment/rating choices is data, not a hardcoded enum.

- **Option schema** (`SentimentOption`): `{ value: string, label: string, icon?: string, score: number }`. `value` is a stable key (`^[a-z][a-z0-9_]{0,31}$`) and is what is stored, sent and used in scripts. `label` is the display text (≤ 40 chars; i18n bundles may override per locale). `icon` is an emoji or a built-in icon name (≤ 16 chars). `score` is a number in `[0, 1]` (0 worst, 1 best) used for all aggregation, so charts, the satisfaction estimator, AI triage and experiment metrics work for any option set. List order is display order.
- **Default set** (what the plan previously hardcoded: positive/neutral/negative, thumbs up/down): `negative` (label "Negative", icon thumbs-down, score 0), `neutral` ("Neutral", score 0.5), `positive` ("Positive", icon thumbs-up, score 1). Thumbs widgets use the lowest- and highest-score options.
- **Score range**: `score` stays in `[0, 1]` (owner confirmed, 2026-11-21).
- **Validation** (one function shared by the Op, dashboard and script deploy, applied to the project list and to an env override alike): 2 to 10 options; `value` unique and matching the pattern; `score` finite, in `[0, 1]` and unique within the list (so ordering is unambiguous). Violations return `400 invalid_input:sentiment_options`.
- **Configuration**: dashboard `/settings/feedback` (08) edits `sentiment_options` in `feedback_settings`, through Op `feedback_settings.get/update` (R-3, `feedback:write`, audited, also with `sk`). **Scope (owner, 2026-11-21: "Project default + env override")**: the options are set per project (the project default); an environment may override the whole list (not item by item), and clearing the override (`sentiment_options: null` at env scope) falls back to the project default. The Op takes `scope` = `{project}` or `{env}`, and `get` returns the stored value at that scope plus the `effective` list and its `source` (`env`, `project` or `builtin`). A new project starts with no stored list, so the built-in default set applies. **Per-survey override**: a `rating`/`csat` survey question may carry `sentiment_options` (same schema and validation). Precedence: survey question, then **env override ?? project default ?? built-in default set**. A widget instance may pass `options` only to subset or reorder configured `value`s.
- **Submit-time snapshot**: the server resolves `sentiment` (a `value`) against the effective list and stores `sentiment_value`, `sentiment_label` and `sentiment_score` on the `feedback` row, and `sentiment_value`/`sentiment_score` in CH `feedback_texts` and the `$feedback` event. History is never rewritten when the config changes; aggregation uses the stored score. An unknown value is rejected (`400 invalid_input:unknown_sentiment`), except a value removed within the last 24 h (the server keeps recent config versions), which is accepted for widgets that loaded the old config.
- **SDK delivery**: widgets fetch `GET /i/v1/feedback/config` (pk, ETag, `max-age=60`) returning `{version, kinds, sentiment_options, …}`; the same payload is embedded in survey definitions returned by `/f/v1/evaluate`. The widget falls back to the default set if the fetch fails.
- **Scripts**: `FeedbackContext` exposes `sentimentOptions` (the effective list) and `feedback.sentiment` (`{value, label, score} | null`). Effect `feedback.set_sentiment` takes a configured `value`; an unknown value is a logged no-op.
- **Downstream**: AI triage classifies into the configured `value`s; the satisfaction estimator (04 §13) maps its score to the nearest configured option; dashboards chart average `sentiment_score` and per-`value` counts grouped by stored value (removed options still appear, greyed).

As built (Milestone E, #90): `Ket.Feedback.Sentiment` (validation, resolution, nearest option) and `Ket.Feedback.Settings` store the settings under `"feedback"` in the project and environment `settings` JSON; besides `sentiment_options` they hold `kinds`, `email_field`, `screenshots`, `consent_text` and `ai_triage`, each resolved env ?? project ?? built-in. `feedback_settings.get/update` are project-scoped Ops with an optional `env_id` (the env scope); `get` returns `stored`, `effective` (with `version`, the widget ETag) and `source`. The 24 h grace keeps removed options (with `removed_at`) under `"sentiment_removed"` at the scope that removed them. Estimated feedback stores `estimated_score` and the estimator's `predicted_value`, `confidence`, `model_version`, `stage` and `signals` in `metadata`; `sentiment_*` stay null (never "the user said"). The estimator reads the effective options through a 30 s cache.

As built (widget studio, #298, owner 2026-11-30): the embedded widgets' look is the feedback settings key `look` (`Ket.Feedback.Look` validates it; env override ?? project default, whole value; `feedback_settings.get/update`, `feedback:write`, audited). Shape: `scheme` light/dark/auto; `accent`, `background` (`#rrggbb`) and `contrast` 0–100, from which `@ket/ui` `derive` computes every widget color in OKLCH and holds WCAG 2 minimums (text 4.5:1, controls 3:1) by moving lightness, the dashboard's 3-input rule; `radius`, `font`, `z`, `branding` (the "Powered by Ket" line, default on, feedback widget only), `vars` (CSS custom properties), `trigger` `{position, x, y, label ("" = icon only), icon, size}` and `strings` by locale (any widget text and kind label). Values that reach CSS refuse `;{}<>\`. It is served in `GET /i/v1/feedback/config` (`look`, so a change applies within the 60 s cache, no redeploy) and as `banner.look` in `GET /f/v1/bootstrap`; the feedback widget, crash dialog and `<ket-consent-banner>` apply it under the options passed in code (`look` option field by field, then `theme`/`strings`/`colorScheme` and outer CSS variables). The floating trigger shows once the config was read, so it never jumps. Surveys rendered by `@ket/ui/survey` take the same look (owner item 3h).

Added (R-38, 19): surveys (template and input kit), the consent banner, the feedback widget and the crash report dialog can each be replaced per env by a custom UI from the project repo (HTML or React), compiled on the server and loaded lazily; the built-in UIs here stay the fallback, and the widget look is the theme input of those UIs (19 §3, §7, §13.3).

Decided (formerly open)
- Widget look: neutral default theme with coss-inspired CSS-variable tokens (it ships inside the customer's app, not our dashboard). The React version is also a shadcn registry item (§5.3.5 for hosting) so coss/shadcn users get native-looking source.
- AI triage is off by default, even when a provider is connected (OD-28).

Risks
- DOM screenshots can capture sensitive content that is not marked. Mitigation: all inputs are masked by default, a preview is shown to the user before sending, and screenshots are encrypted at rest (§5.8) with a 1-year default retention.

---

## 4. Session replay (`Ket.Replay`) [added; tier later for web and mobile, OD-10]

**R-43 (2026-12-04) supersedes the tier:** replay is built in Milestone M (plan 24, roadmap #470–#478) for web and mobile, with network and console capture, triggers with a pre-buffer, heatmaps and links. The reservations below are used unchanged; where 24 differs from the sketch below (segment summaries, day-level object keys, wireframe mobile frames, `replay_recordings` and `replay_logs`), 24 wins.

Replay is **later** for both web and mobile (OD-10). v1 ships none of it: no recorder chunk, no `replay` WAL stream, no player route. What v1 does reserve so replay can land without format changes: the consent purpose bit `replay` (bit 3, §5.3.1), the `replay` retention kind and `object_refs.kind`, the envelope item name `ket.replay_segment`, and the `@ket/js/replay` entrypoint name (no code). When it lands it is opt-in per env.

Design (enough to keep those reservations honest):
- Recorder: `@ket/js/replay` lazy chunk built on rrweb 2.x (MIT). 2.0.0 packages appear in the releases; confirm `latest` on npm before pinning **[verify]** ([releases](https://github.com/rrweb-io/rrweb/releases)). Budget ≤ 45 KB gz lazy **[verify against rrweb record build]**.
- Privacy defaults: `maskAllInputs: true`, `maskAllText: true` (opt down to `maskTextSelector`), block `img/video/canvas/iframe` unless allowlisted, no network bodies, no console. These defaults can only be relaxed per env by `compliance:admin`, and the relaxation is audited. Requires consent purpose `replay` (bit 3).
- Sampling: `sessionSampleRate` (default 0) and `onErrorSampleRate` (default 1.0 when enabled). The recorder keeps a rolling 60 s in-memory buffer and uploads it only if an error, feedback or `ket.replay.flush()` happens. Most sessions upload nothing.
- Transport: segments every 10 s or 1 MiB raw, gzip via `CompressionStream`, envelope item `ket.replay_segment {session_id, seq, ts_start, ts_end, events, has_error}` + bytes. Segments are spooled like attachments (§2.3).
- Storage: object key `org/prj/env/replay/yyyy/mm/<ses>/<seq>.rr.gz` (encrypted), CH `replay_segments (env_id, session_id, seq, ts_start, ts_end, size, key, clicks, errors, urls Array(String), user_id, app_user_id, anonymous_id, retention_days)` ordered by `(env_id, session_id, seq)`, plus `object_refs`. Default retention 30 days.
- Player: dashboard lazy route (`rrweb-player` or `@rrweb/replay` + custom controls), deep-linked from crash (`?t=<ts-5s>`) and feedback.
- Capacity estimate: masked replay ≈ 20–60 KB per minute gz. At 1M uploaded sessions/month × 3 min ≈ 120 GB/month object storage. The CH index is negligible.
- Mobile replay (later): periodic wireframe snapshots of the view hierarchy (no pixels by default).

Open questions
- None. Tier is later (OD-10); v1 reserves only the names listed above, and the SDK size budget does not include the recorder.

Risks
- Replay is the feature most likely to capture special-category or children's data by accident. Mitigation: mask-everything defaults, disabled when children's mode is on (§5.11), consent required.

---

## 5. Legal compliance (`Ket.Compliance`)

### 5.1 Roles and frameworks

- Ket is self-hosted only (R-1). The self-hoster is the **controller** for its app's end users, or the **processor** when it runs Ket on behalf of its own business customers. The Ket project never receives data, so there is no DPA, SCC or subprocessor relationship with Ket itself, and Ket holds no certifications.
- What Ket provides: the controls in §5.3–§5.12 and a markdown compliance kit (§5.13) the self-hoster fills in for its own records, DPAs and audits.
- The self-hoster's own subprocessors are whatever it configures (AI providers, SMTP, S3 provider, Discord/Slack/PagerDuty channels, hosting). Ket generates that list from the install's configuration (§5.13) so it cannot drift.
- There is no formal support or security-patch window (OD-80): fixes ship when they ship. The compliance guide says so, so self-hosters record it in their own vendor/patch-management evidence.

| Framework | What the product must enable | Ket features |
|---|---|---|
| GDPR / UK GDPR | lawful basis + consent where needed, data minimization, DSAR (access, erasure, rectification, restriction, objection, portability) within 1 month (Art 12(3)), records, security, transfers | §5.3–§5.9, §5.13 |
| ePrivacy Art 5(3) / UK PECR | consent before storing or accessing device information unless strictly necessary. EDPB Guidelines 2/2023 read the technical scope broadly (pixels, URL tracking, IP-based tracking) **[verify final version]**. A cookieless mode is therefore **not automatically consent-free**, and the docs must say so. | consent modes, cookieless, banner |
| UK DUAA 2025 | a new exemption for low-risk analytics cookies (aggregate statistics, with clear information and an easy objection route); advertising still needs consent. Main DUAA provisions commenced in 2026; the exact cookie-exemption commencement date is **[verify]** ([gov.uk tracker](https://www.gov.uk/guidance/data-use-and-access-act-2025-plans-for-commencement), [HSF Kramer](https://www.hsfkramer.com/notes/data/2026-posts/uk-data-protection-and-privacy-reform-goes-live-what-you-need-to-know)) | `auto` mode region rule `GB → opt_out_with_notice for analytics` (customer-selectable) |
| CCPA/CPRA (+ CPPA regs) | notice at collection, opt-out of sale/sharing incl. **GPC**, limit use of sensitive PI, DSAR in 45 days, risk assessments (since 2026-01-01), ADMT rules from 2027-01-01 ([CPPA](https://www.cppa.ca.gov/announcements/2025/20250923.html)) | GPC honor, `marketing` purpose = sale/share, suppression, ADMT inventory (later) |
| Other US state laws (VA, CO, CT, TX, OR, …) | universal opt-out mechanisms (GPC) recognized in several states | GPC on by default |
| LGPD (Brazil) | legal bases, data subject rights; complete access statement within 15 days (Art 19 II) **[verify]** | DSR SLA config per request (`deadline_at`) |
| COPPA (amended rule; compliance date 2026-04-22) | verifiable parental consent; persistent identifiers only under internal-operations exception with notice of purpose ([Federal Register](https://www.govinfo.gov/content/pkg/FR-2025-04-22/html/2025-05904.htm)) | children's mode (§5.11) |
| UK Children's Code / GDPR Art 8 | high privacy by default for likely child users | children's mode |
| EU AI Act Art 50 | (1) inform people they are interacting with an AI system; (2) machine-readable marking of synthetic content (deadline moved by the Digital Omnibus, Reg. (EU) 2026/1744; dates differ across commentary **[verify]**); (1),(3),(4) apply from 2026-08-02 ([CMS](https://cms.law/en/aut/legal-updates/eu-ai-act-developments-key-political-agreement-on-the-digital-omnibus-on-ai-implementation-timeline-and-transparency-consultation), [Morgan Lewis](https://www.morganlewis.com/fr/blogs/sourcingatmorganlewis/2026/08/eu-ai-acts-transparency-rules-what-went-into-effect-on-2-august)) | §5.10 |
| SOC 2 / ISO 27001 (the self-hoster's own audits) | controls + evidence | §5.12 |

### 5.2 Data classification

Every field Ket stores has a class (declared in the Ecto schema module attribute `@data_classes` or the CH migration header). These classes drive redaction, retention defaults, DSR and export.

| Class | Examples | Default handling |
|---|---|---|
| `identifier` | `app_user_id`, `anonymous_id`, `device_id`, IP | consent-gated, DSR subject keys |
| `contact` | email, phone | PII detector `contact`; encrypted at rest when stored as a field |
| `secret` | passwords, tokens, card numbers, API keys | **always redacted at ingest** (cannot be disabled in production envs) |
| `special` | health, religion, sexual orientation (GDPR Art 9) | must not be sent. Schema-registry tag `special` → drop property. There is no automatic detector (too unreliable), only declared tags. |
| `content` | feedback text, AI prompts/completions, crash messages, replay | per-feature logging mode, shorter retention |
| `behavioral` | events, sessions, flag exposures | retention policy |
| `technical` | OS, browser, release | no special handling |

### 5.3 Consent management

#### 5.3.1 Purposes and modes

Purposes (bit positions in the consent bitmask, u16; carried per event in KPK at the fixed position defined in 02 §4.7, bit 14 = PRESENT, and in the envelope header `consent` key):

| Bit | Purpose | Gates |
|---|---|---|
| — | `necessary` (implicit) | flag evaluation without persistent id, crash capture without identifiers, feedback the user submits, consent records |
| 0 | `analytics` | events with persistent `anonymous_id`, sessions, identification, crash identity |
| 1 | `marketing` | messaging, attribution/UTM persistence, outbound destinations marked `marketing`. Under CCPA this is "sale/share". |
| 2 | `personalization` | behavior-driven flags/scripts that use the profile, user KV writes from events, satisfaction estimation |
| 3 | `replay` | session replay |
| 4 | `ai_logging` | storing AI prompt/response bodies linked to the user (metadata is always kept) |
| 5–14 | reserved | |
| 15 | `cookieless` flag | not a purpose: tells the edge the SDK is in cookieless mode |

Modes (env setting `consent.mode`, per-region override map):
- `opt_in`: nothing beyond `necessary` until granted. The SDK holds up to 100 events **in memory only** (never persisted) for up to 30 s or until a decision: flushed on grant, discarded on deny.
- `opt_out`: everything granted until denied (US-style).
- `cookieless`: no device storage at all. `analytics` events are allowed with a server-derived daily id (§5.3.4), while `marketing`, `personalization` and `replay` stay denied.
- `auto` (default for new envs, OD-20): `/f/v1/bootstrap` returns `consent_region` from GeoIP at the edge (bundled DB-IP Lite, MaxMind optional, OD-35). Default map: EEA + CH + GB → `opt_in` (GB switchable to `opt_out` analytics under DUAA), US states with UOOM → `opt_out` + GPC, BR → `opt_in`, everything else → `opt_out`. No region maps to `cookieless` by default (OD-21): EEA visitors get the opt-in flow, and `cookieless` is only ever an explicit per-env or per-region choice. The map is editable per env (Op `consent_configs.update`).

As built (Milestone E, #92): `GET /f/v1/bootstrap` (pk; an sk passes the end user's `?region=` for an SSR bootstrap, its own IP is never looked up) answers `{consent_region, consent_mode, gpc, banner}` through `Ket.Compliance.Banner.bootstrap/2`, from the cached env config; `banner.show` is false only under `show_only_opt_in` outside `opt_in`. Until it answers, the browser SDK in `auto` holds events in memory as under `opt_in`; an `opt_out` answer is cached with the identity for a day so a reload does not wait; a failed bootstrap sends without a recorded state and stores nothing (the edge decides); a `cookieless` region switches the SDK to cookieless mode at once. Mobile SDKs have no bootstrap call yet (the edge decides by region).

#### 5.3.2 SDK API (`@ket/js`; same shape in other SDKs)

```ts nocheck SDK types, not script API (grantAll(meta?) has no type)
type Purpose = "analytics" | "marketing" | "personalization" | "replay" | "ai_logging";
type ConsentState = Record<Purpose, "granted" | "denied" | "pending">;

interface ConsentOptions {
  mode?: "auto" | "opt_in" | "opt_out" | "cookieless";   // default "auto"
  respectGPC?: boolean;                                  // default true → marketing denied when navigator.globalPrivacyControl
  respectDNT?: boolean;                                  // default false
  tcf?: boolean;                                         // v1: read __tcfapi; map purposes 1,7,8,9,10 → analytics/marketing/personalization
  googleConsentMode?: boolean;                           // v1: mirror analytics_storage/ad_storage
  persistence?: "localStorage" | "cookie" | "memory";    // where the consent decision itself is stored (strictly necessary)
  policyVersion?: string;                                // customer's privacy-policy version; recorded with each decision
}

interface KetConsent {
  get(): ConsentState;
  set(update: Partial<Record<Purpose, boolean>>, meta?: { source?: "banner" | "api" | "settings"; bannerVersion?: string }): void;
  grantAll(meta?): void;
  denyAll(meta?): void;
  onChange(cb: (s: ConsentState) => void): () => void;
  readonly region: string | null;                        // from bootstrap, e.g. "EU", "US-CA"
  readonly mode: "opt_in" | "opt_out" | "cookieless";
}
```

- Every `set()` sends a `$consent` item (always allowed, `necessary`) that becomes a `consent_records` row: proof of consent with timestamp, purposes, policy version, banner version, source, and GPC/TCF strings.
- Revoking consent: the SDK deletes its own storage for the revoked purposes immediately (anonymous id for `analytics`, the replay buffer for `replay`), and future payloads carry the new bitmask.
- `ket.reset()` (logout) and `ket.forgetMe()` (local wipe plus a DSR `erase` request via a server-mediated endpoint; that needs `ket_sk_` on the customer backend, so `forgetMe` calls the customer-provided `onForgetMe` callback) **[added]**.

As built (Milestone E, #92):
- `ket.consent` is the `KetConsent` object above plus `ready` (resolves once the mode is known), `needsPrompt` (no valid decision and the banner should ask: none yet, another `policyVersion`, or older than `repromptDays`, default the banner's `reprompt_days`), `banner` (the bootstrap's config), `decidedAt` and `showSettings()` (dispatches `ket:consent-settings`). Added options: `repromptDays`, `bootstrap` (an SSR answer). The legacy `consent: "auto" | "granted" | "pending" | "denied"` shorthand and `optIn()` / `optOut()` (grant-all / deny-all) stay; a stored decision beats the app's option. `set()` keeps unnamed purposes' granted/denied state. Every change is dispatched as `ket:consent` on `window` by the SDK (not only the banner), so API decisions reach other tags too.
- The `$consent` record goes through the normal queue while analytics is granted, and alone through `POST /i/v1/e` (memory only, retried on the next decision or flush, explicit uuid) while it is not; `beforeSend` and sampling never see it. Properties: `purposes` (every purpose `granted` / `denied`), `policy_version`, `banner_version`, `source` (`banner`, `api`, `settings`, `tcf`), `gpc`, `tcf`. The edge stamps `region` and `mode` (the client cannot set them) and `Ket.Ingest.Rows` writes it to `events` and to CH `consent_records` (migration 0092: ids, enforced bitmask, purposes JSON, versions, source, GPC, TCF string, region, mode; `retention_days` fixed at 1825 until per-kind retention lands; DSR header `mode=pseudonymize`). `consent_records.list` (`compliance:read`, ids masked without `pii:read`, filters from/to/user/source/region, paged) reads it through `Ket.Compliance.Records`.
- TCF mapping: analytics = purpose 1 and (8 or 9), marketing = 1 and 7, personalization = 1 and 10; a TC string already recorded is not recorded again. Google Consent Mode v2 maps analytics → `analytics_storage`, marketing → `ad_storage` / `ad_user_data` / `ad_personalization`, personalization → `personalization_storage`, through `gtag` or the `dataLayer`. DNT (`respectDNT`) denies every purpose until a decision.
- `ai.headers()` carries `ket-consent` (the bitmask) once a decision exists (§5.3.3 step 4).
- Server SDKs (Node `@ket/js/node`, Go, JVM, Elixir) take a per-event `consent` purposes map (PRESENT plus the granted bits; a request scope may set it) and `setConsent` for a decision made in the customer's own UI. Android (`dev.ket:ket-android`): `setConsent(Map<Purpose, Boolean>)`, `grantAll`, `denyAll`, `consent()`, `onConsentChange`; the same proof and revocation rules. `@ket/react`: `useConsent()`.

#### 5.3.3 Server-side enforcement (`Ket.Compliance.Consent.enforce/3`, edge, before WAL)

The env snapshot holds `{mode, region_map, enforcement: :strict | :trust_sdk}`. For each payload:
1. Bitmask absent (old SDK or raw API) → derive from the env mode (opt_in → `0`, opt_out → all granted).
2. `analytics` denied → drop `anonymous_id`/`app_user_id`/`session_id` from crash and feedback items. Drop event items entirely, except `$consent` and the necessary built-ins (`$flag_exposure` without identifiers is kept only as aggregate counters, not rows).
3. `marketing` denied → strip `utm_*`, `gclid`, `fbclid`, `msclkid` and the `$referrer` query string. Mark the user `marketing_opt_out` (profile flag the Messaging/Pipelines plans must honor).
4. `ai_logging` denied → the AI proxy (via `x-ket-consent` header or the user's last recorded state from the profile cache) stores metadata only (§5.10).
5. Counters `ket_compliance_consent_dropped_total{purpose}`.
`ket_sk_` server traffic may set `consent` explicitly per event. If absent, the user's last recorded consent from the profile cache applies (with a ≤ 5 ms shard call and fallback to the env default).

#### 5.3.4 Cookieless mode

- The SDK stores nothing. Each request carries bit 15.
- Edge computes `anonymous_id = "ck_" <> base32(HMAC-SHA256(salt[env_id][utc_date], ip || "|" || user_agent || "|" || host))[0..20]`.
- As built (Milestone E, #92): the SDK side is complete: `consent: { mode: "cookieless" }` (or the legacy `cookieless: true`, or a region the env maps to `cookieless`) stores nothing, not even the decision unless `persistence` names a place, sends bit 15, disables identify/alias and grants only analytics. The `:cookieless` snapshot kind is not used: salts are insert-if-absent rows cached per node (`Ket.Compliance.Cookieless`), which gives every node the same id.
- `salt` is 32 random bytes per env per UTC day, created lazily by the first node that needs it (insert-if-absent into `cookieless_salts`, distributed via the `:cookieless` snapshot kind). It is **deleted after 48 h** by `Ket.Compliance.Jobs.RotateSalts`. Once deleted, ids cannot be recomputed even by the operator.
- IP is used only for the hash and GeoIP, then discarded (§5.4.1).
- Consequences (documented): no cross-day users, retention cohorts limited to the same day, no identify merges, no user KV.

#### 5.3.5 Cookie banner component

- `@ket/consent-banner`: a vanilla custom element `<ket-consent-banner>` (≤ 8 KB gz, lazy, Shadow DOM, CSS variables) plus a React wrapper, and a **shadcn-registry item** so coss/shadcn users can `npx shadcn add https://<ket-host>/r/consent-banner.json` and own the source. There is no docs site (R-4): every Ket install serves the registry JSON as a static file from the release, and the same file is committed in the repo.
- Config from the dashboard (env-level `consent_configs`): texts per locale, purposes shown, layout (bar/box/modal), links (privacy policy), "show only in regions requiring opt-in", re-prompt on `policyVersion` change, re-prompt interval (default 12 months).
- Built-in dark-pattern guards (compliance with the CNIL/EDPB/ICO guidance pattern): "Reject all" is on the first layer with the same visual weight as "Accept all", no pre-ticked purposes, a granular second layer, and a persistent "Privacy settings" re-open link (`ket.consent.showSettings()`) so withdrawing is as easy as giving. A11y: focus management, `role="dialog"`, labelled controls, works without a mouse.
- The banner calls `ket.consent.set` and emits `ket:consent` DOM events for third-party tags. Integration with the customer's other tags is via documented `onChange` examples (GTM, Consent Mode v2).

As built (Milestone E, #92): the component lives in `packages/ui` as `@ket/ui/consent-banner` (registers the element on import; a lazy chunk the app imports when `needsPrompt`) and `@ket/ui/consent-banner/react`; the registry source is `packages/ui/registry/consent-banner.tsx` (Tailwind, React), built by `pnpm --filter @ket/ui registry` into `packages/ui/registry/consent-banner.json` and `server/priv/static/r/consent-banner.json`, which `KetWeb.PathDispatch` serves at `/r/consent-banner.json` (a test fails when either copy is stale). The env config is `consent_configs.update` `banner`: `layout`, `purposes`, `texts` (locale → keys `title description accept_all reject_all customize save close settings` and `<purpose>` / `<purpose>_description`, ≤ 2000 bytes each, ≤ 50 locales), `default_locale`, `links` (`privacy_policy`, `cookie_policy`, `imprint`, http(s) only), `show_only_opt_in`, `policy_version`, `reprompt_days` (1..3650, default 365); `version` (the recorded `banner_version`) is a hash of the stored config, so any change is a new version. Element attributes `layout`, `locale`, `force`, `settings-link="off"`; theming by `--ket-banner-*` variables and `::part(panel|button|link)`; the floating "Privacy settings" button shows after a decision. Without a `ket` client the element only dispatches `ket:consent`. A guide for self-hosters is `docs/guides/consent.md`. The ≤ 8 KB gz budget (C-P28) is not measured here (no benchmarks); harness: add the entry to `scripts/ci/sdk-size.mjs`.

### 5.4 Ingest-time protection

#### 5.4.1 IP, geo, user agent

Env settings (snapshot `:privacy`):
- `ip_mode`: `drop` (default: GeoIP lookup, then discard), `truncate` (IPv4 /24, IPv6 /48, stored), `full` (stored; requires `compliance:admin` and is audited).
- `geo_precision`: `city` (default) | `region` | `country` | `none`.
- `ua_mode`: `parsed` (default: keep browser/os/device fields, drop the raw UA string) | `full`.
- Edge headers used for client IP: only from trusted proxies listed in `KET_INGEST_TRUSTED_PROXIES` (CIDRs; 01 §10.4). Otherwise the socket peer address is used.
- As built (Milestone E, #93): `Ket.Compliance.Privacy`, read into the `Ket.Ingest.EnvConfig` snapshot. `ip_mode` is stored as the env's existing `store_ip` setting (`drop` = `none`, `truncate` = `truncated`, `full`), so `privacy_settings.update` and the older `ingest.update_settings` agree; `geo_precision` and `ua_mode` live in `settings.privacy`. `ua_mode: full` keeps the raw UA in `properties.$user_agent`. These apply to events; crashes store no IP or geo, and their request `User-Agent` header is kept as sent.

#### 5.4.2 PII detection and redaction (`Ket.Compliance.PII`)

API (pure, no process calls):

```elixir
@spec scrub(term(), context :: :event_props | :crash | :feedback | :ai_outbound | :breadcrumbs, Ket.Compliance.PII.Policy.t()) ::
        {scrubbed :: term(), findings :: [%{class: atom(), detector: atom(), path: [String.t()]}]}
```

Detectors (built-in, v1 adds custom regex detectors per env):

| Detector | Class | Prefilter (cheap) | Validator |
|---|---|---|---|
| `credit_card` | secret | ≥ 13 digits in a run (with spaces/dashes) | Luhn + IIN length table |
| `iban` | secret | 2 letters + 2 digits prefix, length 15–34 | mod-97 |
| `us_ssn` | secret | `ddd-dd-dddd` shape | area/group rules |
| `jwt` | secret | `eyJ` | 3 base64url segments, header JSON parses |
| `api_key` | secret | known prefixes: `sk-`, `sk_live_`, `ghp_`, `github_pat_`, `xox[abp]-`, `AKIA`, `AIza`, `ket_sk_`, `-----BEGIN` | prefix-specific length/charset |
| `url_credentials` | secret | `://` + `@` | userinfo present |
| `sensitive_param` | secret | `?`/`&` key in `{password, passwd, pwd, token, access_token, secret, api_key, auth, session}` | — |
| `auth_header` | secret | header names `authorization, cookie, set-cookie, x-api-key, proxy-authorization` | always stripped |
| `email` | contact | `@` present | RFC 5322-lite regex |
| `phone` | contact | `+` or ≥ 9 digits | E.164 length 8–15 after normalization |
| `ip_address` | identifier | `.`×3 or `:`×2 | `:inet.parse_address/1` |

Implementation: one pass over each string with binary pattern matching to find prefilter candidates (most strings exit after a byte scan with no candidates). Only candidates run the precompiled `:re` validator. Policies are compiled per env into a closure in the snapshot.

Actions per class and context (env policy; defaults below):

| Class \ Context | event props | crash/breadcrumbs | feedback | ai_outbound (triage, satisfaction) |
|---|---|---|---|---|
| secret | redact | redact | redact | redact |
| contact | keep in declared `$email`/`$phone` traits, redact in other string props | redact | flag_only | redact |
| identifier (IP in text) | redact | redact | keep | redact |

- `redact` → `"[redacted:<detector>]"`. `hash` → `"h:" <> base32(HMAC-SHA256(env_pii_pepper, value))[0..16]` (pseudonymization: same input gives the same token, so funnels still work; docs state this is **not** anonymization). `drop_property`. `drop_event`. `flag_only` → keep the value and add `$pii_detected: ["email"]` so reviewers can find it.
- The schema registry (analytics plan) tags properties `pii`/`special`. Tagged properties use the tag's action and skip detection, which is faster.
- Findings are counted per env/detector (`ket_compliance_pii_findings_total`), and a sample (ids and paths only, never values) goes to the "PII review" queue (v1, Op `pii_findings.list`).
- As built (Milestone E, #93): spike C-S2 skipped, default pure Elixir (one byte pass plus one `:binary.matches/2` marker search per string, then only the candidate detectors' regex and validator). Decisions the table leaves open:
  - `phone` needs a `+` (E.164, 8–15 digits) or the national `(ddd) ddd-dddd` shape: a bare digit run is never a phone (order ids and epoch timestamps would be). `ip_address` IPv6 needs at least three groups (`std::map`, `::1` are not reported). `api_key` `-----BEGIN` covers PEM private keys only. `sensitive_param` also matches at the start of a string (a bare `query_string`) and after `#` (OAuth fragments), and adds `refresh_token`, `id_token`, `client_secret`, `apikey`, `sessionid`; map keys named like a sensitive param or an auth header have their whole value treated as that secret.
  - The kept person traits in event props are `$email`, `email`, `$phone` and `phone` (the common trait names in `set`/`set_once`).
  - Not scanned: tagged (`pii`) properties (their tag's action applies), request facts and technical context keys of events (`$os`, `$app_version`, ...: a 4-part version looks like an IPv4 address), and the structural fields of crashes (ids, stack symbols, debug images, versions, the consent-handled `user`). Frame source context lines are scanned.
  - Actions per class and context are the env's `settings.pii` (`pii_rules.update`): `actions` merged over the defaults, `disabled` built-ins, up to 50 `custom` detectors (`name`, `class`, PCRE `pattern`, run with a match limit and failing closed). The secret rules are enforced in production envs: secret detectors cannot be disabled and secret actions are `redact`, `drop_property` or `drop_event` only. An added `keep` action (no finding) is the default for identifiers in feedback.
  - `hash` uses a pepper derived per env from `KET_SECRET_KEY_BASE` (stored nowhere). `flag_only` sets `properties.$pii_detected` on events and `pii_detected` on crashes. `drop_event` drops the event (`pii_dropped` warning) or the crash (accepted 0, warning `pii_dropped`, attachments discarded); other redactions warn `pii_redacted` on events.
  - The crash normalizer keeps query strings and fragments again (`request.url`, `request.query_string`, `Referer`, breadcrumb URLs): the scrub redacts their secrets. The scrub runs in `Ket.Crashes.Ingest` (before dedupe, WAL and the live tail) and in `Ket.Ingest.Enrich` (before URL parsing), with the env's policy from the ingest snapshot (the strict defaults when it is unavailable).
  - Review fixes (Milestone E): secret key and parameter names compare downcased without `-`/`_` (`accessToken`, `client-secret`), and the parameter list adds `code`, `otp`, `key`, `sig`, `signature`, `X-Amz-*`, `session`; free text `Bearer <token>` (≥ 12 chars with a digit) is an `auth_header` finding. Structural skips are positional: crash top-level fields (`release`, `user`, `sdk`, ...) only at the top, frame/context leaves (`version`, `name`, `type`, ...) anywhere except inside `extra`, `tags`, `request` and breadcrumb `data`; event `$`-fields at the top of props only. Finding paths store keys that hold PII as `[redacted]` and cut segments at 64 chars. `pii_rules.test` hashes with a throwaway pepper per call (no oracle for the env's tokens).
  - The review queue is the app DB table `pii_findings` (`pif_`): per node at most one sample per (env, context, detector) a minute, up to 5 paths each, kept 30 days. The metric is tagged by detector and context, not env (unbounded tag values).
  - Owner ruling (2026-12-08, as built): the top-level `$flag` and `$variant` event properties (flag exposures; keys and variant names can look like card numbers) skip the scan by default, like `$session_id` and `$insert_id`. The env's `settings.pii.skip_flag_props` (`pii_rules.update`, shown by `pii_rules.list`, a switch on `/compliance/pii`) set to `false` scans them like any other property.

#### 5.4.3 Masking on read (OD-26)

- Members, API keys and agent runs without `pii:read` get PII-classified values **masked**, not hidden: `contact` values as `j***@e***.com` / `+44 *** *** 123`, `identifier` values in free text (IPs) as `[ip]`, and `flag_only` findings as `[masked:<detector>]`. Row shape and counts stay the same, so lists, charts and grouping still work.
- Masking is applied in the Op layer (one place) to crash payloads, breadcrumbs, feedback messages and contact emails, consent records and DSR subjects, so REST, MCP, agent tools, scripts and the dashboard behave identically (R-3).
- `pii:read` holders see clear values; each reveal of a masked field is a sensitive read in the audit log (§5.9).
- As built (Milestone E, #93): `Ket.Compliance.PII.mask/2` (every built-in detector whatever ingest disabled, plus the env's custom ones; `[masked:<detector>]` for secrets and custom detectors; crash structural fields skipped as at ingest) is applied by `crashes.get` (message and payload, breadcrumbs included) and `crashes.list` (message) for callers without `pii:read`, on top of the nulled user ids. Event and user properties keep the existing per-tag masking (`[pii]` for PII-tagged keys); free-text masking of untagged properties, feedback, consent records and DSR subjects follows with those Ops. The reveal audit is not added: `crashes.get` would audit every read.

### 5.5 Retention

#### 5.5.1 Policy model

`retention_policies (env_id, data_kind, days, updated_at)`. A missing row means the default. `data_kind` and defaults:

| data_kind | Store | Default | Min / Max |
|---|---|---|---|
| `events` | CH `events` (+ per-user rollups) | `environments.retention_days` (365) | 1 / 3650 |
| `sessions_release` | CH `release_sessions` | 90 | 7 / 3650 |
| `crash_occurrences` | CH | 90 | 7 / 3650 |
| `attachments` (incl. minidumps) | object storage | 30 | 1 / 365 |
| `debug_artifacts` | object storage (after last use) | 180 | 7 / 3650 |
| `feedback` | app DB + CH mirror | 730 | 30 / 3650 |
| `feedback_media` | object storage | 365 | 1 / 3650 |
| `replay` | object storage + CH | 30 | 1 / 365 |
| `ai_requests` (metadata) | CH (AI plan) | 90 | 1 / 3650 |
| `ai_bodies` | object storage / CH (AI plan) | 30 | 0 (= never store) / 365 |
| `script_invocations` | CH (scripting plan) | 14 | 1 / 365 |
| `flag_exposures` | CH (flags plan) | 90 | 7 / 3650 |
| `deliveries` | CH (messaging plan) | 180 | 7 / 3650 |
| `consent_records` | CH | 1825 (5 y: proof period; kept pseudonymized after erasure, OD-22) | 365 / 3650 |
| `audit_entries` | app DB | 365 (set 400 if the self-hoster runs a SOC 2 Type II with a 12-month window) | 90 / 3650 |
| `agent_transcripts` | app DB / CH (agent plan) | 90 (OD-27; DSR-covered) | 7 / 3650 |
| `user_kv`, `computed` (per user) | app DB | until the user is erased, or `inactive_days` (default off) | — |
| `dsr_records` | app DB | 1095 (3 y; needed to re-apply erasures after a backup restore) | 365 / 3650 |

#### 5.5.2 Mechanics

- **CH**: every CH table owned by any plan has a `retention_days UInt16` column populated at ingest from the env snapshot's value **for that table's data_kind**, and `TTL toDateTime(ts) + toIntervalDay(retention_days)`. The analytics plan must apply this per kind (§9). Physical removal happens at merges. The TTL merge interval is governed by `merge_with_ttl_timeout` (CH default 4 h) **[verify default on 25.8 LTS, the floor (OD-32)]**. The guarantee we document is **deleted within retention + 7 days**.
- **Shortening** a policy applies to new rows through TTL. For existing rows, `Ket.Compliance.Jobs.ApplyRetention` issues one lightweight `DELETE FROM ket.<t> WHERE env_id = {e:UUID} AND ts < {cutoff:DateTime64(3)}` per affected table (coalesced daily). It is the same path as DSR, so the same budget applies. **Lengthening** applies only to new rows; the UI states this ("existing data keeps its old expiry").
- **Object storage**: the daily `Ket.Compliance.Jobs.PurgeObjects` selects expired keys from `object_refs` (`ts + retention_days < now()`) in batches of 1,000, deletes them (S3 `DeleteObjects` / FS unlink), and leaves the refs to expire by their own TTL (+7 d).
- **App DB**: `Ket.Compliance.Jobs.PurgeAppData` deletes feedback, audit and DSR rows past retention in keyset batches of 1,000 per tx (≤ 50 ms).
- **As built (Milestone E, #94)**: `Ket.Compliance.Retention` holds the kinds table above (Ops
  `retention_policies.list/update`, `compliance:read` / `compliance:admin`, update `confirm: :always`; `days: null`
  resets a kind). The effective days per kind are in the env snapshot (`Ket.Ingest.EnvConfig.retention`) and stamp
  `retention_days` of events (+ sessions, heatmap points, per-user counts), flag exposures, crash occurrences and AI
  request rows; CH migration `0094_retention.sql` adds `object_refs` (the `0063` design above) and TTLs on
  `sessions` (`end_ts`) and `flag_exposures` (`day`). A shorter policy (or a shorter `environments.update`
  `retention_days` without an `events` row) schedules `ApplyRetention` for that env and kind at the next 02:30 UTC
  window, one pending job per env and kind (Oban unique), which reads the policy when it runs. `script_invocations`
  keeps its fixed 30-day TTL, so its kind defaults to 30 (not 14) with max 30, enforced by the daily
  `ApplyRetention` cron (02:31 UTC) for shorter policies. `PurgeObjects` (03:13 UTC) walks expired refs by keyset
  and leaves the refs to their TTL; a shortened object kind deletes the objects and then their refs. `PurgeAppData`
  (03:23 UTC) deletes audit entries per env (org-level entries and envs without a row use the default 365);
  `user_kv` inactive days delete the User Store keys and per-user `shard_state` rows (hook counters, idempotency
  replies; identity partitions are kept), `computed` inactive days tombstone per-user values (versions keep
  increasing, no change notification). `ai_bodies` stays the AI setting `body_retention_days` (04 §12.3) and is not
  a policy kind. Kinds whose stores do not exist yet (`sessions_release`, `debug_artifacts`, `deliveries`,
  `consent_records`, `agent_transcripts`, app-DB `feedback`, `dsr_records`) are stored and listed; their writers
  read `Retention.days/2` and add their tables to `Ket.Compliance.Retention.Stores`. Review fixes (Milestone E):
  `retention_policies.update` answers `existing_data: "not_enforced"` for those kinds and for the object kinds
  (no writer registers `object_refs` yet); the `users` / `user_devices` rollups (aggregating, no TTL) are deleted
  per key by merged `max(last_seen)` on a shortened `events` policy and past their stamped `retention_days` by the
  daily cron (args `{"sweep": true}`, so it never coalesces with a targeted job); `ApplyRetention` retries 30 times
  with backoff up to 1 h; an object ref with an invalid key is skipped instead of blocking later purges.
- Legal hold (later): `legal_holds (env_id, scope: env|user|issue, subject, reason, until)` suspends DSR erase and retention purge for matching data. Every hold is audited.

### 5.6 DSAR pipeline

#### 5.6.1 Requests

Op `dsr.create` (`POST /api/v1/environments/:env_id/dsr`; permission `dsr:write`; callable by members, service accounts and **`ket_sk_` keys** so customers automate it from their backend; agent/MCP need `confirm: :always` for `erase`):

```jsonc
{
  "type": "erase",                         // access | erase | object | restrict | rectify
  "subject": { "app_user_id": "u_123" },   // exactly one of app_user_id | anonymous_id | user_id | email
  "reference": "ZD-4411",                  // customer ticket id (optional)
  "deadline_at": "2026-12-20T00:00:00Z",   // default: type/region SLA (GDPR 30 d, CCPA 45 d, LGPD access 15 d)
  "options": { "retain_consent_proof": true, "include_derived": true },   // consent proof kept pseudonymized 5 y by default (OD-22)
  "rectify": { "set": { "$email": "new@x.y" } }   // only for type=rectify (profile properties only)
}
```

Response: a `dsr` object (`dsr_…`) with `status ∈ received | resolving | processing | logically_complete | complete | failed | canceled`, per-store task progress, and `report_url` once complete. Webhook events: `dsr.logically_complete`, `dsr.completed`, `dsr.failed`, plus `dsr.export_ready` for access requests.

DDL:

```sql
CREATE TABLE data_subject_requests (
  id              uuid PRIMARY KEY,                 -- dsr_
  env_id          uuid NOT NULL REFERENCES environments(id),
  type            text NOT NULL CHECK (type IN ('access','erase','object','restrict','rectify')),
  subject_kind    text NOT NULL,
  subject_value   bytea NOT NULL,                   -- encrypted (Ket.Vault)
  subject_hash    bytea NOT NULL,                   -- HMAC(env pepper, kind||value) for dedupe/lookup
  resolved_set_key text,                            -- object storage key of the resolved identity set (encrypted)
  status          text NOT NULL,
  options         jsonb NOT NULL DEFAULT '{}',
  reference       text,
  requested_by    text NOT NULL,                    -- actor id
  requested_at    timestamp(6) NOT NULL,
  deadline_at     timestamp(6) NOT NULL,
  logically_done_at timestamp(6),
  completed_at    timestamp(6),
  report_key      text,
  inserted_at     timestamp(6) NOT NULL,
  updated_at      timestamp(6) NOT NULL
);
CREATE INDEX dsr_env_status ON data_subject_requests (env_id, status, id);

CREATE TABLE dsr_tasks (
  dsr_id        uuid NOT NULL REFERENCES data_subject_requests(id),
  store         text NOT NULL,                      -- "ch:events", "app:user_kv", "objects", ...
  state         text NOT NULL,                      -- pending|running|done|failed|skipped
  attempts      integer NOT NULL DEFAULT 0,
  rows_affected bigint,
  batch_id      uuid,                               -- coalesced CH delete batch this task joined
  error         text,
  updated_at    timestamp(6) NOT NULL,
  PRIMARY KEY (dsr_id, store)
);

CREATE TABLE subject_suppressions (                 -- object/restrict + erasure watermarks
  env_id        uuid NOT NULL,
  subject_hash  bytea NOT NULL,                     -- HMAC(env pepper, "anon:"||id | "app:"||id)
  kind          text NOT NULL CHECK (kind IN ('erasure_watermark','object','restrict')),
  watermark_ms  bigint,                             -- drop events with ts <= this (erasure)
  expires_at    timestamp(6),                       -- watermark: requested_at + 30 d; object/restrict: null
  dsr_id        uuid,
  inserted_at   timestamp(6) NOT NULL,
  PRIMARY KEY (env_id, subject_hash, kind)
);
```

Data request form (R-32, 14 Part C): admins publish a form (hosted page `/p/v1/dsr/…`, widget, Op `dsr_submissions.create`) whose verified submissions become requests of this pipeline; it adds the types `opt_out_sale`, `limit_sensitive`, `appeal` and `manual`, a `jurisdiction` per request with deadline defaults, and the store `app:dsr_submissions`.

As built (Milestone H, #274): the types `opt_out_sale`, `limit_sensitive`, `appeal` and `manual`, `jurisdiction` (the older `region` values are its aliases), `submission_id`, `contact`, the status `rejected`, `dsr.update_status` and the `dsr.overdue` event come from the data request form (14 §14, §18).

#### 5.6.2 The store registry

```elixir
defmodule Ket.Compliance.DSR.Store do
  @type subject_set :: %Ket.Compliance.Subject{env_id: binary(), user_ids: [binary()],
          app_user_ids: [String.t()], anonymous_ids: [String.t()], device_ids: [binary()]}
  @callback name() :: String.t()                                        # "ch:events"
  @callback export(subject_set, Ket.Compliance.ExportSink.t()) :: {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  @callback erase([subject_set], opts :: keyword()) :: {:ok, non_neg_integer()} | {:error, Ket.Error.t()}  # batched
  @callback verify(subject_set) :: {:ok, remaining :: non_neg_integer()}
  @callback restrict(subject_set, boolean()) :: :ok | :unsupported                                       # v1
end
```

Stores in this plan: `ch:crash_occurrences`, `ch:release_sessions`, `ch:feedback_texts`, `ch:consent_records` (erase = pseudonymize, not delete, while `retain_consent_proof` is true: identifiers are replaced by the subject HMAC and the row keeps its 5-year TTL, OD-22), `ch:object_refs` + `objects` (deletes objects first, then refs), `app:feedback`, `app:issue_activities` (comments mentioning the subject are not erased; only `user`-linked fields are), `app:dsr` (self-redaction after the retention period).
Stores other plans must provide (§9): `ch:events`, `ch:users`/profiles/identity, `ch:sessions`, `ch:ai_requests` + AI bodies + conversations, `ch:script_invocations` (ctx snapshots), `ch:flag_exposures`, `ch:deliveries`, `app:user_kv`, `app:computed` (per-user values), messaging subscriptions/preferences, `valkey:ai_cache` (user-tagged entries), outbound destinations (notice only).
CI test `test/compliance/dsr_coverage_test.exs`: it parses every `priv/ch/migrations/*.sql` header (`-- ket:dsr …`) and every Ecto schema with `@data_classes` containing `identifier`, and fails if any table is neither handled by a registered store nor `exempt=<reason>`.

#### 5.6.3 Erasure sequence

```
t0   dsr.create (tx: dsr row + audit)                                  status=received
t0+  Jobs.ResolveSubject (Oban compliance)
       Ket.Users.resolve_subject(env, subject) → all user_ids, anonymous_ids, app_user_ids, device_ids
       write encrypted set to object storage; insert subject_suppressions(erasure_watermark, watermark=t0)
       → PubSub cfg:<env> (snapshot kind :suppression) → every edge drops events for those ids with ts ≤ t0
       create dsr_tasks for every registered store                     status=processing
t0+  per app-DB store: erase immediately (keyset batches)               (seconds)
t0+  per CH store: join the env's open delete batch (Ket.Compliance.DeleteBatcher, window 15 min or 1,000 subjects)
t0+15m  DeleteBatcher flush, per table:
       DELETE FROM ket.<t> WHERE env_id = {e:UUID}
         AND (user_id IN {u:Array(UUID)} OR anonymous_id IN {a:Array(String)} OR app_user_id IN {p:Array(String)})
       SETTINGS lightweight_deletes_sync = 1, mutations_sync = 0 [verify]
     (one mutation per table per env per window; rows invisible as soon as the mask is written)
     objects store: select keys from object_refs for the set → delete objects → lightweight-delete refs
     verify() per store → 0 visible rows                               status=logically_complete (target ≤ 1 h)
t0+24h  Jobs.SweepLate: re-run CH erase for events with ts ≤ t0 that arrived late (offline SDK queues; WAL replay)
weekly  Jobs.PhysicalPurge: for partitions where system.parts reports lightweight-deleted rows for a
        table with pending DSR batches: ALTER TABLE ket.<t> APPLY DELETED MASK IN PARTITION '<yyyymm>'
        (one partition at a time, ch_maint queue, off-peak window)  [verify system.parts column name]
        all batches of the DSR physically applied                       status=complete (target ≤ 30 d)
     completion report (JSON + human-readable HTML) to object storage; webhook dsr.completed
```

Notes:
- Erasure is subject-scoped: it removes the person's rows. Aggregates (`issue_stats_hourly`, `release_health_daily`, insight result caches) keep counts and HLL sketches, which hold no recoverable identifier. They are declared `exempt=aggregate` and the report lists them. Query result caches (Cachex, TTL ≤ 24 h) expire on their own. `env config_version` is not bumped.
- Tables with **projections** need `lightweight_mutation_projection_mode` set (`'rebuild'`), otherwise lightweight DELETE fails on them ([DELETE docs](https://clickhouse.com/docs/sql-reference/statements/delete)). This is a cross-dependency on every plan that adds projections.
- Mutations run sequentially per table ([DELETE docs](https://clickhouse.com/docs/sql-reference/statements/delete)), so coalescing is mandatory: 10k DSRs/day in one env becomes ≤ 96 mutations/day/table. A global cap of 4 concurrent DSR mutations per CH cluster (2 on single-node installs; ETS semaphore) keeps merges healthy. `system.mutations` is polled for completion, and stuck mutations (> 6 h) alert the operator.
- Non-replicated MergeTree: the `IN PARTITION` clause is needed for partition pruning ([DELETE docs](https://clickhouse.com/docs/sql-reference/statements/delete)). The DeleteBatcher derives the partition set from `min(ts)`/`max(ts)` per subject (cheap pre-query) and issues per-partition statements on single-node deployments.
- `anonymize` mode (alternative to delete for `events`: replace identifiers with a per-DSR random token and clear `pii`-tagged properties) is **v1, behind a flag**, using lightweight `UPDATE` (beta since 25.7, so present on the 25.8 LTS floor, OD-32; [docs](https://clickhouse.com/docs/sql-reference/statements/update)) or rewrite-by-reinsert as the fallback.
- **Backups**: backups cannot be edited. `dsr_records` are kept 3 years (§5.5.1). After any restore, `mix ket.compliance.reapply_erasures --since <backup_ts>` (also an Op, `compliance.reapply_erasures`) replays every erase with `requested_at > backup_ts`. The operator runbook makes this a mandatory restore step. Object-storage backups are protected by crypto-shredding only for whole-env deletion (§5.8); per-subject crypto-shredding of backups is not planned (OD-23 moot under R-1), and the self-hoster's backup retention is documented as the bound on how long erased data can survive in backups.
- Downstream copies (webhooks already delivered, warehouse exports, customer app DBs written by scripts) are outside Ket's reach. The report lists the active destinations, and the `dsr.completed` webhook lets customers propagate.
- Environment / project / org deletion uses `DROP`-like paths: CH `DELETE … WHERE env_id = X` per table (one mutation each) plus destroying the env data key (§5.8), finished by the weekly purge.

#### 5.6.4 Access / export

- `Jobs.Export`: for each store, `export/2` streams rows into an `ExportSink`, which writes `<store>.jsonl.zst` parts and builds a zip. CH reads use keyset pagination on the sort key with `LIMIT 50,000`. Objects (attachments, screenshots, replays) are included as files. A `manifest.json` lists stores, row counts and a field dictionary (generated from `@data_classes` / migration comments), and `README.html` gives a human-readable summary.
- Stored at `…/exports/yyyy/mm/exr_….zip` (encrypted). Download via Op `dsr.download` (presigned, 15 min, `data:export` permission, audited as a sensitive read). Auto-deleted after 7 days.
- Portability: the same JSONL is machine-readable. For `ket_sk_` callers the download link is returned in the webhook, so the customer's own backend delivers it to the data subject.

#### 5.6.5 Edge suppression check

The `:suppression` snapshot per env holds `%{subject_hash => {kind, watermark_ms}}` plus a boolean `any?`. At the edge, after decode: `if any?` → compute `HMAC(pepper, "anon:"||anonymous_id)` and `("app:"||app_user_id)` for each event (≈ 1 µs with `:crypto.mac`, cached per batch since batches share a user) → drop if `kind = object` or `ts ≤ watermark_ms`. When `any? = false` the cost is a single map read. Watermarks expire after 30 days. `object` entries are permanent until withdrawn.

#### 5.6.6 As built (Milestone E, #95)

- **Spike C-S3 skipped** (no measurements): default = ClickHouse lightweight `DELETE` through `Ket.Compliance.DeleteBatcher`, one statement per table per env window (no `IN PARTITION` split; OXU-346 revisits). The batch window is durable: queued `dsr_tasks` (state `queued`) plus one Oban-unique flush job per env (`Jobs.EraseStore {"env_id","flush"}`, 15 min or 1,000 requests); the `compliance` queue (limit 2 per jobs node) bounds concurrent DSR mutations instead of an ETS semaphore. `PhysicalPurge` runs Sundays 04:07 UTC (`ch_maint`), reading `system.parts.has_lightweight_delete`.
- Stores (`Ket.Compliance.DSR.Registry`): `ch:events` (events, heatmap points), `ch:users` (profiles, properties, rollups, devices, identity overrides, User Store change log, behavior vectors; the identity hot map forgets the ids), `ch:sessions`, `ch:crash_occurrences` (+ release sessions; attachment and minidump objects first), `ch:feedback_texts`, `ch:ai_requests` (requests, bodies and their objects, spend rollups, satisfaction, semantic cache), `ch:script_invocations` (+ ctx snapshot objects, and `script_logs` rows by `inv_id`: that table has no user column), `ch:flag_exposures`, `ch:policy_assignments`, `ch:revenue_events`, `ch:cohorts` (materialized members + the ids in static id-list cohorts), `objects` (`object_refs` objects, then refs), `app:user_kv` (keys + per-user shard state), `app:computed`, `app:feedback` (rows + screenshots), `app:ai_conversations` (conversations; `ai_jobs.user_id` cleared), `app:revenue` (customer/subscription links cleared, billing records kept). Subject columns come from the `-- ket:dsr` migration headers; the coverage test is `server/test/ket/compliance/dsr_coverage_test.exs` (Ecto schemas declare `__data_classes__/0`, exempt ones `__dsr_exempt__/0`). Issues and `issue_activities` hold no end-user ids (actors are members), so no `app:issue_activities` store; `ch:consent_records` (as built, Milestone E close: erase replaces the ids with a stable per-env pseudonym of the subject HMAC by `ALTER TABLE … UPDATE`, mutations waited for, and keeps the rows; `retain_consent_proof: false` deletes them instead; the delete batcher calls a store once per value of that option).
- Added over the DDL: `region` (`gdpr` 30 d default, `ccpa` 45, `lgpd` 15), `error`, `export_key`, `export_expires_at` on requests; `env_id` and `sweep` on tasks. An open request of the same type for the same subject is returned instead of a new one. `subject_hash` and the suppression hashes use a per-env pepper derived from `KET_SECRET_KEY_BASE` (stored nowhere).
- `restrict` drops at the edge like `object` and calls `restrict/2` on every store (all answer `:unsupported` today). `rectify` is applied by the Op through the profile `$set` path. Crash and feedback edge paths drop suppressed subjects too (warning `dsr_suppressed`).
- Export: `OFFSET` pages over the sorting key (shortcut, not a keyset seek); the zip is built in memory on the jobs node; the webhook `dsr.export_ready` carries a 7-day link, `dsr.download` a 15-minute one.
- Erase completion: `verify/1` of every store must return 0, else that store re-runs (10 attempts, then `failed`); `logically_complete` fires `dsr.logically_complete` and the `users.deleted` hook (`Jobs.UserDeleted`, one handler run per erased `usr_` id).

### 5.7 Data residency

- Residency is wherever the self-hoster deploys (R-1). Everything (CH, app DB, object storage, backups, Oban, workerd, symbolizer, AI logs) runs in the install. Multi-region = multiple independent installs. The compliance guide gives a residency checklist (CH, app DB, object storage bucket region, backup location, SMTP provider, AI providers, Valkey if configured, alert channels).
- **AI egress** is the one path where personal data can leave the install by default. Providers carry a `region` tag (`ai_providers.settings.region`). Env setting `ai.allowed_provider_regions` (list; default empty = any) makes the AI plan reject provider connections outside the list. Feedback triage obeys the same setting.

### 5.8 Encryption

- **In transit**: TLS 1.2+ (1.3 preferred) on all public listeners (Bandit or ingress), HSTS. App DB TLS is required in production (boot refuses `sslmode=disable` / non-TLS `libsql://` unless `KET_ALLOW_INSECURE_DB=1`). CH over HTTPS (`KET_CH_URL` https), Erlang distribution over TLS (01), S3 HTTPS. UDS for local sidecars only.
- **Secrets at rest**: `Ket.Vault` (01 §13). Additionally `feedback.contact_email`, `data_subject_requests.subject_value` and PagerDuty/Slack tokens (as `sec_` secrets).
- **Object storage**: `Ket.Storage.Encrypted` wraps any backend. It is on by default for kinds `crash-dumps`, `attachments`, `feedback-media`, `replay`, `exports`, `ai-bodies`, and off for `debug-artifacts` and `script-bundles` (not personal data, hot reads). Format (byte level):

```
offset size  field
0      4     magic "KENC"
4      1     version = 1
5      1     kid_len (n)
6      n     kid (UTF-8; env data key id, e.g. "env_…:3")
6+n    7     nonce_prefix (random)
13+n   4     chunk_size (u32 BE, default 65536)
17+n   …     chunks: ciphertext(chunk_size or less for last) || tag(16)
             nonce(12) = nonce_prefix(7) || counter(u32 BE) || last_flag(u8: 0x00 | 0x01)
             AAD = magic..chunk_size header bytes
```

  This is the STREAM construction: it stops truncation and reordering, supports streaming upload/download (minidumps up to 100 MiB never fully in memory), and allows random access by chunk for replay seeking. The per-env data key (AES-256) is stored wrapped by the keyring KEK in `env_data_keys (env_id, kid, wrapped_key, state active|retired|destroyed, inserted_at)`. Rotation creates a new active `kid`, and old objects stay readable with the retired key until they expire.
- **Crypto-shredding**: env deletion sets the env's keys to `destroyed` (wrapped key bytes overwritten), so objects in backups become unreadable. There are no per-subject keys (OD-23 moot under R-1); subject erasure relies on DSR plus `reapply_erasures` after restores (§5.6.3).
- **CH at rest**: an encrypted disk (`type: encrypted`, AES-256-CTR) in the CH storage configuration is recommended in the docs and set in our Helm/compose CH config **[verify config keys on 25.8 LTS]**, or the volume is encrypted at the infrastructure level. App DB: AlloyDB encrypts by default (CMEK optional). For local SQLite files, volume encryption is documented (libSQL encryption-at-rest support **[verify]**).
- **Key management** (OD-25, both v1): the default KEK is the env-var keyring (`KET_ENCRYPTION_KEYS`, ordered list, first = active). Optionally a KMS or Vault KEK (AWS KMS, GCP KMS, Vault Transit) via `KET_KMS_URI`; data keys are then wrapped and unwrapped by the KMS and cached unwrapped in memory only. Switching from keyring to KMS re-wraps `env_data_keys` rows in place (`mix ket.keys.rewrap`); object ciphertext is untouched.
- **As built (Milestone E, #96)**: `Ket.Storage.Encrypted` is inside the `Ket.Storage` facade (one backend today, FS): `put/2` seals the listed kinds when the key's env segment is a real `env_` id, `get/1` opens any object whose header names a kid of the key's own environment (objects stored in the clear before stay readable), `stream/1` opens chunk by chunk (`KetWeb.Objects` serves sealed exports as a chunked response; `local_path/1` answers `{:error, :sealed}` for them). The kind list is `config :ket, Ket.Storage, encrypt_kinds:`. `env_data_keys` rows are `Ket.Vault` envelopes (AAD `ket-env-data-key:<kid>`) with a `wrap_kid` column; kids `<env_id>:<n>`, created on first write. Without any vault backend objects are stored in the clear with a warning. Crypto-shredding runs in `Ket.Tenancy.delete_environment/1` (and `delete_project/1`, `delete_org/1` for their environments): every key `destroyed`, wrapped bytes overwritten, plus a `:0` tombstone so no new key is ever created for that env. Rotation is Op `env_data_keys.rotate` (`compliance:admin`), inventory `env_data_keys.list`; the rewrap of `env_data_keys` runs in the existing `vault.rewrap` job (no mix task: releases have no mix, as in 01 §13). Random access by chunk is a property of the format; no reader uses it until replay lands. Each object's chunks are sealed under `HMAC-SHA256(data key, "KENC1 object key" || nonce_prefix)` rather than the data key itself, so a collision of two 56-bit random prefixes under one long-lived data key never reuses a GCM (key, nonce) pair. Shredding runs in the same transaction as the soft delete.

### 5.9 Audit log (extends 01 §4.6 `audit_entries`)

- Coverage: every Op mutation (01). **Sensitive reads** are also audited (`audit_entries.op` with a `read:` prefix, e.g. `read:attachments.get`): attachment/screenshot/replay views, `pii:read` reveals, DSR exports, data exports, `secrets.reveal`, raw SQL editor queries (query hash + env), and the agent's reads of PII-classified data.
- Agent/MCP entries carry `actor_kind = agent|mcp`, `on_behalf_of = mem_…`, and `changes.agent_run = agr_…` so the full chain is visible.
- UI and API: `audit.list` (filters: actor, op, resource, time; keyset by `id`), CSV/JSONL export (`audit.export`, `data:export`).
- **Tamper evidence [added, v1]**: `Ket.Audit.Jobs.Checkpoint` runs daily per org and computes `root = SHA-256(prev_root || SHA-256(canonical_json(entry))…)` over that day's entries ordered by `id`. It stores `audit_checkpoints (org_id, day, entry_count, root_hash, prev_root_hash, inserted_at)` and optionally publishes the root to the org's SIEM sink or email. Verification is `mix ket.audit.verify --org … --from … --to …` / Op `audit.verify`. No per-insert chaining, so there is no per-org write serialization.
- **Streaming [v1]**: `audit_sinks` (S3 bucket prefix as JSONL hourly files; webhook with HMAC). Delivered via Oban `webhooks`.
- **As built (Milestone E, #96)**: `Ket.Audit.list/4` + Ops `audit.list` and `audit.export` (`audit:read`; export also needs `data:export`, JSONL or CSV text up to 10,000 rows a call, paged, formula cells prefixed with `'`; itself audited as `read:audit.export`); filters actor_id, actor_kind, op (exact or `prefix*`), resource_type, resource_id, project, env, key_id, request_id, from/to; keyset on `(inserted_at, id)`. Checkpoints: `Ket.Audit.Checkpoint`, job `Ket.Audit.Jobs.Checkpoint` at 00:13 UTC for every org with entries, backfilling missed days (at most 400 per run); the first root's `prev_root` is 32 zero bytes, a day without entries keeps the previous root; entry hash = SHA-256 of the canonical JSON (sorted keys, all columns, `inserted_at` ISO 8601). Ops `audit.verify` (statuses ok, mismatch, chain_broken, missing, pending; at most 366 days) and `audit.checkpoints` [added]; no mix task (releases have no mix). Sinks (`asi_`, Ops `audit_sinks.list/get/create/update/delete/test`, write Ops `compliance:admin`): webhook (Standard Webhooks headers, HMAC-SHA256 with the sink secret), syslog [added] (RFC 5424, tcp octet counting, tls, udp) and S3-compatible (SigV4 PUT, `<prefix>/<org>/<yyyy>/<mm>/<dd>/<HH>-<first id>.jsonl`, whole hours only); every entry is sent as its canonical JSON so receivers can recompute roots; job `Ket.Audit.Jobs.Deliver` every minute on queue `webhooks`, entries older than 60 s, per-sink cursor, `backfill` option. `publish_checkpoints` sends each root to the sink (email publishing is not built: no mailer yet), from the delivery job with a per-sink `checkpoint_day` marker, so a failed publish is recorded in `last_error` and retried; syslog defaults to `tls`. Checkpoint and verify fold each day 1,000 rows at a time. Sensitive reads: `Ket.Audit.SensitiveRead`; presigned object downloads are `read:objects.download` rows (actor_kind `link`), and every `pii_output` Op called by an agent or MCP actor is audited. A DSR redaction of `changes` after a checkpoint shows that day as `mismatch`.
- Retention: §5.5.1. Audit rows referencing an erased data subject are kept (legal obligation and security), but `changes` values of `identifier`/`contact` class are redacted by the DSR `app:audit` store.

### 5.10 AI-specific compliance

**Prompt logging** (cross-dependency with the AI plan, which owns storage):
- Env setting `ai.log_bodies` (admin-configurable default, OD-55): `full` | `redacted` (PII scrub `:ai_outbound` before storage) | `metadata_only` (**default for new envs**) | `off` (not even metadata beyond cost counters).
- Per-request override from scripts via `ctx.logMode("full" | "redacted" | "metadata" | "none")` (OD-55) and from callers via the header `x-ket-log: full|redacted|metadata|none` (`ket_sk_`/`ket_vk_`). The consent bit `ai_logging` always caps the result: when it is denied for the user, nothing beyond metadata is stored, whatever the script or header asks for. Children's mode (§5.11) forces `off` the same way.
- Virtual keys can force `metadata_only`.
- Bodies are stored in `ai-bodies` (encrypted) with their own retention (default 30 days).

**EU AI Act Art 50** (the self-hoster deploys both the dashboard agent, for its own members, and its app's AI features, for end users; Ket ships the controls that make the duties easy):
- Dashboard agent: a persistent "AI agent" label in the agent panel, a first-run disclosure, and agent messages visually distinct from human comments. Every agent-authored artifact (script versions, flags, comments, issue changes, alert rules) is machine-marked with `created_by = agt:<agr_id>`, `on_behalf_of = mem_…` in the resource and the audit row, and is exported in API responses as `provenance: {kind: "agent", agent_run_id}`. This is the machine-readable marking (Art 50(2) **[verify the final Omnibus date and scope for text]**).
- AI proxy: Ket is infrastructure, and the deployer duties (informing their end users) sit with the self-hoster. Ket helps with: (a) an optional response header `ket-ai-generated: 1` and an SSE comment line for streaming, (b) an SDK helper `<AIDisclosure/>` in `@ket/react`, (c) a markdown guide with Art 50 guidance and templates (§5.13).
- Satisfaction estimation infers satisfaction from text and interaction signals, not from biometric data, so it is **not** an "emotion recognition system" in the AI Act sense (that definition is biometric). It is still profiling under GDPR: it is gated by the `personalization` purpose and documented in the generated notice.
- AI literacy (Art 4) is the customer's duty. Ket provides docs.

**Automated decisions** (GDPR Art 22, CPPA ADMT from 2027-01-01) [later]: scripts and flags can carry a `decision_impact: none | personalization | significant` tag. `significant` requires a human-review path description, appears in the ADMT inventory export, and is blocked for users with an `object` suppression.

### 5.11 Children's data [v1]

- Env setting `audience: general | mixed | child_directed`. Per-user signal: SDK `ket.setChildMode(true)` or trait `$is_child: true` (set by the customer after their own age gate; Ket cannot determine age).
- For child users (or all users in `child_directed` envs), enforced at the edge:
  - purposes `marketing`, `personalization`, `replay` and `ai_logging` are forced denied;
  - `ip_mode = drop`, `geo_precision = country`;
  - no outbound destinations or messaging marked marketing;
  - AI bodies `off`;
  - the satisfaction estimate is disabled;
  - retention is capped at 90 days for events and 30 days for content;
  - persistent identifiers are kept only for internal operations (analytics, crash), which the customer must disclose under the COPPA notice requirement ([Federal Register](https://www.govinfo.gov/content/pkg/FR-2025-04-22/html/2025-05904.htm)).
- `child_directed` envs refuse to enable session replay and AI triage (UI and Op validation).

### 5.12 Audit-readiness controls for self-hosters (SOC 2 / ISO 27001 mapping)

Ket holds no certifications (R-1). This table maps controls Ket provides to SOC 2 Trust Services Criteria so a self-hoster can cite them in its own audit. The ISO 27001 Annex A mapping ships as a column in the same markdown file.

| TSC area | Control in product | Evidence Ket can export |
|---|---|---|
| CC6.1 logical access | RBAC (01 §4.5), SSO/OIDC (v1), 2FA enforcement per org **[added v1]**, session timeout, PAT expiry ≤ 1 y | member/role list, 2FA status, key inventory (age, last used, scopes) |
| CC6.2/6.3 provisioning and review | invitations, SCIM (later), **access reviews [added v1]**: quarterly task listing members, roles, keys, with sign-off recorded in audit | access review records |
| CC6.6 boundary protection | edge/app/admin port separation, SSRF guard on end-user-supplied URLs, CSP | config dump (redacted) |
| CC6.7 transmission | TLS everywhere (§5.8) | TLS config report |
| CC6.1 encryption at rest | Vault, `Ket.Storage.Encrypted`, keyring or KMS KEK (OD-25), CH encrypted disk | key inventory (kids, rotation dates) |
| CC7.2 monitoring | audit log, sensitive-read audit, alerting on audit anomalies (v1: mass export, key creation by new member) | audit export, checkpoint roots |
| CC8.1 change management | script versions + deployments + rollback, production approvals (01 §4.5), audit of every deploy | deployment history |
| CC7.4 incident response | runbooks in the markdown docs (ops section), status of DSR/retention jobs | job logs |
| CC9.2 vendor management | Ket has no support or patch SLA (OD-80); the self-hoster tracks releases itself | installed version + release-notes link in the evidence pack |
| A1.2 availability | health endpoints, backups (deployment docs), restore drills incl. `reapply_erasures` | restore drill log template |
| C1.2 / P4.2 disposal | retention jobs, DSR completion reports, crypto-shredding | retention run log, DSR certificates |
| P-series privacy | consent records, notices, DSAR SLAs | consent ledger export, DSR SLA report |

Compliance center UI (v1): the dashboard section `Settings → Compliance` with consent config, privacy settings (IP/geo/UA), PII rules, retention table, DSR queue with SLA countdown, audit log, access reviews, the generated subprocessor list (from configured providers and channels), and "Download evidence pack" (zip of the exports above, Op `compliance.evidence_export`, `compliance:admin`). Each panel is backed by Ops, so the app API gets the same data (R-3).

- **As built (Milestone E, #97)**: the table lives in code as `Ket.Compliance.Controls` (TSC, ISO 27001:2022 Annex A ids, status `built`/`planned`, evidence files); `mix ket.gen.compliance` writes `docs/compliance/control-mapping.md` and `toms.md` from it and `Ket.Compliance.KitTest` fails when they are stale. Evidence pack `Ket.Compliance.Evidence` (Op `compliance.evidence_export`, `compliance:admin`, org scope, audited as a sensitive read, `days` 1..366, default 90): zip of `README.md`, `controls.json`, `version.json`, `config.json` (`Ket.Config.redact/1`), `members.json` (roles, project roles, 2FA, `require_2fa`/`require_sso`), `keys.json` (no tokens), `encryption.json` (vault status, env data keys), `audit.jsonl` (canonical JSON, at most 50,000 entries) + `audit_checkpoints.json`, `deployments.json` (deploy/rollback/promote/approval audit rows), `jobs.json` (compliance/audit Oban rows still in the table), `dsr.json` (deadlines, on-time, no subject values), `retention.json`, `consent.json`, `subprocessors.json/.md`; stored as one object per org (`<org>/compliance/evidence.zip`, replaced by the next export, unsealed: `Ket.Storage.Encrypted` keys are per env) behind a 15-minute link. Not built here (no backend yet): access reviews (`access_reviews.*`), SSO, audit anomaly alerts, consent-ledger export (consent configs only); the catalog marks them `planned`. The compliance center UI is a dashboard task.

### 5.13 Self-hoster compliance kit (markdown in the repo, `docs/compliance/*.md`)

Markdown only (R-4): no docs site and no docs domain. The files live in the repo, are served by llms.txt and the docs MCP, and only the latest version is kept (OD-78). Generated files are rebuilt in CI from code and fail the build when stale. Templates are starting points for the self-hoster's counsel, not legal advice.

| Doc | Tier | Notes |
|---|---|---|
| Technical & Organisational Measures (TOMs) | v1 | generated from §5.8/§5.9/§5.12, so docs cannot drift from controls |
| Self-hosted compliance guide (roles, residency checklist, backups + `reapply_erasures`, encryption and key setup, no support window per OD-80) | v1 | |
| DPA / Art 28 template for self-hosters that run Ket as a processor for their own customers, with SCC (2021/914) / UK IDTA guidance | v1 | template; the self-hoster is the contracting party |
| Subprocessor list generator | v1 | Op `compliance.subprocessors` lists the install's configured AI providers, SMTP, object storage, alert channels and outbound destinations; exported as markdown/JSON for the self-hoster's own notice |
| Security overview | v1 | |
| Records of Processing (Art 30) template, DPIA templates (analytics, replay, AI proxy, satisfaction estimation) | v1 | |
| Privacy-notice snippet generator **[added]** | v1 | Op → text listing what this env collects, based on enabled features, purposes and the generated subprocessor list |
| Cookie/consent guide (modes, `auto` regions, banner, GPC, TCF, Consent Mode) | v1 | |
| EU AI Act guidance for apps using the AI proxy | v1 | |
| DSR API guide + webhook reference | v1 | generated markdown reference from the Op registry |

R-41 (22 Part C) turns the DPA, subprocessor list, Records of Processing and privacy-notice rows into product features: templates and generated documents in the dashboard (`legal` permission), policies hosted at public URLs, sub-processor change notices, built-in e-signature and e-sign integrations, a public request page and a BAA template for the self-hoster's own customers (OD-24 still holds for Ket itself). The repo templates above stay as the markdown kit.

- **As built (Milestone E, #97)**: `docs/compliance/` holds README (index, "templates, not legal advice"), self-hosted-guide, security-overview, dpa-template (Art 28, SCC 2021/914 Modules 2/3, UK IDTA/Addendum), records-of-processing (Art 30(1) and 30(2)), dpia-templates (analytics, replay, AI proxy, satisfaction), subprocessors, cookie-consent-guide, ai-act-guidance, and three generated files: control-mapping.md, toms.md and dsr-api.md (compliance-toolset Ops from the registry plus the DSR webhook events), all from `mix ket.gen.compliance`. `llms.txt` links the kit. Op `compliance.subprocessors` (`compliance:read`, org scope) = `Ket.Compliance.Subprocessors.list/1`: boot-config app DB/ClickHouse/Valkey/object-storage hosts (`infrastructure`), the KMS, AI providers and search providers (plugin `Ket.AI.ComplianceSource` through the `Subprocessors.Source` behaviour, called by module name since AI depends on Compliance), webhook endpoints, export destinations and audit sinks; host only (no credentials, paths or queries), entries with the same category/name/host merged with a `count`; returns `items` and `markdown`. SMTP and crash alert channels are not configurable yet, so they are not listed. Op `compliance.privacy_notice` (`compliance:read`, env scope) = `Ket.Compliance.PrivacyNotice`: data kinds with a retention and their days, the consent mode, non-infrastructure subprocessors of the org/project/env, DSR deadlines.

Answered (formerly open)
- Default consent mode for new envs: `auto` by region (OD-20). EEA gets `opt_in`, never a cookieless default (OD-21).
- Consent proof after erasure: kept pseudonymized (subject HMAC) for 5 years by default (OD-22; `retain_consent_proof` can be set to false per request).
- Per-subject crypto-shredding of backups: dropped, moot under self-host only (OD-23, R-1).
- Cloud jurisdictions and HIPAA/BAA: dropped, moot (OD-24, R-1). A self-hoster with HIPAA needs uses the same controls and its own BAA chain; the compliance guide lists which Ket stores can hold PHI.

Risks (compliance)
- Lightweight DELETE cost on very large envs (billions of rows) is unproven at our coalescing pattern. **[spike C-S3]**. Fallback: per-user-partitioned `events_by_user` projection is too costly, so instead raise the batch window to 24 h for huge envs (still within the 30-day legal window) and rely on the edge watermark plus query-time exclusion for immediacy.
- The cookieless mode's legal position differs by country (ePrivacy is read broadly). Marketing it as "no consent needed" would be a legal liability. Docs and UI must say "reduces, does not remove, the need for consent; ask counsel".
- Regulation dates moved during 2026 (Omnibus). All dated claims in docs carry a "last reviewed" date and are owned by a named person.

---

## 6. Performance budgets

Reference hardware (OD-39): **4 vCPU / 8 GB / NVMe per node**, single-node topology as the headline (OD-38). Earlier drafts used 8 vCPU / 16 GB. Values marked **est.** were re-based from those drafts and must be confirmed by the first benchmark run on the reference box. CPU-bound throughput was scaled with core count; per-request latency, per-core rates, disk/S3-bound paths and client-side SDK budgets were left unchanged where the bottleneck is not node CPU. CH-backed queries use fewer threads per query on 4 vCPU, so their latency was raised, not just their throughput lowered. These budgets must stay within 01 P19 (crash ingest) and P20 (symbolication) once 01 re-bases them.

| # | Path | Throughput | p50 | p99 | Memory | Design lever | Benchmark (CI) |
|---|---|---|---|---|---|---|---|
| C-P1 | Crash envelope accept at edge (5 KB event, no attachment) | 2.5k env/s/node (est.; CPU-bound decode + normalize + PII) | 2 ms | 10 ms | in-flight parse ≤ 1 MiB/item; ≤ 256 MiB total | streaming parse, normalize pure, WAL ack, no symbolication or grouping on the request path | `bench/k6/crash_ingest.js` nightly, thresholds `p(99)<10`; `server/bench/crash_normalize.exs` Benchee PR gate |
| C-P2 | Sentry envelope accept (same payload via SentryCompat) | 2k env/s/node (est.) | 2.5 ms | 12 ms | same | field map is a pure function | `bench/k6/sentry_envelope.js` |
| C-P3 | Attachment accept (1 MiB) | 200 MiB/s/node (NVMe/network-bound; unchanged, confirm) | 8 ms | 40 ms | streaming, ≤ 64 KiB buffers | spool to WAL dir, async upload | `bench/k6/crash_attachments.js` |
| C-P4 | Crash visible in issue list, no symbolication needed | — | 2 s | 10 s | — | pipeline + 1 s batcher flush + IssueWriter 250 ms (timer-bound) | `e2e/crash_freshness` |
| C-P5 | Crash visible, JS symbolication, warm cache | — | 3 s | 15 s | — | release-affinity routing | `e2e/crash_freshness?symbolicate=js` |
| C-P6 | First crash of a new release (cold caches, 20 MiB map pre-processed at upload) | — | 5 s | 60 s | — | caches built at upload, not at crash time | `e2e/crash_freshness?cold=1` |
| C-P7 | Symbolize JS event (30 frames), warm | 1k events/s per symbolizer at the default 2 threads (est.; linear in threads) | 1 ms | 10 ms | sidecar RSS ≤ 1 GiB + mmap, cgroup 1.5 GiB | SourceMapCache mmap, no JSON source map parse at crash time | `native/symbolizer/benches/js.rs` (criterion) PR gate > 10 %; `server/bench/symbolicate.exs` end-to-end over UDS |
| C-P8 | Symbolize native event (50 frames, symcache warm) | 500 events/s (est., 2 threads) | 3 ms | 30 ms | same | SymCache binary search | `benches/native.rs` |
| C-P9 | ProGuard deobfuscation (40 frames, warm) | 750 events/s (est., 2 threads) | 2 ms | 20 ms | same | pre-built proguard cache **[verify crate cache format]** | `benches/proguard.rs` |
| C-P10 | Minidump stackwalk (≤ 10 MiB dump, CFI warm) | 10/s (est., 2 threads) | 150 ms | 3 s | ≤ 512 MiB per dump | two-pass module resolve, CFI from symcache | `benches/minidump.rs` |
| C-P11 | Artifact processing (20 MiB source map → SMC) | — | 1.5 s | 5 s | ≤ 1 GiB | one-time conversion at upload (single-threaded; unchanged) | `benches/process_artifact.rs` |
| C-P12 | Artifact processing (500 MiB dSYM → SymCache) | — | 25 s (est.) | 90 s (est.) | ≤ 1.5 GiB (default cgroup); dSYMs > 500 MiB need `KET_SYMBOLIZER_MEMORY_MAX` raised | streaming debuginfo | same |
| C-P13 | Fingerprint + issue id (5 KB event) | ≥ 50k/s/core | 15 µs | 50 µs | — | pure function, deterministic id, no lookup | `server/bench/fingerprint.exs` PR gate |
| C-P14 | PII scrub, clean short strings (≤ 64 B) | — | 0.3 µs | 1 µs | — | binary prefilter, regex only on candidates | `server/bench/pii_scan.exs` PR gate |
| C-P15 | PII scrub, mixed text (crash message / feedback) | ≥ 200 MB/s/core | — | — | — | same | `server/bench/pii_scan.exs` |
| C-P16 | PII + consent enforcement overhead on 01 P1 (packed ingest) | keeps 01 P1 (re-based by 01) within 10 % | — | adds ≤ 1 ms to P1 p99 | — | per-env compiled policy; tagged properties skip detection | `k6/ingest_packed` with default policy vs `policy=off`, delta ≤ 10 % CPU |
| C-P17 | Edge suppression check | — | 0 (no tombstones) / 1 µs | 2 µs per event | ≤ 64 B per tombstone | `any?` short-circuit, HMAC cached per batch | `server/bench/suppression.exs` |
| C-P18 | Feedback submit at edge (no screenshot) | 1k req/s/node (est.) | 2 ms | 10 ms | — | WAL ack, coalesced app-DB writer | `bench/k6/feedback_submit.js` |
| C-P19 | Feedback inbox list (50 rows) / issue list (50 rows) | 250 req/s (est.; app DB on the same node) | 10 ms | 50 ms (01 P18) | — | app-DB indexes `feedback_inbox` / `issues_list`, keyset | `bench/k6/api_issues.js`, `api_feedback.js` |
| C-P20 | Issue detail (stats 14 d + latest occurrence) | 100 req/s (est.) | 80 ms (est.) | 400 ms (est.) | — | `issue_stats_hourly` aggregate + `ORDER BY (env_id, issue_id, ts)` | `bench/query_fixtures/issue_detail` (100M occurrences fixture) |
| C-P21 | Release health 30 d (crash-free sessions/users) | 10 concurrent (est.) | 250 ms (est.) | 1.5 s (est.) | — | `release_health_daily` uniq states | `bench/query_fixtures/release_health` |
| C-P22 | Alert: occurrence → notification sent | — | 5 s | 30 s (incl. 5 s hook deadline) | — | in-memory rules + shard counters, Oban unique | `e2e/alert_latency` with mock Discord/PagerDuty |
| C-P23 | DSR erase, logically complete (100M-event env, 1k subjects in batch) | ≥ 5k subjects/h/env (est.) | 35 min (est.) | 1 h (target; the 1 h promise in §5.6.3 depends on it) | CH mutation memory per settings | coalesced lightweight DELETE | `e2e/dsr_delete` nightly on fixture; weekly at 1B rows |
| C-P24 | DSR physical purge | — | 7 d | 30 d | — | weekly `APPLY DELETED MASK` per partition | `e2e/dsr_purge` (accelerated clock: forced run, checks `system.parts`) |
| C-P25 | DSR export (subject with 1M events + 100 objects) | — | 4 min (est.) | 12 min (est.) | ≤ 256 MiB job memory | keyset CH reads, streaming zip | `e2e/dsr_export` |
| C-P26 | Retention object purge | ≥ 5k objects/s (S3-bound; unchanged) | — | — | — | `DeleteObjects` 1k/req, 4 parallel | `e2e/retention_purge` against Garage in CI |
| C-P27 | SDK: consent module in core | — | `consent.get()` ≤ 1 µs | — | ≤ 1.5 KB gz inside the 16 KB core budget (R-21) | bitmask, no deps | size-limit + vitest bench |
| C-P28 | SDK: crash module (lazy) / feedback widget (lazy) / consent banner (lazy) | — | — | — | ≤ 6 KB / ≤ 14 KB / ≤ 8 KB gz | lazy chunks, Shadow DOM, no framework | size-limit in CI (fail on exceed) |
| C-P29 | SDK: crash capture main-thread cost | — | ≤ 2 ms per captured error | ≤ 8 ms | — | serialize in idle callback / worker | Playwright perf trace on fixture app |
| C-P30 | Replay (later, OD-10) recorder overhead | — | ≤ 3 % main-thread CPU on fixture app | — | ≤ 45 KB gz lazy; ≤ 60 KB/min upload gz | rrweb masking, gzip `CompressionStream` | Playwright + `PerformanceObserver` longtask budget (when replay lands) |
| C-P31 | Symbolizer restart after kill | — | 150 ms | 500 ms | — | static binary, mmap caches survive on disk | `e2e/chaos_symbolizer` |

Gates: Benchee and criterion medians > 10 % regression fail the PR (01 §11.3), and criterion results are compared with `critcmp` against the `main` baseline. k6 thresholds are encoded per scenario and mirror this table. The `e2e/*` freshness and DSR suites run nightly on the 4 vCPU / 8 GB reference box. The weekly soak (01) adds a 5 % crash mix plus feedback, with gates: symbolizer RSS growth < 5 %, pipeline in-flight never saturated for > 60 s. The first reference run replaces every **est.** value with a measured one or opens a design issue.

Open questions
- C-P7 assumes about 1 ms per JS event in the sidecar. If the end-to-end JSON encode and decode over UDS dominates, we switch the protocol to a compact binary (MessagePack via `msgpax`). Decided by spike C-S1, not by the owner.

Risks
- The DSR budget C-P23 depends on CH merge capacity, which ingest and queries on the same node share (single-node headline). Mitigation: a global DSR-mutation semaphore (lower to 2 on single-node installs) and off-peak scheduling for the physical purge.

---

## 7. Module map, Ops and permissions

```
Ket.Crashes                      public API (boundary)
  .Envelope                      streaming envelope parser (shared with Feedback, Replay)
  .Normalize  .SentryCompat
  .Ingest                        edge entry: consent/PII/suppression → WAL
  .Pipeline   .IssueWriter  .IssueState
  .Grouping   .Grouping.Rules
  .Symbolicator                  client of ket-symbolizer (Finch UDS)
  .Symbolizer.Supervisor         MuonTrap daemon (jobs role)
  .Artifacts  .Releases  .ReleaseHealth  .Alerts
  .Jobs.ProcessArtifact  .Jobs.Reprocess  .Jobs.Notify  .Jobs.IgnoreConditions
Ket.Feedback
  .Ingest  .Writer  .Inbox  .Triage  .Clusters  .Surveys
  .Jobs.Triage  .Jobs.Recluster
Ket.Replay (later)  .Ingest  .Segments
Ket.Compliance
  .Consent  .Cookieless  .PII  .PII.Policy  .Privacy (ip/geo/ua)
  .Retention  .DSR  .DSR.Store (behaviour)  .DeleteBatcher  .Suppression  .Subject  .ExportSink
  .Evidence  .Subprocessors
  .Jobs.ResolveSubject .Jobs.EraseStore .Jobs.SweepLate .Jobs.PhysicalPurge .Jobs.Export
  .Jobs.ApplyRetention .Jobs.PurgeObjects .Jobs.PurgeAppData .Jobs.RotateSalts
Ket.Audit (additions)  .SensitiveRead  .Jobs.Checkpoint  .Sinks
Ket.Storage.Encrypted
native/symbolizer (Rust)
```

Permissions introduced (format `resource:action`, added to the RBAC matrix by 01's owner):
- `issues:read|write|admin`, `crashes:read`, `releases:read|write`, `artifacts:read|write`, `alerts:read|write`
- `feedback:read|write`, `surveys:read|write`
- `replay:read`
- `compliance:read|admin`, `dsr:read|write`, `audit:read`
- existing `pii:read` and `data:export`

Default grants:
- `analyst`: read perms.
- `developer`: + write on issues/feedback/artifacts/releases/alerts.
- `project_admin`: + `issues:admin`, `compliance:read`, `dsr:read|write`.
- Org `admin`/`owner`: `compliance:admin`, `audit:read`.
- `ket_sk_`: whatever permissions the key was created with (01 §4.5). The default secret key carries the `developer` set plus `dsr:read|write` and `artifacts:write`, so the app API can drive every workflow in this file (R-3); `pii:read`, `compliance:admin` and `audit:read` are opt-in per key. CLI uploads in CI may also use `sat`.

Agent/MCP rules (enforced by Op `confirm`):
- `dsr.create` (erase), `retention_policies.update` (shortening), `privacy_settings.update` (`ip_mode=full`), `consent_configs.update` and `crashes.reprocess` use `confirm: :always`.
- `dsr.download` and `attachments.get` are unavailable to `:agent` actors unless the member enabled "allow agent to read user data" (an explicit `pii:read` scope on the run).

Key Ops beyond §2.13:
- `feedback.list/get/update/bulk_update`, `feedback_settings.get/update` (widget config, `sentiment_options` with project default and env override, `ai_triage`), `feedback_clusters.list/get/update/link_issue`, `surveys.*`
  - As built (Milestone E, #91): `feedback.triage` (run triage now) was added; inbox search is `feedback.list` with
    `q` (case-insensitive substring of message or AI summary), `tag`, `category`, `ai_category`,
    `ai_sentiment_value`, `priority`, `cluster_id`, `survey_id`, `triaged`, `since` / `until`.
- `consent_configs.get/update`, `consent_records.list` (masked without `pii:read`), `privacy_settings.get/update`, `pii_rules.list/update/test` (the `test` Op runs the scrubber on sample text and returns findings), `pii_findings.list`
- `retention_policies.list/update`
- `dsr.create/get/list/cancel/download`, `compliance.reapply_erasures`, `compliance.evidence_export`, `compliance.subprocessors`, `compliance.privacy_notice`
- Added (Milestone E, OXU-229): `compliance.controls` (`compliance:read`, org scope): the control catalog `Ket.Compliance.Controls.index/0` (the evidence pack's `controls.json`) for the dashboard's compliance kit page.
- `access_reviews.create/get/list/sign_off`
- `audit.list/export/verify`, `audit_sinks.*`

Every Op above and in §2.13 is generated into the secret-key app REST API, OpenAPI, MCP and agent tools from the one registry (R-3, ADR-31). The compliance center, feedback inbox and issue UI call only these Ops.

---

## 8. Spikes (this plan)

| Id | Question | Pass criteria | Fallback |
|---|---|---|---|
| C-S1 | `ket-symbolizer` on `symbolic-sourcemapcache` + UDS JSON | C-P7 met end-to-end from Elixir; golden outputs for 50 real-world maps | MessagePack protocol; if `symbolic` APIs are unsuitable, `sourcemap` crate (getsentry, Apache-2.0/BSD **[verify]**) for JS |
| C-S2 | Pure-Elixir PII scanner | C-P14/C-P15 met; C-P16 delta ≤ 10 % CPU | Rustler NIF with `regex` + `aho-corasick` (pure functions, dirty-CPU only for > 64 KiB strings). As built (Milestone E): spike skipped, default pure Elixir (`Ket.Compliance.PII`); revisit tracked as OXU-345/346/347 |
| C-S3 | CH lightweight DELETE at scale | 1B-row `events` env, 1k-subject `IN` lists: mutation ≤ 20 min, SELECT p99 degradation ≤ 20 % during and after; `APPLY DELETED MASK` on a 50 GB partition ≤ 1 h | 24 h batch windows; `min_age_to_force_merge_seconds` instead of APPLY; for `events`, a secondary `events_by_subject` index table (subject → partition list) to prune |
| C-S4 | Sentry SDK compatibility | JS, Python, Cocoa, Android SDKs deliver errors, attachments and sessions to Ket with a Ket DSN | 32-hex alias keys; numeric project ids |
| C-S5 | DOM screenshot library | ≤ 1 s capture on a 2k-node page, masking before raster, ≤ 20 KB gz lazy | user-uploaded images only; `getDisplayMedia` with explicit permission |

As built (Milestone E): spike C-S5 skipped, default `modern-screenshot` 4.7.0 (§3.1); Linear OXU-345/346/347 track revisiting the skipped spikes.

---

## 9. Cross-dependencies (interfaces this plan needs; not designed here)

**01-architecture (registry changes, owner of 01 must apply first):**
- New ID prefix `fcl` (feedback cluster).
- New repo dir `native/symbolizer` (Rust), Rust toolchain in `mise.toml`, symbolizer binary in the Docker image and Helm (sidecar container on `jobs` pods, no egress). As built (#86): the image builds it (`cargo build --release --locked`) into `/usr/local/bin/ket-symbolizer`; it runs as a MuonTrap child of the `jobs` role inside the Ket container, so Helm needs no extra container.
- Exception to the UUIDv7 rule: `iss_` ids are deterministic UUIDv8 (C4).
- CH migration template variables `{replacing_engine}`, `{aggregating_engine}`.
- WAL streams `crash_raw`, `feedback`, `replay` and the WAL blob spool (`wal/blobs/`), with checkpoint-after-pipeline semantics (01 §6.3 checkpoints after the CH insert; crash records checkpoint after the pipeline's CH insert).
- `Ket.Shard` keys beyond `(env_id, user_id)`: `{env_id, {:iss, issue_id}}` and `{env_id, :crash_new_issues}`.
- `Ket.Storage.Encrypted` as a wrapper, and `env_data_keys` table ownership (`Ket.Vault`).
- Env vars `KET_SYMBOLIZER_MEMORY_MAX`, `KET_SYMBOLIZER_THREADS`, `KET_SYMCACHE_MAX_BYTES`, `KET_CRASH_SPOOL_MAX_BYTES`, `KET_CRASH_PIPELINE_INFLIGHT` (default 256), `KET_ALLOW_INSECURE_DB`, `KET_ENCRYPTION_KEYS`, `KET_KMS_URI` (OD-25). `KET_INGEST_TRUSTED_PROXIES` is owned by 02.
- New permissions (§7). Topics `iss:<env_id>`, `art:<project_id>`.

**Ingest plan:**
- Route `/i/v1/envelope` and `/i/v1/sentry/api/:n/envelope/` on the edge router.
- `Ket.Ingest.Enrich` must call, in this order: `Ket.Compliance.Privacy.apply/2` (IP/geo/UA), `Ket.Compliance.Consent.enforce/3`, `Ket.Compliance.PII.scrub/3`, `Ket.Compliance.Suppression.drop?/2`.
- KPK per-event `consent:u16le` field (02 §4.7: after `context:ref`, before the optional `uuid`; bit 14 PRESENT, bit 15 cookieless; bits 0–4 per §5.3.1 of this plan) — **done in 02** before the format freeze. Optional opaque `envelope` item type remains a skippable extension section (`0x82`).
- `/f/v1/bootstrap` returns `consent_region` (GeoIP: bundled DB-IP Lite, MaxMind optional, OD-35).
- Envelope header `user_token` verified with the same Ket user token code as KPK `0x81 IDENTITY`; crash, feedback and session rows carry `identity_verified`.

**Analytics plan:**
- Every CH table carries the `-- ket:dsr` header and a per-data-kind `retention_days`.
- Tables with projections set `lightweight_mutation_projection_mode`.
- `Ket.Users.resolve_subject(env_id, subject) :: {:ok, %Ket.Compliance.Subject{}}` covering identity merges and devices.
- DSR stores for `events`, users/profiles/identity, sessions.
- Profile flags `marketing_opt_out`, `$is_child`, last consent state in the profile cache.
- Schema-registry tags `pii`/`special` exposed to `Ket.Compliance.PII.Policy`.
- Session-scoped event reads for "before the crash".
- `$crash`, `$feedback`, `$consent`, `$survey_response` as built-ins.

**Scripting plan:**
- `crash.report` hook with `CrashContext` (03 §7) and effects `crash.set_priority|add_tags|assign|ignore|skip_alerts` (merged). Per R-5 it is **sync** (awaited by the crash pipeline, 5 s); `crash.report.background` is the async variant whose `crash.*` effects are rejected at deploy. Same for `crash.issueCreated`, `crash.regressed` and `feedback.submitted`.
- Deployment-level invocation filters.
- `utils.discordWebhook({content, files})` and `utils.file()` (merged; `toDiscordWebhookFile` dropped).
- `HookUser` type (merged).
- DSR store for `script_invocations` ctx snapshots.
- `ctx.clients` map delivered in the invoke body.

**Flags plan:**
- Flag-exposure lookup by session (flags at crash time).
- Survey targeting reuses the rule compiler.
- Consent-aware evaluation (no persistent id when `analytics` is denied).
- DSR store `flag_exposures`.

**AI plan:**
- `ai.log_bodies` modes (admin-set default `metadata_only`), per-request `ctx.logMode(...)` from scripts and the `x-ket-log` header (OD-55), both capped by the `ai_logging` consent bit.
- `ket-ai-generated` header option.
- Provider `region` tag + env setting `ai.allowed_provider_regions` (list; empty = any), used by the AI proxy and feedback triage (§5.7).
- DSR stores for `ai_requests`, bodies, conversations and the Valkey cache.
- `Ket.AI.Satisfaction` → `Ket.Feedback.record_estimate(env_id, %{user, conversation_id, message_id, score, signals})`.
- Guardrails reuse `Ket.Compliance.PII`.
- Feedback triage uses aliases `feedback_triage` and `embeddings` through the proxy.

**Agent/MCP plan:**
- `confirm: :always` handling for compliance Ops.
- Agent provenance fields on created resources.
- AI disclosure UI.
- PII-read scope on agent runs; PII masking (§5.4.3) applies to agent and MCP reads.
- DSR store and 90-day retention for agent transcripts (OD-27).

**Alerts plan:** `Ket.Alerts.Channels` (discord, slack, email, webhook, pagerduty, msteams) with `deliver(channel, payload, opts)`, shared with insight alerts. Secret refs for routing keys.

**Pipelines plan:** webhook events `issue.created`, `issue.regressed`, `issue.resolved`, `feedback.created`, `dsr.*`. Destinations carry a `purpose` (marketing or not) for consent filtering.

**Messaging plan:** honor `marketing_opt_out`, `object` suppressions and children's mode. Provide a DSR store for subscriptions and deliveries.

**SDK plans:** per-platform capture (§2.1; Android native SDK before iOS, OD-11), the consent API (§5.3.2), cookieless mode, widget, banner, `setChildMode`, `user_token` in the envelope header, and the reserved `@ket/js/replay` entrypoint name (no code until replay lands, OD-10).

**UI plan:**
- stack-trace viewer with source context and inlined frames;
- issue list virtualized to 10k rows;
- release-health charts (chart lib from the UI plan);
- feedback inbox;
- compliance center;
- replay player route (later);
- consent banner registry item build, served by every install at `/r/consent-banner.json` (no docs site, R-4).

**Docs plan:** the markdown compliance kit in `docs/compliance/*.md` (§5.13), the generated markdown Op reference, both served by llms.txt and the docs MCP (R-4). No feed and no docs site.

**Deployment plan:** CH encrypted-disk config in compose/Helm, symbolizer sidecar, a backup runbook including `reapply_erasures`.

---

## 10. Overall risks (cross-section)

- Scope: this file covers three v1 products (Sentry-style crashes, Canny-style feedback, OneTrust-lite compliance) plus the later replay design. Everything v1 ships in one release on parallel tracks (OD-88). If v1 must shrink, move to later in this order: surveys, AI clustering, bundler plugins, iOS native SDK (Sentry SDKs still cover iOS). Never cut DSR, retention, consent enforcement, PII secret redaction or read masking: without them a self-hoster cannot lawfully process EU users' data.
- Legal facts change faster than code. The §5.1 matrix is reviewed each quarter by a named owner, and docs pages show "last reviewed".
- Competitor-maintained crates (`symbolic`, `proguard`) could change license in future versions (Sentry already relicensed Symbolicator). Mitigation: pin and vendor the MIT/BSD versions, and keep a fork-ready mirror.
