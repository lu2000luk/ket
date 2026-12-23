# @ket/js

Ket JS SDK (TypeScript, ESM; runtime dependencies: the workspace `@ket/wire` encoder and, for the server clients, the `@ket/flags-core` evaluator). The default entry is the browser SDK; `@ket/js/node` and `@ket/js/edge` are the server clients (see [Server SDK](#server-sdk-ketjsnode-ketjsedge)).

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com" }); // host is required (OD-75)
ket.track("signup_clicked", { plan: "pro" });
ket.identify("u_42", { plan: "pro" }, undefined, { userToken }); // the customer-minted Ket user token
ket.reset(); // on logout (OD-41)
if (ket.flags.isEnabled("new-checkout")) {}
```

What is here: the whole API of `docs/plan/02-ingestion-and-data-model.md` §14.2/§14.3; events, identity, sessions, consent states, the offline queue and KPK transport of `packages/wire/SDK_SPEC.md` §4, remote flag evaluation with bootstrap, a persisted cache and `cfg_version` refresh, crash capture (06 §2.1–§2.2), feedback with the widget and the crash report dialog (06 §3.1), computed values (02 §11) and autocapture. The server clients evaluate flags locally (#64).

```ts
ket.setUserProperties({ plan: "pro" }); ket.setOnce({ first_seen: "…" }); ket.unset(["trial"]);
ket.register({ app: "web" }); ket.registerOnce({ ab: "a" }); ket.unregister("app"); ket.superProperties;
ket.group("company", "acme", { tier: "gold" }); ket.groups; ket.resetGroups("company");
ket.optIn(); ket.optOut(); ket.hasOptedIn(); ket.hasOptedOut();
ket.consent.set({ analytics: true, marketing: false }, { source: "banner" }); // per purpose, 06 §5.3.2
ket.consent.get(); ket.consent.onChange(cb); ket.consent.region; ket.consent.mode; ket.consent.needsPrompt;
await ket.forgetMe(); // onForgetMe hook (your backend files the erasure), then a local wipe
ket.anonymousId; ket.appUserId; ket.sessionId; ket.sessionHeaders(); // {"x-ket-session": "ses_…"} for your backend
ket.captureException(err, { tags: { route: "/checkout" } }); ket.captureMessage("slow", "warning"); ket.addBreadcrumb({ type: "custom", message: "…" });
await ket.computed.get("plan_limit"); const off = ket.computed.subscribe(["ltv"], (k, v, ver) => {}, { user: true });
ket.ai.headers({ conversationId }); ket.ai.trackInteraction({ conversationId, messageId, type: "thumbs_up" });
ket.debug(true); await ket.flush(); await ket.shutdown();
```

Behaviour worth knowing:

- Queue: IndexedDB (atomic freeze), else localStorage, else memory. Web Locks make one tab the sender; without them (or on the fallbacks) every event gets an explicit uuid. Batches are 20 events or 10 s, retry with full-jitter backoff (1 s to 5 min, 7 days), pause 1 h on 401/403, split on 413, re-encode on 415, fall back to JSON on `unsupported_wire_version`.
- Consent (`docs/guides/consent.md`): `consent: "auto"` (default) asks `GET /f/v1/bootstrap` for the visitor's region and mode, holding events in memory meanwhile (an opt_out mode is cached for a day, so a reload need not wait); `opt_in` (also `"pending"`) holds up to 100 events in memory for 30 s until analytics is granted; `opt_out` sends with no recorded state (bits 0) until a decision; a region mapped to `cookieless` switches to cookieless mode. A failed bootstrap sends without a recorded state and stores nothing (the edge decides). `consent: { mode, respectGPC, respectDNT, tcf, googleConsentMode, persistence, policyVersion, repromptDays, bootstrap }` (06 §5.3.2). Every decision sends a `$consent` proof record (alone through `/i/v1/e` while analytics is denied; `beforeSend` does not see it); revoking analytics clears the queue, session, flags cache and identity. `ai.headers()` carries `ket-consent` once a decision exists. Node: `track({ …, consent: { analytics: true } })`, a scope's `consent`, and `setConsent({ userId, purposes })`.
- `cookieless: true` stores nothing (no localStorage, sessionStorage, cookie or IndexedDB), sets consent bit 15 so the edge derives the daily anonymous id (02 §3.8), and disables `identify` and `alias`.
- A page load whose stored decision is "denied" sends nothing and clears a queue an earlier load left, opening IndexedDB only when the database exists (`indexedDB.databases()`), so a denial never creates it.
- Sessions: one session across tabs: the session cookie is read on every event and a newer session another tab wrote wins.
- User tokens are never persisted: frozen batches are stored without the IDENTITY section, which is added in memory when a batch is sent (and re-signed after a reload from `userToken`/`getUserToken`). The JSON form carries one `user_token`, so a JSON batch of two identified users is split into two (explicit uuids, so retries dedup).
- Page unload: `fetch(keepalive)` (≤ 60 KB); when it fails, `sendBeacon` with the JSON form as `text/plain` (a CORS-safelisted type; the edge parses any non-KPK body as JSON), key in `?k=`.
- Capabilities (`GET /i/v1/capabilities`, daily, and an hour after a 415 or `unsupported_wire_version` fallback): `kpk_versions`, `codecs` and `max_events` (caps the batch size).
- `sampleRate` (0..1): per session (from the session uuid's random bits); `$identify`, `$create_alias`, `$set`, `$groupidentify` and `$opt_in` are always sent, sampled events carry `$sample_rate`.
- Bot signals (02 §3.5): the context gets `$webdriver: true` (`navigator.webdriver`) and `$headless: true` (a `Headless` user agent) only when they are set.
- Flags are evaluated lazily, on first use of `ket.flags`. While opted out they keep evaluating, but log and dedupe no exposures and persist no cache; `flags: { disableWhenOptedOut: true }` instead makes no flag requests and answers every read with the default (reason `DISABLED`) until `optIn()`.

## Flags

The browser evaluates remotely (only server clients get rules), per `docs/plan/05-flags-targeting-marketing.md` §6.2–§6.5, §7.1 and §19.

- Delivery: on first use the SDK opens `POST /f/v1/stream` (fetch with a streaming body reader; the same body as `POST /f/v1/evaluate`: `{context, exposures: "none"}`, no `keys`, so every client-visible flag). A `values` event replaces every value, `changed` replaces only the flags it names. 60 s without any data reconnects with a jittered backoff (0.5–1 s, doubling per failure in a row, at most 30 s). The first failure for a context without values from Ket runs one `/f/v1/evaluate`; after 3 failures in a row the SDK also polls `/f/v1/evaluate` every 60 s (and keeps retrying the stream, stopping the poll once it is back). An answer that is not `200 text/event-stream` (an old server, a `503` shedding load, a buffering proxy) stops the stream and polls. Returning to a page whose values are over a minute old re-evaluates. `identify` and `reset` close the stream and reopen it with the new context. The stream code is a lazy chunk (`src/flags-stream.ts`), outside the 4 KB flags budget.
- Reads: `isEnabled` (boolean), `getValue` / `getDetails` (the caller default's JS type must match; a `null` default accepts anything), `getInt` (a safe integer), `getEnum` (a string that is one of the flag's members, and so is the default, when Ket sends the list as `enum` or `members`), `peek` and `getAll` (no exposure). A miss gives the caller's default with reason `ERROR` and `errorCode` `FLAG_NOT_FOUND`, `TYPE_MISMATCH`, `NOT_READY` (before the first values), or the code Ket answered for that flag (e.g. `NEEDS_REMOTE`), spelled as in `packages/flag-vectors`.
- Result fields read from Ket: `value`, `variant`, `reason`, `reasonDetail`, `ruleId`, `fv` (as `flagVersion`), `id` (as `flagId`), `experimentId`, `errorCode`, and `enum` / `members`.
- Exposures: logged on read, once per (unit, flag, variant) per hour, as `$flag_exposure` with `$flag`, `$flag_id`, `$variant`, `$reason`, `$rule_id`, `$flag_version`, `$experiment_id`, `$unit` and `$eval_source` (`remote`, `bootstrap`, `cache`; each only when known). Overrides, errors and `UNVERIFIED` values log none. Crashes carry `extra.$active_flags`: `{key: variant}` of up to 50 flags read (05 §7.1). `peekDetails(key, default)` is `getDetails` without the exposure.
- Bootstrap: `bootstrap` takes plain values or a server `flags.bootstrap()` blob. It is served only when it was evaluated for this browser's identity: `anonymousId` (adopted on a first visit), `appUserId` and, in a server blob, `contextHash`; otherwise the browser evaluates for itself.

## Autocapture

On by default (`autocapture: false` turns it off; an object turns single switches off). It loads as a lazy chunk (`src/autocapture/`) and goes through consent like every other event.

- `pageviews`: `$pageview` on load and on every URL change through `history.pushState/replaceState` or `popstate` (first one carries `set_once` first-touch `$initial_*` referrer, URL and UTM properties); `$pageleave` before each SPA navigation and once on page hide, with `$prev_pageview_duration_ms`, `$prev_pageview_max_scroll_pct` and `$doc_height`. The params `token`, `code`, `password`, `email` and any key containing `token`, `password` or `secret` are stripped from the query and from a `#k=v` fragment of every captured URL; `mailto:`/`tel:` links keep only their scheme.
- `clicks`: `$autocapture` (`$event_type: "click"`) on `a, button, input[type=submit], [role=button], [data-ket-capture]` with `$elements_chain` and `$el_text` (≤ 255 chars).
- `forms`: `$autocapture` for `submit` (`$form_fields`: field names) and `change` (`$field_name`). Input values are never captured.
- `rageClicks`: `$rageclick` for 3 clicks within 1 s and 30 px.
- `outboundLinks`: `$outbound_click` (`$href`, `$link_domain`) for `http(s)` links to another host. `downloads`: `$file_download` (`$href`, `$file_name`, `$file_ext`) for links with `download` or a file extension (pdf, zip, csv, xlsx, dmg, mp4, …).
- `scrollDepth`: `$scroll_depth` (`$scroll_pct` 25/50/75/100, `$doc_height`) the first time a scroll reaches each mark on a page.
- `deadClicks`: `$dead_click` (`$elements_chain`) for a click on an interactive element followed by no DOM change (MutationObserver), scroll or URL change within 2.5 s.
- `webVitals`: `$web_vitals` once per page view: the load's view has LCP (until the first input), FCP, TTFB, CLS and INP; each later SPA view has the CLS and INP measured while it was shown. A view reports on page hide or when the next `$pageview` starts; observers keep running after a hide.
- SPA details: an SPA `$pageview` is captured one task after the URL change (with the change's time), so `$title` is the new page's; an SPA `$pageleave` reports the height last read on the left page; a tab that comes back after a hide resumes the page (its next `$pageleave` reports the time since).
- `data-ket-*` controls: `data-ket-capture` makes any element clickable; `data-ket-event="Plan picked"` on an element (or form) sends that event on click (or submit) with its `data-ket-prop-<name>="v"` attributes as properties (names starting with `$` are ignored); `data-ket-capture-value` on a field adds its value to the submit's `$form_values` (never passwords, masked or no-capture fields). Submits also carry `$form_name` and `$form_action` when set.
- Privacy: `data-ket-no-capture` or class `ket-no-capture` opts a subtree out; text under `data-ket-mask`, inputs, textareas and `contenteditable` is sent as `*`.

Plugin point: `src/autocapture-hook.ts` exports `loadAutocapture()`; `init` calls it when any switch is on and installs the result with `ket.use(plugin)`.

A plugin is `(api: KetPluginApi) => void | (() => void)`: it gets the resolved switches (`api.autocapture`), `api.capture(name, props)` (accepts `$`-names, unlike `track`), `api.onHide(cb)` (runs before the page-hide flush, for `$pageleave`, heatmap and web-vitals events), `api.onEvent(cb)` (every event the client accepted), `api.state()` (host, key, consent, ids, token, active flags) and `api.log`, and returns its teardown. Apps can also pass `plugins: [...]` or call `ket.use(...)` themselves.

## Crashes

06 §2.1–§2.2, in a lazy chunk (`src/crash.ts`) loaded at init when `crashes` is on (the default) or on the first `captureException`. Options: `crashes: { globalHandlers, consoleErrors, breadcrumbs, sampleRate, ignoreErrors, beforeSend }`, `release` (default `appVersion`), `dist`, `environment`.

- Capture: `error` and `unhandledrejection` listeners (unhandled, level `fatal`; a cross-origin "Script error." keeps its file/line), `ket.captureException(err, props)` (handled; `props.tags`, `props.fingerprint`, `props.level`, `props.handled`, the rest goes to `extra`), `ket.captureMessage(msg, level)`, and with `consoleErrors` every `console.error`. `Error.cause` chains are sent innermost first.
- Stacks: Chrome/Edge `at fn (url:line:col)` and Firefox/Safari `fn@url:line:col` lines become frames, oldest first, `in_app` when same-origin.
- Breadcrumbs (last 100): accepted analytics events (`event`, a `$pageview` as `navigation`), clicks (tag, id, classes; no text), history navigation, console calls, fetch/XHR as `METHOD path status` (no query, no bodies, Ket's own requests left out), `ReportingObserver` deprecations, interventions and CSP violations, and `ket.addBreadcrumb`.
- Sending: one `ket.crash` item per envelope to `POST /i/v1/envelope` (`application/x-ket-envelope`, `length` in bytes). The header has `sdk`, `sent_at`, `event_id`, the consent bits and, for the crash's own identified user, `user_token`. Without a consent grant the crash carries no `user`, `session_id` or token (06 §2.1). The same crash at most once per 5 s, 30 per minute; failed sends (network, 408, 429, 5xx) wait in a queue of 30 (in localStorage when the client may store, never with the token) and retry from 30 s doubling to 5 min (`Retry-After` honoured).
- Not here: `client_report` items for dropped crashes, attachments, `ket.session` release health.

## Feedback

06 §3.1–§3.2, §3.6. Sending (`src/feedback.ts`) and the widget (`src/feedback-widget.ts`, built from `@ket/ui/feedback`) are lazy chunks; the DOM screenshot library loads only when the user ticks "include a screenshot".

```ts
await ket.feedback.send({ message: "Coupon field does nothing", kind: "bug", sentiment: "negative", screenshot: blob, links: { crashId } });
await ket.feedback.config(); // {version, kinds, sentimentOptions, emailField, screenshots, consentText}
await ket.feedback.open({ kind: "idea", metadata: { plan: "free" } }); ket.feedback.close();
await ket.showReportDialog(); // the widget in crash mode, linked to the last crash (or `{ crashId }`)
init(key, { host, feedback: { widget: { trigger: true, locale: "de", options: ["positive", "negative"] }, crashDialog: true } });
init(key, { host, feedback: { widget: { trigger: true, look: { accent: "#047857", radius: 12, trigger: { position: "bottom-left", icon: "💬" } } } } });
```

- `send`: one `ket.feedback` item (`feedback_id` UUIDv7, `url` without sensitive query params, `client`, `release`) and the screenshot as an `attachment` item it names (`screenshot.webp`), `POST /i/v1/envelope`. Identifiers (`user`, `session_id`, the user token) go only with a consent grant; the server applies the header's consent bits again. It resolves to `{id, duplicate}` (`fbk_…`) and rejects with a `FeedbackError` (`status`, `code`, `retryAfter`; status 0 for a network failure); nothing is queued, the widget shows the error and the user retries.
- `config`: `GET /i/v1/feedback/config` (the browser cache honours its ETag and `max-age=60`), with the env's widget `look` from the dashboard's widget studio; the widget falls back to the built-in kinds and sentiment options when it fails. A `look` in `feedback.widget` wins over the env's, field by field.
- The widget (`@ket/ui`, see its README): fields from the config, `kinds`/`options` subsets, i18n (en, de, fr, es, it), CSS-variable theming, focus trap and Esc, screenshot with masking before rasterizing (`data-ket-mask`, `data-ket-block`, every form field), preview and mark-up (draw, arrow, blur box). `feedback.widget.trigger` adds the floating button at init.
- Crash report dialog: `showReportDialog({ crashId?, … })` (default the last crash this page sent); `feedback.crashDialog: true` opens it after each unhandled crash (opt-in).
- `@ket/js/feedback` re-exports `@ket/ui/feedback` plus `feedbackWidget(ket, options)` for more widgets.

## Computed values

`ket.computed` (02 §11.2, §11.3) is a lazy chunk (`src/computed.ts`). `get(key)` reads `GET /c/v1/values/{key}`; `{ user: true }` reads the identified user's value (`GET /c/v1/users/{id}/values?keys=`, with the user token; null before `identify`). `subscribe(keys, cb, opts)` reads `GET /c/v1/stream?keys=…[&user=…]` as SSE over fetch (the key and token stay in headers), gets the current values first, calls `cb(key, value, version)` once per new version, and falls back to ETag polling every 60 s (`POST /c/v1/values:batch_get`, or the user list read) when the answer is not an event stream or the stream failed 3 times; an `error` event ends the stream. It returns the unsubscribe; `shutdown()` closes every subscription.


## AI interaction capture (`@ket/js/ai`)

A separate subpath (roadmap #41, 04 §13.2), so apps that do not import it ship none of it. Each call sends one `$ai_interaction` event with `$ai_message_id`, `$ai_conversation_id` and `signal`, through the normal queue and consent (nothing after `optOut()`). Message text is never captured.

```ts
import { message } from "@ket/js/ai";

// messageId: the proxy response header `ket-message-id`, or one the app minted and sent as `ket-message-id`.
const m = message(ket, { messageId, conversationId });
m.streamStarted(); m.streamEnded();
m.copied({ chars: 120 }); m.regenerated(); m.edited(); m.stopped(); m.shared();
m.thumbs("down", { comment: "wrong API" }); m.rate(4); m.sentiment("meh");
const dispose = m.observe(element); // call on unmount
```

| Call | `signal` | Other props |
|---|---|---|
| `thumbs(v, {comment})` | `thumbs` | `value` `up`/`down`, `comment` |
| `rate(n, {comment})` | `rating` | `value`, `comment` |
| `sentiment(v, {comment})` | `sentiment` | `value` (a configured option value), `comment` |
| `copied({chars})`, or a DOM `copy` in the observed element | `copy` | `chars` (length of the selection only) |
| `shared()` / `regenerated()` / `edited()` / `stopped()` | `share` / `regenerate` / `edit` / `stop` | — |
| observed: time at ≥ 50 % visible (IntersectionObserver), paused while the page is hidden | `dwell` | `ms`; sent on page hide and on dispose |
| observed: page hide or dispose within 10 s of stream end with no signal above | `abandon` | `ms_after_end`; once per message |

Stream end is `streamEnded()`, or the time `observe` starts when streaming was never marked.

## Server SDK (`@ket/js/node`, `@ket/js/edge`)

A stateless client for backends (02 §14.1, SDK_SPEC.md §4), authenticated with an env `ket_sk_` key. It is a separate entry: the browser bundle never imports it. `@ket/js/node` compresses with zstd from `node:zlib` (codec 3; deflate-raw where zstd is missing, before Node 22.15); `@ket/js/edge` (Cloudflare Workers, Deno, Bun) uses only Web APIs and deflate-raw through `CompressionStream` (codec 1).

```ts
import { init } from "@ket/js/node"; // or "@ket/js/edge"

const ket = init("ket_sk_…", {
  host: "https://ket.example.com",
  identitySecret: { env: "env_…", kid: "…", secret: "…" }, // only for users.mintToken
});
ket.capture({ event: "order_paid", userId: "u_42", properties: { total: 42.5 }, groups: { company: "acme" } });
ket.identify({ userId: "u_42", anonymousId: "anon_…", set: { plan: "pro" } });
ket.alias({ userId: "u_43", previousId: "u_42" });
ket.group({ userId: "u_42", groupType: "company", groupKey: "acme", properties: { tier: "gold" } });

// The Ket user token for the browser SDK's identify(…, { userToken }) (01 §4.7); ket.ai.mintUserToken is an alias.
const userToken = await ket.users.mintToken("u_42", { ttlS: 86_400 });

// Local flag evaluation (05 §6.3, §19): sync, from the rules payload; logs the exposure.
await ket.flags.ready(); // optional: the first payload, or initTimeoutMs (2 s)
const ctx = { user: { appId: "u_42", props: { plan: "pro" } } };
if (ket.flags.getBool(ctx, "new-checkout", false)) {}
const d = ket.flags.evaluate(ctx, "banner", "none"); // {key, value, variant, reason, ruleId, flagVersion, …}
const vip = await ket.flags.evaluateAsync(ctx, "vip-offer", null); // waits ≤ 50 ms for a server-locality flag

// SSR bootstrap (05 §6.5): the blob for the browser's `bootstrap` option; the browser logs the exposures.
const boot = await ket.flags.bootstrap({ user: { anonymousId: cookieAnonId, appId: "u_42" } }, { keys: ["new-checkout"] });
html += `<script id="__ket" type="application/json">${safeJson(boot)}</script>`;

await ket.shutdown(); // before the process exits: drains the queue, waiting out backoffs for up to 30 s
```

- Events: `capture({ event, userId | distinctId, anonymousId, properties, set, setOnce, unset, timestamp, uuid, sessionId, groups })`. Every event needs `userId` (or its synonym `distinctId`) or `anonymousId`; the SDK_SPEC §2 limits apply and `beforeSend` runs last. There is no session unless `sessionId` is passed (a browser session uuid forwarded by the app).
- Shortcuts: `track` is `capture`, `groupIdentify` is `group`, `setUserProperties({ userId, set, setOnce, unset })` sends `$set`. `uuid` makes an event idempotent (Ket keeps one event per uuid).
- Forwarding for backends that proxy end-user events: `ip` and `userAgent` on any call go into the event context as `$ip` (honoured for `ket_sk_` keys only, 02 §3.4) and `$user_agent` (parsed for OS, browser, device). `requestMeta(req, { trustProxy })` reads them from a Fetch `Request` or a Node / Express / Fastify request: `cf-connecting-ip`, `fly-client-ip`, `x-real-ip`, then `x-forwarded-for` (its rightmost public entry: proxies append, so the left side is whatever the client sent), then the socket address; `trustProxy: false` uses only the socket (an app facing the internet directly, where those headers can be forged). The URL it reports has no query string.
- Request scopes: `ket.withContext({ userId, anonymousId, sessionId, ip, userAgent, groups, properties, request, waitUntil }, fn)` makes these the defaults of every event, crash and `ai.headers()` inside `fn` (fields passed to a call win; nested scopes merge). Node uses `AsyncLocalStorage`, so the scope survives awaits; on edge it is used when the runtime exposes `globalThis.AsyncLocalStorage` (Workers with `nodejs_compat`, Vercel Edge), else the scope holds for the synchronous part of `fn` only. `withRequest(req, fn, scope?)` adds the request's IP, user agent, method and path. Middlewares: `app.use(ket.middleware({ identify: (req) => ({ userId: req.user?.id }) }))` (Express / Connect, also a Fastify `onRequest` hook), `app.use(ket.hono())` (Hono), and `app.use(ket.errorHandler())` (Express error middleware: captures, then `next(err)`).
- Queue: memory, at most `maxQueue` events (10,000; the oldest are dropped and counted in `SDK_STATS.dropped`). A batch goes out at `flushAt` events (500) or every `flushIntervalMs` (1 s), up to 1000 events per frame, up to `maxInFlight` requests at once (4, SDK_SPEC §4; 1 gives strict order). Each request times out after `timeoutMs` (10 s). Retries, 413 split, 415 re-encode, JSON fallback and the 1 h pause on 401/403 follow SDK_SPEC §4, like the browser SDK; a backoff holds every request. After a fallback (JSON on `unsupported_wire_version`, codec 0 on 415) the client asks `GET /i/v1/capabilities` once a day and goes back to KPK / compression when Ket lists them. Timers are unref'd. `debug(true)` logs drops, retries and fallbacks at runtime (no event bodies, no keys).
- File queue (Node): `queuePath: "/var/lib/app/ket-queue.json"` keeps the queue across restarts: the queued events and frozen batches are rewritten (temp file + rename) at most every 250 ms and at `shutdown()`, and read back at init, where batches keep their ids (dedup holds). Events then carry explicit uuids. One file per process; a write error is logged and the queue stays in memory.
- Shutdown (Node): `beforeExit` flushes by default (`flushOnExit: false` to turn off). `ket.handleSignals({ signals, timeoutMs })` (SIGTERM and SIGINT, 10 s): on a signal, `shutdown()`, then the signal is raised again so the process ends as it would have, unless another listener handles it. Call `shutdown()` yourself in any other exit path.
- Edge runtimes: a Worker may be frozen once its response is sent, so pass the flush to the runtime: `ctx.waitUntil(ket.flush())`, or wrap the handler: `export default { fetch: wrapFetch(ket, handler) }` (`@ket/js/edge`; also `@ket/js/workers`): the request is the scope, `ctx.waitUntil` carries the flush and background rule refetches, and a thrown error is captured (`mechanism: edge.fetch`) and rethrown. On Cloudflare the scope also keeps the incoming request's `cf-ray` (`edgeRay`), and every call to Ket from the scope carries it as `ket-edge-ray` (`ai.headers()` too), so a kept request trace in Ket links to the Worker that made it (28 §13.3); it needs the scope to survive awaits (`nodejs_compat`).
- Crashes (06 §2.1, §2.2): `ket.captureException(err, { userId, handled, level, mechanism, tags, extra, fingerprint, request })` sends a `ket.crash` item in an envelope to `POST /i/v1/envelope` (the server key in `Authorization`) and returns the crash id. The `cause` chain becomes the exception list (innermost first, at most 10), V8 and JSC stack lines become frames (oldest first; `in_app` false for `node_modules` and `node:` internals). The scope gives the user ids, session and request (method, path, user agent); `extra.$active_flags` holds `{key: variant}` of up to 50 flags read in the scope (else in the process, 05 §7.1); `release`, `dist` and `client` come from the options; Node adds `contexts.runtime` and `contexts.os`. Node handlers (on by default, `crashes: { uncaught: false }` or `crashes: false` to turn off): an uncaught exception, and in Node's default mode an unhandled rejection (it arrives as one, origin `unhandledRejection`), is captured as `fatal`, then the process prints it and exits 1 once the crash is out (at most 2 s), unless another `uncaughtException` listener exists or `exit: false`; `unhandledRejections: "capture"` adds an `unhandledRejection` listener that only captures (the process keeps running). Options: `sourceContext` (off: 5 lines around in-app frames, read from disk, files ≤ 1 MiB), `sampleRate`, `ignoreErrors` (strings or regexes on the message), `beforeSend` (redact or drop). Delivery: a memory queue of 30 envelopes (oldest dropped), one request in flight, the event queue's backoff for 404/405/408/421/429/5xx/network errors, 1 h pause on 401/403, a drop for other statuses; drops are reported in a `client_report` item of the next envelope. `flush()` and `shutdown()` cover crashes too.
- AI: `ket.ai.headers({ userId, sessionId, conversationId })` gives `ket-user-id`, `ket-session-id` (a canonical session uuid becomes its `ses_` form) and `ket-conversation-id` for requests to the AI proxy (04 §2.2), from the scope by default; a server key needs no user token.
- Flags (05 §6.3, §6.4): on init the client downloads `GET /f/v1/rules`, then opens `GET /f/v1/stream?since=<version>` (fetch with a streaming body reader, also on edge). A `put` (also in the middle of a stream) replaces every flag; a `patch` applies `upsert`, `delete`, `sets` and `setsDelete`; a `patch` whose `base` is not the local version drops the stream, refetches the rules and reopens it. 60 s without data reconnects with a jittered backoff (0.5 s to 30 s); after 3 failures in a row the rules are also polled every 30 s with `If-None-Match` until the stream is back. A server that answers the stream with anything but `200 text/event-stream` is polled and the stream retried every 60 s. Without a stream (`flags: { stream: false }`, the default on `@ket/js/edge`, 05 §6.5) the rules are served stale-while-revalidate: the first read after `swrMs` (30 s) refetches them in the background with `If-None-Match` (through the scope's `waitUntil`), and a failed first download is retried the same way. `flags.cache` takes a shared store for the payload across isolates (a Workers KV namespace as is, or any `{ get(key), put(key, value, { expirationTtl }) }`): read at init and before each refetch (a fresher copy from another isolate is used instead of a request), written when the rules change, as JSON `{at, etag, payload}` under `ket:flags:rules:<hash of the key>`. Rules webhook (05 §6.5): subscribe a webhook endpoint (`webhooks.create`) to `flags.rules_changed` and answer it with `handleRulesWebhook(request, { secret, key, cache })` (`@ket/js/edge`): it verifies the Standard Webhooks signature (5 min skew), ignores other event types and older versions, and stores the pushed rules under `rulesCacheKey(key)`, so new isolates start from them without asking Ket; a payload over 256 KiB is not pushed (202, the clients fetch it). Options: `flags: { initTimeoutMs, serverFlagTtlMs, rules, stream, swrMs, cache }`, `rulesPath` on Node (a JSON or gzipped JSON file from `ket flags export`; with `rules` or `rulesPath` there is no download and no stream), `flags: false` for none at all.
- Reads: `evaluate(ctx, key, default, kind?)` → details (`kind`: `"boolean"`, `"string"`, `"number"`, `"integer"`, `"enum"`, `"json"` applies the typed check; `evaluateAsync` takes it too); `getBool`, `getString`, `getNumber`, `getInt` (a safe integer), `getEnum` (value and default both members), `getJson` → the value or the default with `TYPE_MISMATCH`. All are sync. Before the first payload they give the default with `ERROR` / `NOT_READY`. Error codes are `packages/flag-vectors`'s (`FLAG_NOT_FOUND`, `TYPE_MISMATCH`, `NEEDS_REMOTE`).
- Server-locality flags (stubs in the payload): `POST /f/v1/evaluate` with `keys`, one request per context for the keys read in the same tick, cached per context for `serverFlagTtlMs` (30 s) and dropped when a stream change touches those keys (a `put` drops all). The sync reads give the cached value, else the default with `NEEDS_REMOTE` while they fetch it for the next call; `evaluateAsync` waits up to 50 ms, then gives the default with `REMOTE_TIMEOUT` (`REMOTE_ERROR` when Ket failed); a late answer still fills the cache.
- Exposures: `$flag_exposure` on the event queue on every read of a tracked flag (not errors), once per (unit, flag, variant) per hour in a 50k LRU, with the browser's properties and `$eval_source` `local` or `remote`; `app_user_id` / `anonymous_id` come from `ctx.user`, and a context with neither logs none. Eval counts: one `$flag_eval_summary` per minute (and on `shutdown()`), `properties.$evals` = `[{flag_key, variant, source, evals}]`, `ts` = the minute.
- `flags.bootstrap(ctx, { keys, clientOnly })` returns `{version, contextHash, anonymousId?, appUserId?, flags: {key: {key, value, variant, reason, ruleId, flagVersion, flagId, enum?}}}`, JSON-serializable, and logs no exposure. It evaluates locally once the rules are in, with the server-locality flags in one `POST /f/v1/evaluate` (a flag Ket does not answer is left out). By default the blob holds only client-visible flags: locally that needs the payload to mark each flag `clientVisible`; a payload that does not (today's `/f/v1/rules` SDK form) keeps the default blob on the remote call with `client_only: true`, as before the rules arrive. `clientOnly: false` evaluates every flag locally. The remote call rejects when Ket answers an error or cannot be reached.
- `flags.onChange((keys) => …)` is called after each rules update with the keys whose definition changed (the first rules, and a change to sets, segments or regexes, list every flag); `flags.info(key)` gives a flag's `type`, `enum` members and `locality`. The OpenFeature provider (`@ket/openfeature-server`) uses both.
- `users.mintToken(appUserId, { ttlS })`: HS256 compact JWS with `kid` in the header and the claims, `ttlS` 1 s to 7 days (default 24 h), via WebCrypto. `mintUserToken(identitySecret, appUserId, opts)` is the same without a client.

Bench gate (05 §15 F1/F9, dedicated runner, manual `bench` workflow): `pnpm --filter @ket/js bench` after `pnpm exec turbo run build --filter=@ket/js^...`; exits 1 when local `evaluate` p99 > 10 µs or `bootstrap()` of 20 flags p99 > 200 µs.

Not here yet: the OpenAI/Anthropic client config helper (it needs the AI proxy), breadcrumbs and attachments on server crashes.
