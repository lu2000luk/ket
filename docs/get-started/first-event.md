# Send your first event

An event is something a user did (`signup`, `checkout_started`) with properties. This page sends one with
`curl`, finds it in the dashboard, then sends the same from code. It assumes the [quickstart](quickstart.md)
install at `http://localhost:8080` with the project `app`.

## 1. Create a public key

In the dashboard, open **Organization settings → API keys → New API key**, pick **Public key** and the
environment `dev`, and create it. Copy the key (`ket_pk_…`): it is shown once.

A public key is safe to ship in a browser or a mobile app. It can send events and read the flags marked visible to
client SDKs, nothing else. Your servers use a **Secret key** (`ket_sk_…`) instead.

## 2. Send an event

```sh
curl -X POST http://localhost:8080/i/v1/e \
  -H "Authorization: Bearer ket_pk_…" \
  -H "Content-Type: application/json" \
  -d '{"event": "signup", "app_user_id": "u_42", "properties": {"plan": "pro"}}'
```

Ket answers `200` with `{"accepted": 1, …}`. Every event needs `app_user_id` (your id for a signed-in user) or
`anonymous_id` (a random id for a visitor), or both. To send several at once, post
`{"events": [ … ]}` to `/i/v1/batch`.

## 3. Find it

Open **Live events** in the `dev` environment: the event shows up within a second or two, with its properties
and the user `u_42`. **Users** lists `u_42`, and **Event explorer** charts `signup` over time once more events
arrive.

## 4. Send it from code

In the browser:

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "http://localhost:8080" });
ket.identify("u_42", { plan: "pro" });
ket.track("signup", { plan: "pro" });
```

On a server, with the secret key:

```ts
import { init } from "@ket/js/node";

const ket = init("ket_sk_…", { host: "http://localhost:8080" });
ket.capture({ event: "signup", userId: "u_42", properties: { plan: "pro" } });
await ket.shutdown(); // sends what is queued before the process exits
```

The browser SDK also records page views, clicks, web vitals and crashes without extra code; turn that off with
`autocapture: false`. [SDKs](sdks/README.md) covers React, Next.js, Go, Elixir, Android, the JVM and the rest.

## Good to know

- **Prove who the user is.** With a public key, `app_user_id` is a claim. Hooks and data requests that must trust
  it check `ctx.user.verified`; pass a [user token](sdks/README.md#user-tokens) minted by your backend to make it
  verified.
- **Names.** Event and property names are free text up to 200 bytes. Names starting with `$` are Ket's own
  (`$pageview`, `$flag_exposure`).
- **Consent.** The browser SDK asks Ket which consent mode applies to the visitor and holds events until they
  agree where the law needs it; see [consent and cookies](../admin/consent.md).
- **Other senders.** PostHog clients can send to `/i/v1/compat/posthog`, and OpenTelemetry traces and logs go to
  `/otlp/v1/*`; see [OpenTelemetry](../guides/opentelemetry.md) and
  [Ket as a non-collector](../guides/ket-as-non-collector.md).
