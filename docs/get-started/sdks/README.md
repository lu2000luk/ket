# SDKs

Every SDK takes a key and the URL of your Ket server (`host`); there is no default host. Browser and mobile SDKs
use the environment's **public key** (`ket_pk_…`), server SDKs its **secret key** (`ket_sk_…`).

- [Browser (`@ket/js`)](browser.md): events, page views and clicks, consent, flags, crashes, feedback
- [React (`@ket/react`)](react.md): provider, flag hooks, error boundary
- [Next.js (`@ket/next`)](nextjs.md): server-rendered flags without a flash, middleware, the anonymous id cookie
- [Node, Bun, Deno and Workers (`@ket/js/node`, `@ket/js/edge`)](node.md): events, local flag evaluation, user
  tokens, crashes
- [Go (`ket.dev/go`)](go.md): events, local flags, crashes, `net/http` middleware
- [Elixir (`ket_sdk`)](elixir.md): events, local flags, crash reports from the logger, Plug and Oban
- [Android (`dev.ket:ket-android`)](android.md): events, consent, offline queue, flags, crashes and ANRs
- [Java and Kotlin servers (`dev.ket:ket-server`)](jvm.md): events, local flags, crashes, user tokens
- [OpenFeature](openfeature.md): Ket as the provider of the OpenFeature web, server and Java SDKs
- [Tracing and OpenTelemetry](opentelemetry.md): browser tracing, one-call tracing for Node, Python, Ruby, PHP and .NET, and
  standalone tracing for iOS, Flutter and React Native
- [Any language over HTTP](http.md): the JSON endpoints every SDK uses

## What every SDK does

| | Browser and mobile | Server |
|---|---|---|
| Key | public key | secret key |
| Events | queued, batched, retried with backoff, kept offline | queued in memory, batched, retried |
| Users | an anonymous id, then `identify` on sign-in | an id on every call |
| Flags | evaluated by Ket for the current user, live over a stream | rules downloaded once, evaluated locally per call |
| Crashes | uncaught errors with breadcrumbs | uncaught errors and panics |
| Consent | per purpose, asked from Ket for the visitor's region | set by your backend |

Events are sent in Ket's compact binary format with a JSON fallback; both share the limits of 200 bytes per name
and id and 512 properties per event.

## User tokens

With a public key, the user id an app sends is a claim: anyone can send events as `u_42`. A **user token** proves
it. Your backend mints the token with the environment's identity secret and hands it to the app, which passes it to
`identify`; Ket then marks that user's events and requests as verified (`ctx.user.verified` in hooks), and the
features that must trust the id accept them. The secret comes from
[`environments.identity_rotate`](../../reference/api/projects/environments.identity_rotate.md) or the environment's
settings in the dashboard.

1. Create an identity secret for the environment. It is shown once: store it with your backend's secrets.
2. Mint a token on sign-in:

   ```ts
   import { init } from "@ket/js/node";

   const ket = init("ket_sk_…", {
     host: "https://ket.example.com",
     identitySecret: { env: "env_…", kid: "…", secret: "…" },
   });
   const userToken = await ket.users.mintToken("u_42", { ttlS: 86_400 });
   ```

3. Pass it to the browser SDK: `ket.identify("u_42", {}, undefined, { userToken })`.

Tokens are HS256 JWTs with the user id and an expiry of up to 7 days; the Go, Elixir and JVM SDKs mint them too.
Two secrets are valid at once, so rotating one never signs anybody out.
