# Node, Bun, Deno and Workers (`@ket/js/node`, `@ket/js/edge`)

The server client of `@ket/js`: events for any user, flags evaluated locally from downloaded rules, user tokens
and crash reports. It uses the environment's **secret key**; never ship it to a browser. `@ket/js/node` is for
Node; `@ket/js/edge` uses only Web APIs, for Cloudflare Workers, Deno and Bun.

```sh
npm i @ket/js
```

```ts
import { init } from "@ket/js/node";

const ket = init("ket_sk_…", { host: "https://ket.example.com" });

ket.capture({ event: "order_paid", userId: "u_42", properties: { total: 42.5 } });
ket.identify({ userId: "u_42", anonymousId: "anon_…", set: { plan: "pro" } });
ket.group({ userId: "u_42", groupType: "company", groupKey: "acme", properties: { tier: "gold" } });
```

Events wait in memory and go out in batches every second or every 500 events. Before the process exits, call
`await ket.shutdown()`, or let `ket.handleSignals()` do it on `SIGTERM` and `SIGINT`. `queuePath` keeps the
queue in a file across restarts.

## Flags

```ts
import { init } from "@ket/js/node";

const ket = init("ket_sk_…", { host: "https://ket.example.com" });
await ket.flags.ready(); // optional: waits for the first rules (2 s at most)

const ctx = { user: { appId: "u_42", props: { plan: "pro" } } };
const on = ket.flags.getBool(ctx, "new-checkout", false);
const details = ket.flags.evaluate(ctx, "banner", "none"); // value, variant, reason, rule
```

The client downloads the environment's rules once, follows changes over a stream and evaluates every read in
memory: no request per flag. Each read logs an exposure. `ket.flags.bootstrap(ctx)` returns the values for the
browser SDK's `bootstrap` option, so a server-rendered page starts with them.

## Requests

`ket.withContext({ userId, sessionId, ip, userAgent }, fn)` makes these the defaults of every event, crash and
AI header inside `fn`, across `await`s. Pass the browser's session with the `x-ket-session` header
(`ket.sessionHeaders()` in the browser SDK) to tie server events to the visitor's session.

On Workers, give the flush to the runtime: `ctx.waitUntil(ket.flush())`, or wrap the handler with `wrapFetch` from
`@ket/js/edge`, which also reports thrown errors.

On Cloudflare the wrapper also sends the ray id of the incoming request with every call to Ket, so a
[request trace](../../guides/request-analysis.md#edge-on-cloudflare) shows the Worker that made the call. This needs
`nodejs_compat`, which keeps the request in scope across awaits.

## Crashes and user tokens

`ket.captureException(err, { userId: "u_42" })` reports an error; uncaught exceptions and unhandled rejections are
reported on Node by default. `ket.users.mintToken(appUserId)` mints the [user token](README.md#user-tokens) for
the browser.

More in the [package README](../../../packages/sdk-js/README.md#server-sdk-ketjsnode-ketjsedge).
