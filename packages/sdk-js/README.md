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

What is here (roadmap #39, stage 1): the API of `docs/plan/02-ingestion-and-data-model.md` §14.3 minus `computed.*`, `feedback` and `captureException` (crash plan); events, identity, sessions, consent states, the offline queue and KPK transport of `packages/wire/SDK_SPEC.md` §4, and remote flag evaluation with bootstrap, a persisted cache and `cfg_version` refresh. The server clients evaluate flags locally (#64).

Behaviour worth knowing:

- Queue: IndexedDB (atomic freeze), else localStorage, else memory. Web Locks make one tab the sender; without them (or on the fallbacks) every event gets an explicit uuid. Batches are 20 events or 10 s, retry with full-jitter backoff (1 s to 5 min, 7 days), pause 1 h on 401/403, split on 413, re-encode on 415, fall back to JSON on `unsupported_wire_version`.
- Consent: `consent: "pending"` holds up to 100 events in memory for 30 s until `optIn()`; `optOut()` clears the queue and persists the decision. The per-event consent bits follow SDK_SPEC §2. `"auto"` has no region source yet, so it behaves as granted with no recorded state (bits 0) until a decision is made.
- `cookieless: true` stores nothing (no localStorage, sessionStorage, cookie or IndexedDB) and disables `identify`.
- Flags are evaluated lazily, on first use of `ket.flags`.

## Flags

The browser evaluates remotely (only server clients get rules), per `docs/plan/05-flags-targeting-marketing.md` §6.2–§6.5, §7.1 and §19.

- Delivery: on first use the SDK opens `POST /f/v1/stream` (fetch with a streaming body reader; the same body as `POST /f/v1/evaluate`: `{context, exposures: "none"}`, no `keys`, so every client-visible flag). A `values` event replaces every value, `changed` replaces only the flags it names. 60 s without any data reconnects with a jittered backoff (0.5–1 s, doubling per failure in a row, at most 30 s). The first failure for a context without values from Ket runs one `/f/v1/evaluate`; after 3 failures in a row the SDK also polls `/f/v1/evaluate` every 60 s (and keeps retrying the stream, stopping the poll once it is back). An answer that is not `200 text/event-stream` (an old server, a `503` shedding load, a buffering proxy) stops the stream and polls. Returning to a page whose values are over a minute old re-evaluates. `identify` and `reset` close the stream and reopen it with the new context. The stream code is a lazy chunk (`src/flags-stream.ts`), outside the 4 KB flags budget.
- Reads: `isEnabled` (boolean), `getValue` / `getDetails` (the caller default's JS type must match; a `null` default accepts anything), `getInt` (a safe integer), `getEnum` (a string that is one of the flag's members, and so is the default, when Ket sends the list as `enum` or `members`), `peek` and `getAll` (no exposure). A miss gives the caller's default with reason `ERROR` and `errorCode` `FLAG_NOT_FOUND`, `TYPE_MISMATCH`, `NOT_READY` (before the first values), or the code Ket answered for that flag (e.g. `NEEDS_REMOTE`), spelled as in `packages/flag-vectors`.
- Result fields read from Ket: `value`, `variant`, `reason`, `reasonDetail`, `ruleId`, `fv` (as `flagVersion`), `id` (as `flagId`), `experimentId`, `errorCode`, and `enum` / `members`.
- Exposures: logged on read, once per (unit, flag, variant) per hour, as `$flag_exposure` with `$flag`, `$flag_id`, `$variant`, `$reason`, `$rule_id`, `$flag_version`, `$experiment_id`, `$unit` and `$eval_source` (`remote`, `bootstrap`, `cache`; each only when known). Overrides, errors and `UNVERIFIED` values log none. A `$crash` event (crash plan, through a plugin's `capture`) gets `$active_flags`: `{key: variant}` of up to 50 flags read.
- Bootstrap: `bootstrap` takes plain values or a server `flags.bootstrap()` blob. It is served only when it was evaluated for this browser's identity: `anonymousId` (adopted on a first visit), `appUserId` and, in a server blob, `contextHash`; otherwise the browser evaluates for itself.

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
- Queue: memory only, at most `maxQueue` events (10,000; the oldest are dropped and counted in `SDK_STATS.dropped`). A batch goes out at `flushAt` events (500) or every `flushIntervalMs` (1 s), up to 1000 events per frame, one request in flight. Each request times out after `timeoutMs` (10 s). Retries, 413 split, 415 re-encode, JSON fallback and the 1 h pause on 401/403 follow SDK_SPEC §4, like the browser SDK. Timers are unref'd, so call `shutdown()` (or `flush()`) before exit.
- Edge runtimes: a Worker may be frozen once its response is sent, so pass the flush to the runtime: `ctx.waitUntil(ket.flush())`.
- Flags (05 §6.3, §6.4): on init the client downloads `GET /f/v1/rules`, then opens `GET /f/v1/stream?since=<version>` (fetch with a streaming body reader, also on edge). A `put` (also in the middle of a stream) replaces every flag; a `patch` applies `upsert`, `delete`, `sets` and `setsDelete`; a `patch` whose `base` is not the local version drops the stream, refetches the rules and reopens it. 60 s without data reconnects with a jittered backoff (0.5 s to 30 s); after 3 failures in a row the rules are also polled every 30 s with `If-None-Match` until the stream is back. A server that answers the stream with anything but `200 text/event-stream` is polled and the stream retried every 60 s. Options: `flags: { initTimeoutMs, serverFlagTtlMs, rules }`, `rulesPath` on Node (a JSON or gzipped JSON file from `ket flags export`; with `rules` or `rulesPath` there is no download and no stream), `flags: false` for none at all.
- Reads: `evaluate(ctx, key, default)` → details; `getBool`, `getString`, `getNumber`, `getInt` (a safe integer), `getEnum` (value and default both members), `getJson` → the value or the default with `TYPE_MISMATCH`. All are sync. Before the first payload they give the default with `ERROR` / `NOT_READY`. Error codes are `packages/flag-vectors`'s (`FLAG_NOT_FOUND`, `TYPE_MISMATCH`, `NEEDS_REMOTE`).
- Server-locality flags (stubs in the payload): `POST /f/v1/evaluate` with `keys`, one request per context for the keys read in the same tick, cached per context for `serverFlagTtlMs` (30 s) and dropped when a stream change touches those keys (a `put` drops all). The sync reads give the cached value, else the default with `NEEDS_REMOTE` while they fetch it for the next call; `evaluateAsync` waits up to 50 ms, then gives the default with `REMOTE_TIMEOUT` (`REMOTE_ERROR` when Ket failed); a late answer still fills the cache.
- Exposures: `$flag_exposure` on the event queue on every read of a tracked flag (not errors), once per (unit, flag, variant) per hour in a 50k LRU, with the browser's properties and `$eval_source` `local` or `remote`; `app_user_id` / `anonymous_id` come from `ctx.user`, and a context with neither logs none. Eval counts: one `$flag_eval_summary` per minute (and on `shutdown()`), `properties.$evals` = `[{flag_key, variant, source, evals}]`, `ts` = the minute.
- `flags.bootstrap(ctx, { keys, clientOnly })` returns `{version, contextHash, anonymousId?, appUserId?, flags: {key: {key, value, variant, reason, ruleId, flagVersion, flagId, enum?}}}`, JSON-serializable, and logs no exposure. It evaluates locally once the rules are in, with the server-locality flags in one `POST /f/v1/evaluate` (a flag Ket does not answer is left out). By default the blob holds only client-visible flags: locally that needs the payload to mark each flag `clientVisible`; a payload that does not (today's `/f/v1/rules` SDK form) keeps the default blob on the remote call with `client_only: true`, as before the rules arrive. `clientOnly: false` evaluates every flag locally. The remote call rejects when Ket answers an error or cannot be reached.
- `users.mintToken(appUserId, { ttlS })`: HS256 compact JWS with `kid` in the header and the claims, `ttlS` 1 s to 7 days (default 24 h), via WebCrypto. `mintUserToken(identitySecret, appUserId, opts)` is the same without a client.

Bench gate (05 §15 F1/F9, dedicated runner, manual `bench` workflow): `pnpm --filter @ket/js bench` after `pnpm exec turbo run build --filter=@ket/js^...`; exits 1 when local `evaluate` p99 > 10 µs or `bootstrap()` of 20 flags p99 > 200 µs.

Not here yet: `flags.setUserOverride`, rules webhook push for edge KV, `uncaughtException` / `unhandledRejection` capture (crash plan), the OpenAI/Anthropic client helper, the optional file queue, and more than one request in flight.
