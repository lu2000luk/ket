# Identity verification

A public key (`ket_pk_…`) ships inside your web page or app, so anyone can read it and send events as `u_42`, or ask
for `u_42`'s flags. A **user token** proves the user id: your backend signs it after the user signs in, your app
passes it along, and Ket trusts that id.

```text
user signs in ──▶ your backend mints a token (identity secret) ──▶ your app: ket.identify("u_42", …, { userToken })
                                                                       │
                                     every request carries ket-user-token ──▶ Ket marks the user verified
```

## What verification changes

With **Require verified identity** on (the default for new environments), over a public key:

| Feature | Without a valid token | With one |
|---|---|---|
| Events | stored, with `identity_verified = 0` | stored as verified |
| Scripts | `ctx.user.verified` is `false` | `true` |
| Server-side flags, per-user overrides, offers, in-app messages and inbox | the environment's default, reason `UNVERIFIED`; no exposure recorded | evaluated for the user |
| User KV and computed values with `public_verified` visibility | `403 identity_unverified` | readable for that user |
| HTTP routes with `auth: "pk_verified"` | `403 identity_unverified` | `ctx.user` is the token's user |

Requests with a secret key and events your server sends are always verified. An invalid or expired token never
makes a request fail: the request goes on as unverified, so no analytics are lost.

Turning the setting off restores the old model, where any public-key caller may claim any user id.

## Setup

### 1. Get the identity secret

**Settings → Environments → (environment) → Identity tokens → Rotate secret**, or
[`environments.identity_rotate`](../../reference/api/projects/environments.identity_rotate.md) (`secrets:reveal`):

```sh
curl -X POST "https://ket.example.com/api/v1/environments/$ENV_ID/identity/rotate" \
  -H "authorization: Bearer $KET_TOKEN"
```

```json
{ "id": "env_01h455vb4pex5vsknk084sn02q", "kid": "k3", "secret": "c2VjcmV0LWV4YW1wbGU", "active_kids": ["k3", "k2"] }
```

The secret is shown once. Store `id` (the environment), `kid` and `secret` with your backend's secrets. Each
environment has its own.

### 2. Mint tokens in your backend

Mint one when a user signs in (or when your app asks for a fresh one) and return it to the app.

Node.js, Bun, Deno, edge runtimes:

```ts
import { mintUserToken } from "@ket/js/node";

// from your secret store: id, kid and secret as the rotation returned them
declare const identity: { env: string; kid: string; secret: string };

export async function ketToken(appUserId: string): Promise<string> {
  return mintUserToken(identity, appUserId, { ttlS: 86_400 });
}
```

`@ket/js/edge` exports the same function. With a server client, `ket.users.mintToken(appUserId, { ttlS })` signs
with its `identitySecret` option (see [SDKs](../../get-started/sdks/README.md#user-tokens)).

Go:

```go
import ket "ket.dev/go"

token, err := ket.MintUserToken(
	ket.IdentitySecret{Env: os.Getenv("KET_ENV_ID"), Kid: os.Getenv("KET_IDENTITY_KID"), Secret: os.Getenv("KET_IDENTITY_SECRET")},
	appUserID,
	ket.MintOptions{TTL: 24 * time.Hour},
)
```

A client created with `Options.IdentitySecret` has `client.MintUserToken(appUserID, ket.MintOptions{})`.

Elixir:

```elixir
secret = %{env: System.fetch_env!("KET_ENV_ID"), kid: System.fetch_env!("KET_IDENTITY_KID"),
           secret: System.fetch_env!("KET_IDENTITY_SECRET")}
token = KetSdk.mint_user_token(secret, app_user_id, ttl_s: 86_400)
```

Kotlin and Java (server SDK):

```kotlin
val options = KetServerOptions("https://ket.example.com").apply {
    identitySecret = IdentitySecret(env = envId, kid = kid, secret = secret)
}
val ket = KetServer("ket_sk_…", options)
val token = ket.mintUserToken(appUserId, ttlS = 86_400)
```

Python, Ruby, PHP or anything else: any JWT library works. The token is a compact JWS, `HS256`, signed with the
secret string's bytes, with `kid` in the header and these claims:

| Claim | Value |
|---|---|
| `sub` | your user id, 1 to 200 bytes; must equal the id the app identifies with |
| `env` | the environment id (`env_…`) |
| `iat` | issued at, unix seconds |
| `exp` | expiry, at most 7 days after `iat` (24 hours is a good default) |
| `kid` | the secret's `kid` |

```python
import time
import jwt  # PyJWT

def ket_token(app_user_id: str) -> str:
    now = int(time.time())
    claims = {"sub": app_user_id, "env": ENV_ID, "iat": now, "exp": now + 86_400, "kid": KID}
    return jwt.encode(claims, SECRET, algorithm="HS256", headers={"kid": KID})
```

A token is at most 4096 bytes. Ket allows 60 seconds of clock skew for `iat` and `exp`.

### 3. Pass the token from your app

Browser (`@ket/js`): give the SDK a function that fetches a fresh token from your backend. It is called when the user
has no token or the current one expires within a minute.

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", {
  host: "https://ket.example.com",
  getUserToken: async () => (await fetch("/api/ket-token", { credentials: "include" })).text(),
});

ket.identify("u_42", { plan: "free" });
```

Or hand it over yourself: `ket.identify("u_42", {}, undefined, { userToken })`, `ket.setUserToken(token)` later,
`ket.setUserToken(null)` on sign-out (with `ket.reset()`). The `userToken` init option sets the first one.

Android (`dev.ket`): `ket.identify(appUserId, userToken = token)` and `ket.setUserToken(token)`.

Plain HTTP: send the `ket-user-token` header on public-key requests (`/i/v1/…`, `/f/v1/…`, `/c/v1/…`, client-side
`/ai/v1/…`), or a `user_token` field in JSON event batches.

## Use it in scripts

`ctx.user.verified` tells a hook whether the user id was proven. Check it before anything that gives a user
something, like the [engagement discount](../engagement-discount/README.md). A hook can also skip unverified users
before it runs: `hook({ when: "user.verified" }, handler)`.

This route lets the signed-in user read their own discount from the browser, with the public key and their token:

```ts title=script.ts
capabilities({ kv: "read" });

http.route("GET /me/discount").handle = hook(
  { auth: "pk_verified", cors: { origins: ["https://app.example.com"] } },
  async (ctx) => {
    // over a public key, ctx.user is the user the token proves; a secret key names no user
    if (!ctx.user) return new Response("this route is for signed-in users", { status: 400 });
    return { discount: utils.int(await ctx.user.kv.get("suggestedDiscount")) };
  },
);
```

```ts
export async function myDiscount(userToken: string): Promise<number> {
  const res = await fetch("https://ket.example.com/c/v1/fn/identity/me/discount", {
    headers: { authorization: "Bearer ket_pk_…", "ket-user-token": userToken },
  });
  return ((await res.json()) as { discount: number }).discount;
}
```

`identity` is the script's slug. Without a valid token the route answers `403 identity_unverified` and the script
does not run.

## Rotate the secret

Each environment keeps two active secrets. **Rotate secret** creates a new one; the previous one keeps verifying
until the next rotation, and the one before it stops at once.

1. Rotate, and deploy your backend with the new `kid` and secret.
2. Tokens minted with the previous secret keep working until they expire, so nobody is signed out.
3. Rotate again only after the old tokens have expired (your `ttlS`, at most 7 days), or right away if a secret
   leaked: then every token signed with the older secret fails and those users count as unverified until they get
   a new one.

[`environments.identity_get`](../../reference/api/projects/environments.identity_get.md) lists the active `kid`s.

## Turn the requirement on or off

**Settings → Environments → (environment) → Identity tokens → Require verified identity (signed user tokens)**, or
[`environments.identity_update`](../../reference/api/projects/environments.identity_update.md) with
`require_verified_identity` (`projects:admin`). Leave it on unless every per-user feature you use is fine with
claimed ids.

## Troubleshooting

Ket never logs tokens. It counts rejected ones in the metric `ket_identity_token_invalid_total{reason}`:

| `reason` | Fix |
|---|---|
| `malformed` | not three base64url parts, longer than 4096 bytes, or a `crit` header |
| `bad_alg` | sign with `HS256` |
| `unknown_env` | the environment has no identity secret yet: rotate once |
| `unknown_kid` | the `kid` is not one of the two active secrets: mint with the current one |
| `bad_signature` | wrong secret, or the secret was not used as plain bytes (do not base64-decode it) |
| `wrong_env` | `env` names another environment: each has its own secret |
| `expired` | mint a new one; with `getUserToken` the SDK does |
| `not_yet_valid` | `iat` or `nbf` is more than 60 s in the future: check the server clock |
| `ttl_too_long` | `exp − iat` over 7 days |
| `bad_claims` | `sub` missing, empty or over 200 bytes, or `iat`/`exp` not numbers |

A valid token for another user than the one the request identifies also leaves the request unverified: mint the
token for the same id you pass to `identify`.

## Test it

| Input | Result |
|---|---|
| `GET /me/discount` for a user whose `suggestedDiscount` is 15 | `{ "discount": 15 }` |
| the same for a user without a discount | `{ "discount": 0 }` |
| no user (a secret-key call) | `400` |
