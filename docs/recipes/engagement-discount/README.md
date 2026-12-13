# Engagement discount

Reward free users who keep coming back: after their tenth completed lesson, every further lesson raises their
suggested discount by 5 %, up to a cap you set. The plan comes from your own Redis; the discount lives in Ket's User
Store, where your app reads it at checkout.

```ts title=script.ts
capabilities({ kv: "write", connectors: { kv: "read" } });

events.event("lesson_completed").trigger = hook({ prefetch: { kv: ["suggestedDiscount"] } }, async (ctx) => {
  // only users your backend vouched for: a public key alone can claim any user id
  if (ctx.user?.appId && ctx.user.verified && ctx.userTriggerCount > 10) {
    // the plan lives in your own Redis, connected as the "kv" connector
    if ((await utils.app.db("kv").get(`plan:${ctx.user.appId}`)) === "free") {
      // an updater: safe to replay, the write happens once per event
      await ctx.user.kv.set("suggestedDiscount", (old) =>
        Math.min(utils.int(old) + 5, ctx.config.maxFreeUserDiscount));
    }
  }
});
```

## Setup

1. **Connectors**: connect your Redis as a connector named `kv`; read-only is enough. The script reads keys like
   `plan:u_42`.
2. **Config vars**: create `maxFreeUserDiscount`, a number, for example `20`.
3. Send the `lesson_completed` event from your app, with user tokens: events from unverified users are ignored.
4. Read the discount where you need it, from your backend with a secret key:

   ```sh
   curl "https://ket.example.com/c/v1/users/u_42/kv?keys=suggestedDiscount" \
     -H "authorization: Bearer ket_sk_…"
   ```

   ```json
   { "values": { "suggestedDiscount": { "value": 15, "version": 3, "expires_at": null } } }
   ```

See [Connecting app databases](../../admin/connectors.md), [Config vars](../../scripts/config-and-secrets.md#config-vars)
and [Identity verification](../identity-verification/README.md).

## How it works

- `events.event("lesson_completed").trigger` runs for every stored `lesson_completed` event. It is a sync hook: the
  user's next hooked event waits for it, so each run sees the previous run's write.
- `ctx.userTriggerCount` counts this user's `lesson_completed` events, this one included.
- `ctx.user.verified` is true only when the event carried a valid user token
  or came from a secret key. Without the check, anyone with your public key could raise any user's discount.
- `prefetch: { kv: ["suggestedDiscount"] }` loads the key with the user, so the updater's read costs no round trip.
- `ctx.user.kv.set(key, updater)` is a compare-and-set: the updater gets the current value (`old`), and Ket
  retries it if another write got there first. The write is keyed by the event, so a replayed event (a node
  restart, a retry) does not add 5 % twice.
- `utils.int(old)` turns a missing value into `0`.
- The `kv` connector's `get` runs `GET` on your Redis; the connector capability allows only reads.

## Test it

| Input | Result |
|---|---|
| 11 events of a verified free user | `suggestedDiscount` is `5` |
| the same 11 events again | still `5` |
| 15 more events | `20`: capped by `maxFreeUserDiscount` |
| 11 events of an unverified user | no write |

```ts
import { test } from "node:test";
import { configure, expect, fixtures, invoke, kv, mockConnector } from "@ket/script-test";

configure({ script: "ket/scripts/engagement-discount/index.ts", config: { maxFreeUserDiscount: 20 } });

test("the 11th lesson of a verified free user gives 5 %", async () => {
  mockConnector("kv", { get: "free" });
  const user = fixtures.user({ id: "usr_a1", appId: "a1", verified: true });
  for (let i = 1; i <= 11; i++) {
    const ctx = fixtures.event("lesson_completed", {
      user,
      userTriggerCount: i,
      invocation: { idempotencyKey: `e${i}` },
    });
    await invoke("events.trigger:lesson_completed", ctx);
  }
  expect(kv.get("usr_a1", "suggestedDiscount")).toBe(5);
});
```

## Variations

- Expire the discount: `ctx.user.kv.set("suggestedDiscount", updater, { ttlMs: 30 * 86_400_000 })`.
- Show it in the app without your backend: put it in a computed value with `public_verified` visibility and read
  it with `ket.computed.get(...)`, or serve it from a `pk_verified` route as the identity verification recipe
  does.

See [Computed values](../../scripts/endpoints.md#computed-values).
