# @ket/js

Ket JS SDK (TypeScript, ESM, one runtime dependency: the workspace `@ket/wire` encoder). The default entry is the browser SDK; `@ket/js/node` and `@ket/js/edge` are the server clients (see [Server SDK](#server-sdk-ketjsnode-ketjsedge)).

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com" }); // host is required (OD-75)
ket.track("signup_clicked", { plan: "pro" });
ket.identify("u_42", { plan: "pro" }, undefined, { userToken }); // the customer-minted Ket user token
ket.reset(); // on logout (OD-41)
if (ket.flags.isEnabled("new-checkout")) {}
```

What is here (roadmap #39, stage 1): the API of `docs/plan/02-ingestion-and-data-model.md` §14.3 minus `computed.*`, `feedback` and `captureException` (crash plan); events, identity, sessions, consent states, the offline queue and KPK transport of `packages/wire/SDK_SPEC.md` §4, and remote flag evaluation with bootstrap, a persisted cache and `cfg_version` refresh. Local evaluation is #64.

Behaviour worth knowing:

- Queue: IndexedDB (atomic freeze), else localStorage, else memory. Web Locks make one tab the sender; without them (or on the fallbacks) every event gets an explicit uuid. Batches are 20 events or 10 s, retry with full-jitter backoff (1 s to 5 min, 7 days), pause 1 h on 401/403, split on 413, re-encode on 415, fall back to JSON on `unsupported_wire_version`.
- Consent: `consent: "pending"` holds up to 100 events in memory for 30 s until `optIn()`; `optOut()` clears the queue and persists the decision. The per-event consent bits follow SDK_SPEC §2. `"auto"` has no region source yet, so it behaves as granted with no recorded state (bits 0) until a decision is made.
- `cookieless: true` stores nothing (no localStorage, sessionStorage, cookie or IndexedDB) and disables `identify`.
- Flags are evaluated lazily, on first use of `ket.flags`.

## Autocapture

On by default (`autocapture: false` turns it off; an object turns single switches off). It loads as a lazy chunk (`src/autocapture/`) and goes through consent like every other event.

- `pageviews`: `$pageview` on load and on every URL change through `history.pushState/replaceState` or `popstate` (first one carries `set_once` first-touch `$initial_*` referrer, URL and UTM properties); `$pageleave` before each SPA navigation and once on page hide, with `$prev_pageview_duration_ms`, `$prev_pageview_max_scroll_pct` and `$doc_height`. The params `token`, `code`, `password`, `email` and any key containing `token`, `password` or `secret` are stripped from the query and from a `#k=v` fragment of every captured URL; `mailto:`/`tel:` links keep only their scheme.
- `clicks`: `$autocapture` (`$event_type: "click"`) on `a, button, input[type=submit], [role=button], [data-ket-capture]` with `$elements_chain` and `$el_text` (≤ 255 chars).
- `forms`: `$autocapture` for `submit` (`$form_fields`: field names) and `change` (`$field_name`). Input values are never captured.
- `rageClicks`: `$rageclick` for 3 clicks within 1 s and 30 px.
- Privacy: `data-ket-no-capture` or class `ket-no-capture` opts a subtree out; text under `data-ket-mask`, inputs, textareas and `contenteditable` is sent as `*`.

Plugin point: `src/autocapture-hook.ts` exports `loadAutocapture()`; `init` calls it when any switch is on and installs the result with `ket.use(plugin)`.

A plugin is `(api: KetPluginApi) => void | (() => void)`: it gets the resolved switches (`api.autocapture`), `api.capture(name, props)` (accepts `$`-names, unlike `track`), `api.onHide(cb)` (runs before the page-hide flush, for `$pageleave`, heatmap and web-vitals events) and returns its teardown. Apps can also pass `plugins: [...]` or call `ket.use(...)` themselves.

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

await ket.shutdown(); // before the process exits: drains the queue, waiting out backoffs for up to 30 s
```

- Events: `capture({ event, userId | distinctId, anonymousId, properties, set, setOnce, unset, timestamp, uuid, sessionId, groups })`. Every event needs `userId` (or its synonym `distinctId`) or `anonymousId`; the SDK_SPEC §2 limits apply and `beforeSend` runs last. There is no session unless `sessionId` is passed (a browser session uuid forwarded by the app).
- Queue: memory only, at most `maxQueue` events (10,000; the oldest are dropped and counted in `SDK_STATS.dropped`). A batch goes out at `flushAt` events (500) or every `flushIntervalMs` (1 s), up to 1000 events per frame, one request in flight. Each request times out after `timeoutMs` (10 s). Retries, 413 split, 415 re-encode, JSON fallback and the 1 h pause on 401/403 follow SDK_SPEC §4, like the browser SDK. Timers are unref'd, so call `shutdown()` (or `flush()`) before exit.
- Edge runtimes: a Worker may be frozen once its response is sent, so pass the flush to the runtime: `ctx.waitUntil(ket.flush())`.
- `users.mintToken(appUserId, { ttlS })`: HS256 compact JWS with `kid` in the header and the claims, `ttlS` 1 s to 7 days (default 24 h), via WebCrypto. `mintUserToken(identitySecret, appUserId, opts)` is the same without a client.

Not here yet: local flag evaluation (#64), `uncaughtException` / `unhandledRejection` capture (crash plan), the OpenAI/Anthropic client helper, the optional file queue, and more than one request in flight.
