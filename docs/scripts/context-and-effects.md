# Context and effects

Every handler receives one argument, `ctx`: a snapshot of what happened plus helpers. A handler answers in two ways:
its **return value** (for hooks that take one) and **effects**, changes it asks Ket to make through methods on
`ctx`.

```ts
crash.report = async (ctx) => {
  ctx.log.info("crash", { client: ctx.client, release: ctx.crash.release });
  if (ctx.issue.isRegression) {
    ctx.setPriority(5);                       // effect crash.set_priority
    ctx.addTags({ regression: "yes" });       // effect crash.add_tags
  }
};
```

## What every `ctx` has

| Field | What it is |
|---|---|
| `ctx.invocation` | `id` (`inv_…`), `hook`, `attempt` (above 1 only for durable retries), `idempotencyKey` (stable across retries), `deadlineAt`, `scriptVersion`, `deployment`, `depth`, `dryRun` (true in tests and replays) |
| `ctx.env` | `id`, `slug`, `kind` (`production`, `staging`, `development`, `custom`) |
| `ctx.project` | `id`, `slug`, `timezone` |
| `ctx.config` | the environment's [config vars](config-and-secrets.md) |
| `ctx.models` | the AI model aliases: `ctx.models("cheaper")`, `.list()`, `.has(alias)`, `.forDeciding()` |
| `ctx.clients` | the project's client slugs: `ctx.clients("server")` |
| `ctx.user` | the end user this call is about, or `null` (below) |
| `ctx.data` | data passed by the script that triggered this event, else `{}` |
| `ctx.log` | `debug`, `info`, `warn`, `error`: each takes a message and optional attributes |
| `ctx.waitUntil(p)` | keeps a promise running after the handler returns, within the hook's budget |
| `ctx.toJSON()` | a plain snapshot of the context, without config and secrets |
| `ctx.textModelInference`, `ctx.embeddingModelInference` | chat completions and embeddings through Ket's AI proxy (needs `ai: ["complete"]`) |

Each hook family adds its own fields: `ctx.event` and `ctx.userTriggerCount` for events, `ctx.crash` and
`ctx.issue` for crashes, `ctx.request` and `ctx.conversation` for AI requests, `ctx.job` for jobs. The
[hook reference](../reference/hooks.md) names the context type of each hook, and the
[script API reference](../reference/scripts/README.md) lists their fields.

## `ctx.user`

`id` (`usr_…`), `appId` (your user id) and `verified` are always there when a user is known. The profile
(`props`, `counts`, `devices`, `os`) is loaded within a few milliseconds; when it is not ready in time,
`ctx.user.propsLoaded` is `false` and `props` is `{}`.

```ts
capabilities({ kv: "write", users: "read" });

events.event("purchase").trigger = async (ctx) => {
  const u = ctx.user;
  if (!u?.verified) return;                                  // see below
  const total = await u.kv.incr("purchases");                 // User Store
  const pro = await u.inCohort("pro-users");                  // cohort membership
  const last7d = await u.eventCount("purchase", { sinceMs: utils.now() - utils.days(7) });
  ctx.log.info("purchase", { total, pro, last7d });
};
```

| Member | Needs |
|---|---|
| `kv.get`, `kv.getMany` | `kv: "read"` |
| `kv.set` (value or updater), `kv.incr`, `kv.delete` | `kv: "write"` |
| `setProps`, `unsetProps` | `users: "write"` |
| `inCohort`, `eventCount` | `users: "read"` |
| `flags.*`, `offers.*` | `flags`, `offers` |
| `spending` | nothing: the user's AI spend by day and month |

The **User Store** (`ctx.user.kv`) is Ket's own per-user key-value store. Keys starting with `$` are reserved.
`set` with a function is a compare-and-set loop: it reads the current value, calls your function and retries on a
conflict (at most 5 tries, then `conflict`). Your backend reads the same values with a secret key:
`GET /c/v1/users/{app_user_id}/kv?keys=…`.

### `verified`

With a public key, the user id an app sends is only a claim. `verified` is `true` when the request carried a valid
Ket user token for that user, or came from a secret key or a server path. Anything that grants something per user
(a discount, a role, a credit) should check it. The
[identity verification guide](../recipes/identity-verification/README.md) shows how to mint tokens.

### PII

Properties your project tags as PII are masked in `ctx` unless the script declares `pii: true`. Invocation logs
and captured contexts are masked again for members without `pii:read`.

## Results

Hooks that take a result say so in the reference's "Returns" column:

| Hook | Return |
|---|---|
| `ai.onRequest.initialPickModel`, `ai.onRequest.onError` | a model alias or `ModelRef`, a list of them (a fallback chain), or `undefined` to keep the request's model |
| `flags.flag(k).evaluate` | a variant key, or `undefined` for the rules' own result |
| `computed.value(k).compute` | the value |
| `http.route(…).handle` | a `Response` or any JSON value |
| `events.transform` | `{ drop?: ids, set?: { [eventId]: props } }` |

Returning `undefined` (or nothing) always means "no opinion". `null` is the same as no result.

## Effects

Effects are method calls on `ctx` that ask the call site to change something: `ctx.setPriority(5)` on a crash,
`ctx.conversation.setModel(…)` on an AI conversation, `ctx.setCategory("billing")` on feedback. They are recorded
and applied by Ket after the handler returns, not when you call them.

- A sync handler's effects are applied before the call site moves on, so alert rules see the new priority.
- A `.background` handler's effects are applied to the stored object when they arrive. Effects that only make sense
  before the call site moves on (skipping alerts, a fingerprint, AI request parameters) are rejected with
  `effect_rejected`.
- An effect a hook does not allow is rejected. The reference lists the allowed effects per hook and variant.

## Writes outside effects

Bridge calls such as `ctx.user.kv.set`, `events.trigger` and `computed.set` happen when you call
them. They need a [capability](capabilities.md), they count against the invocation's [limits](limits.md), and in
tests they become "would do" entries instead of real writes.

```ts
capabilities({ events: ["long_conversation"] });

ai.conversation.newMessage = async (ctx) => {
  if (ctx.conversation.length > 10) {
    // the user comes from ctx; ctx.toJSON() becomes ctx.data in that event's hooks
    await events.trigger("long_conversation", ctx);
  }
};
```

## Errors

A failing bridge call throws an error with a `code`: `forbidden_capability` (the capability is missing),
`quota_exceeded` (a limit), `deadline_exceeded`, `not_found`, `invalid_input`, `conflict`, `rate_limited`,
`unavailable`, `upstream_error` or `connector_error`, with `details`. An uncaught exception ends the invocation with
status `error`; its message and stack are in the invocation's logs.

```ts
capabilities({ kv: "write" });

events.event("login").trigger = async (ctx) => {
  try {
    await ctx.user?.kv.set("last_login", utils.now());
  } catch (e) {
    ctx.log.warn("could not store last_login", { error: String(e) });
  }
};
```

## Next

- [Capabilities](capabilities.md): what each call needs.
- [Delivery semantics](delivery-semantics.md): what runs once and what may run twice.
