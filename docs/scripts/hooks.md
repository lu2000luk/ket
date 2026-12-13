# Hooks

A hook is a named point where Ket calls your code. You register a handler by assigning a function to the hook's
path in the script API:

```ts
crash.report = async (ctx) => {
  if (ctx.crash.level === "fatal") ctx.setPriority(5);
};
```

Every hook, its timeout, what it may return and which effects it may apply is listed in the
[hook reference](../reference/hooks.md). This page explains the rules they share.

## Sync and `.background`

Every hook path has two variants.

```ts
capabilities({ kv: "write" });

// sync: the call site waits for it (here: alert rules run after it)
crash.report = async (ctx) => {
  if (ctx.client === ctx.clients("server")) ctx.setPriority(5);
};

// .background: never awaited; the return value is ignored
crash.report.background = async (ctx) => {
  await utils.slackWebhook(secrets.ref("opsSlack"), { text: `${ctx.issue.shortId}: ${ctx.issue.title}` });
};

// durable .background: retried until it succeeds (at-least-once)
events.event("signup").trigger.background = hook({ durable: true }, async (ctx) => {
  await ctx.user?.kv.incr("signups_seen");
});
```

| | Sync (`x.y = …`) | `.background` (`x.y.background = …`) |
|---|---|---|
| The call site waits | yes, up to the sync timeout | no |
| Return value | used (a model pick, a flag variant, a response) | ignored |
| Effects | applied before the call site moves on | applied to the stored object when they arrive; effects that only matter before the call site moves on are rejected |
| Default timeout | per hook, e.g. 5 s for `crash.report`, 50 ms for `ai.onRequest.initialPickModel` | 5 s (max 30 s); durable 30 s (max 15 min) |
| Under load | shed after `.background` | shed first |

A script may register both variants of one path. They are separate handlers with separate hook ids:
`crash.report` and `crash.report.background`. For keyed hooks the suffix goes before the key:
`events.event("signup").trigger.background` has the id `events.trigger.background:signup`.

Pick sync when the call site should see your result or effects: a routing decision, a priority before alert rules,
a write the user's next event must see. Pick `.background` for notifications, syncs and anything slow.

A few hooks have no `.background` variant because the call site cannot proceed without a result: the AI provider
conversion hooks, `insights.transform`, `journeys.node` and the messaging provider hooks. Registering `.background`
on one fails the build.

## What "sync" holds up

Sync never holds an app's request unless the hook is on the request path. Ingest answers your SDK as soon as an
event is safely written; a sync event hook then holds only the **next sync hook of the same user**.

| Kind | Examples | What waits |
|---|---|---|
| Request path | `ai.onRequest.*`, `ai.conversation.newMessage`, `flags.flag(k).evaluate`, `http.route`, `computed.value(k).compute`, `crash.beforeGroup`, `events.transform` | the app's request |
| After the write | `events.event(n).trigger`, `users.*`, `crash.report`, `feedback.submitted` | the next step: the user's next sync event hook, alert rules, notifications |
| Always durable | `jobs.job(n).run`, `schedules.cron(…).run`, `webhooks.incoming(n).receive`, `users.deleted`, `cohorts.cohort(k).entered` | the job that runs it |

Request-path hooks have short budgets (tens of milliseconds) and tighter [limits](limits.md) on bridge calls.

### Per-user order

Sync event hooks run one at a time per user, in the order the events arrived. A handler sees the User Store writes
of that user's previous event. Owner example 2 relies on this: each event adds to a discount the previous event
wrote. A slow sync event hook delays that user's later hooks, never other users'. If you do not need the order,
use `.background`.

## Always-durable hooks

Jobs, cron schedules, incoming webhooks, `users.deleted` and cohort changes already run inside a job. Their plain
path is durable: retried with backoff, then kept as a dead letter. `.background` is accepted on them as an alias
with the same behaviour. See [Jobs and schedules](jobs-and-schedules.md).

## On error and timeout

Each hook has a fail mode, shown in the reference's "On error" column.

| Mode | What happens | Examples |
|---|---|---|
| `open` | the call site continues as if no script ran | `ai.onRequest.initialPickModel` keeps the requested model, `crash.beforeGroup` keeps the default fingerprint |
| `closed` | the call fails | `computed.compute` answers stale data or `503 compute_failed`, `http.route` answers `500` |
| `log` | logged; the call site moves on | `events.trigger`, `crash.report` |
| `retry` | the job retries | always-durable hooks |

`ai.onRequest.beforeSend` is fail-open by default. `hook({ onError: "closed" }, fn)` makes an error or timeout block
the request with `503 hook_failed`, which is what a guardrail wants.

A result that does not match the hook's result type counts as an error (`invalid_result`).

## Several handlers on one hook

Several scripts may handle the same hook in an environment: up to 3 for sync request-path hooks, up to 20 for the
rest. They run in `priority` order (lower first, default 100), then by script slug.

- **Pick hooks** (`initialPickModel`, `onError`, `flags.evaluate`, `computed.compute`): the first handler that
  returns a value wins; the rest are skipped.
- **Effect hooks** (`beforeSend`, `beforeGroup`, `events.transform`, `newMessage`): handlers run one after the
  other, each seeing the previous one's changes. On conflict the later write wins.
- **Other sync hooks**: handlers run concurrently and share one deadline.
- **`.background` and durable**: independent invocations, concurrently.

## Hook options

Wrap the handler in `hook(options, fn)` to set options:

```ts
capabilities({ kv: "read" });

events.event("checkout").trigger = hook(
  { timeoutMs: 2000, priority: 10, sample: 0.25 },
  async (ctx) => {
    const plan = await ctx.user?.kv.get("plan");
    ctx.log.info("checkout", { plan: plan ?? null });
  },
);
```

| Option | Applies to | Meaning |
|---|---|---|
| `timeoutMs` | every hook | the sync timeout, up to the hook's maximum |
| `priority` | every hook | order among handlers of the same hook (lower first, default 100) |
| `sample` | every hook | 0 to 1: run for this share of triggers, chosen by a stable hash of the trigger id |
| `durable` | `.background` only | retried until it succeeds (at-least-once) |
| `maxAttempts` | durable only | 1 to 20, default 5 |
| `onError` | hooks that allow it (`ai.onRequest.beforeSend`) | `"closed"` blocks the request on error |
| `deps`, `cacheTtlMs` | sync hooks with a result | cache the result; see [below](#cached-results) |
| `catchUp` | cron schedules | run occurrences missed while Ket was down |
| `needs` | `ai.*` hooks | `["messages"]` puts the full request messages into `ctx.request.messages` |
| `auth`, `cors`, `rateLimit` | `http.route` | see [HTTP routes](endpoints.md#http-routes) |
| `when` | every hook | a filter expression; stored, but not evaluated yet: the handler runs for every call and the build shows a warning. Check the condition inside the handler. |
| `prefetch` | every hook | accepted and validated; read values with `ctx.user.kv` as usual |

## Cached results

A sync hook that returns a result can declare the inputs it depends on. Ket then caches the result and skips the
script while those inputs are unchanged:

```ts
ai.onRequest.initialPickModel = hook({ deps: ["user.props.plan"] }, async (ctx) =>
  ctx.user?.props.plan === "pro" ? ctx.models("smart") : ctx.models("fast"));
```

- Paths: `user`, `user.props[.key]`, `user.flags[.key]`, `user.kv[.key]`, `user.cohorts`, `user.counts`,
  `conversation[.field]`, `request.<field>`, `input.<field>`, `config[.key]` and `env`; at most 16.
- The cache key includes the version, so a redeploy starts fresh. Entries live `cacheTtlMs` (default 24 h, at most
  7 days) and are kept per node.
- A handler with `deps` may only read: writes, `events.trigger`, `jobs.enqueue` and non-GET `fetch` fail with
  `read_only_cached_hook`.
- Anything the handler reads that is not declared (the time, a fetched body, `ctx.config` without `config`) can be
  stale until the entry expires. Declare every input that changes the answer.
- Tests, replays and scratch runs always run the code. The script's **Invocations → Cache** tab shows hit rates and
  clears the cache (Op `script_cache.clear`).

## Loops

An event a script triggers with `events.trigger` can run hooks too. Chains stop at depth 3: a deeper trigger fails
with `forbidden` (reason `depth`). An event never re-enters the same script and hook it came from.

## Next

- [Context and effects](context-and-effects.md): what each handler receives and may change.
- [Hook reference](../reference/hooks.md): every hook.
