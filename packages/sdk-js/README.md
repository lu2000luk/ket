# @ket/js

Ket browser SDK (TypeScript, ESM, one runtime dependency: the workspace `@ket/wire` encoder). Node and workers entrypoints are roadmap #40.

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
