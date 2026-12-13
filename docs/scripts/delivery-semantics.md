# Delivery semantics

How often does a handler run for one event, and what happens to its writes when it runs twice? Short answer:

| Variant | Runs per event | User Store, flag override and offer writes |
|---|---|---|
| sync | at most once | effectively once |
| `.background` | at most once | effectively once |
| `.background` with `durable: true` | at least once | effectively once |
| always-durable hooks (jobs, cron, incoming webhooks) | at least once | effectively once |

"Per event" means per event id. Events carry a UUID; when the same batch arrives twice (an SDK retry, a replay
after a crash), Ket recognizes the ids it already handled and does not run the hooks again or count the events
twice.

## At most once

Sync and plain `.background` handlers run in memory. If a node crashes or the user's state moves to another node
while a handler waits in line, that invocation is lost. Use them for work you can afford to miss now and then:
notifications, routing decisions, analytics enrichment.

## At least once

A durable handler is retried until it succeeds:

```ts
capabilities({ kv: "write" });

events.event("order_paid").trigger.background = hook({ durable: true, maxAttempts: 10 }, async (ctx) => {
  const r = await utils.fetch("https://erp.example.com/orders", {
    method: "POST",
    json: { order: ctx.event.props, user: ctx.user?.appId ?? null },
  });
  if (!r.ok) throw new Error(`erp answered ${r.status}`); // a throw means: retry
  await ctx.user?.kv.set("erp_synced", true);
});
```

- Retries back off exponentially (about 10 s, 20 s, 40 s … up to an hour). `maxAttempts` is 1 to 20, default 5.
- After the last attempt the invocation becomes a **dead letter**, kept 30 days. Retry or delete it from
  **Jobs → Dead letters**, `ket scripts dead-letters` or the `script_dead_letters.*` operations.
- A retry runs the same version, unless that deployment was rolled back or quarantined; then it runs the version
  live now.
- `ctx.invocation.attempt` counts the attempts; `ctx.invocation.idempotencyKey` stays the same across them.

## Idempotent writes

Bridge writes carry an idempotency key built from the invocation's key and the call's position, so a repeated
invocation does not apply them twice.

| Write | Repeated invocation |
|---|---|
| `ctx.user.kv.set`, `kv.incr`, `kv.delete` | no-op: Ket returns the first result |
| flag overrides, offers | no-op |
| `events.trigger` | the event id is derived from the invocation, so ingest drops the duplicate |
| `computed.set` | last write wins: the same value again |
| `jobs.enqueue` (not available on the server yet) | `uniqueKey` makes it once |
| `utils.fetch` with a non-GET method from a durable handler | carries an `Idempotency-Key` header (`<idempotency key>:<n>`); the other side decides |
| connectors (`utils.app.db`) | at least once: make your SQL idempotent (`INSERT … ON CONFLICT DO NOTHING`) |

Owner example 2 depends on this: a discount added per event stays correct when the same events are delivered to a
second node or replayed after a crash. See the [engagement discount recipe](../recipes/engagement-discount/README.md).

The updater form of `kv.set` (`set(key, old => …)`) is idempotent per invocation too. If your handler also
does other non-idempotent work before the write, check `ctx.invocation.attempt` or store a marker key.

## Ordering

Sync event hooks run in arrival order per user, so a handler sees the writes of that user's previous event. Nothing
else is ordered: `.background` handlers of one user may run concurrently, and durable retries run later than newer
events.

## Under load

When the script runtime is saturated, Ket sheds work in this order: `.background` first (status `shed`), then sync
hooks after the write (`shed`; the call site continues as if the hook failed), and request-path hooks last
(`rejected`; the hook's fail mode applies). Durable work waits in its queue instead.

## Next

- [Jobs and schedules](jobs-and-schedules.md): enqueued work and cron.
- [Debug a script](debugging.md): find shed, failed and dead-lettered invocations.
