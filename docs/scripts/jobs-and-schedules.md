# Jobs and schedules

Jobs are named handlers that run in the background with retries. Schedules run a handler on a cron expression.
Both are always durable: a failure is retried, and the last failure is kept as a dead letter.

## Jobs

A job is a named handler with JSON arguments:

```ts
jobs.job<{ orderId: string }>("refund").run = async (ctx) => {
  ctx.log.info("refund", { order: ctx.job.args.orderId, attempt: ctx.invocation.attempt });
  const r = await utils.fetch(secrets.ref("billingApi"), {
    method: "POST",
    json: { refund: ctx.job.args.orderId },
  });
  if (!r.ok) throw new Error(`billing answered ${r.status}`); // retried
};
```

`ctx.job` has `id`, `name`, `args` and `enqueuedAt`. A job's timeout is 30 s by default, at most 15 minutes
(`hook({ timeoutMs: 600_000 }, fn)`). Args are JSON; keep them small and pass ids rather than whole objects.

What runs a job:

- **Dashboard action tiles.** An action tile is a button with a small form; pressing it runs the job with the
  form's values as `args` (Op `dashboards.run_action`).
- **Crash alert rules.** A rule's destination can be a script job: the job gets the alert as its args.
- **Notification channels.** An integration of kind `script_job` runs the job with each notification's data, so a
  script reacts to any alert.
- **The Test panel**, with test arguments (see [Test a script](testing.md)).

> [!NOTE]
> `jobs.enqueue(name, args, { delayMs, runAt, uniqueKey, maxAttempts, user })` is part of the script API and needs
> `capabilities({ jobs: true })`. `ket dev` and `@ket/script-test` record the call, but the server answers
> `unavailable` today, so a deployed script cannot enqueue jobs yet. Use a durable `.background` hook for work that
> must happen after an event.

## Schedules

```ts
schedules.cron("nightly-report", "0 3 * * *", { timezone: "Europe/Rome" }).run = async (ctx) => {
  ctx.log.info("nightly report", { at: ctx.schedule.scheduledAt });
  await utils.slackWebhook(secrets.ref("reportsSlack"), { text: "Nightly report is ready" });
};

// run occurrences missed while Ket was down
schedules.cron("hourly-sync", "0 * * * *").run = hook({ catchUp: true }, async (ctx) => {
  ctx.log.info("sync", { name: ctx.schedule.name });
});
```

- **Expressions** have five fields: minute, hour, day of month, month, day of week (`*/15 * * * *`,
  `0 9 * * 1-5`). `@reboot` and expressions that never match are rejected when the version is built.
- **Time zones** are IANA names; the default is UTC. When a daylight-saving change skips an hour, the run happens
  at the first instant after it; a repeated hour runs once.
- **Once per occurrence.** Every node ticks every minute, but each occurrence runs once across the cluster.
  `ctx.invocation.idempotencyKey` is the occurrence's key.
- **Missed runs.** An occurrence more than 2 minutes late (Ket was down) is skipped, unless the handler sets
  `catchUp: true`: then missed occurrences run, at most 100 per schedule per minute.
- **Redeploys.** A redeploy with the same expression and time zone keeps the schedule's next run time.
- **Paused scripts** keep their schedules; occurrences pass without running until the script is resumed.

`ctx.user` is `null` in a schedule. `ctx.schedule` has `name`, `cron` and `scheduledAt`.

## The Jobs page

**Scripts & automation → Jobs** lists every schedule of the environment with its next and last run, and the dead
letters.

- **Enabled** turns a schedule off in this environment only (`script_schedules.update`).
- **Run now** queues one run outside the schedule (`script_schedules.run`).
- **Dead letters** lists jobs and durable hooks that used up their retries, with their hook, attempts and last
  errors (never their arguments). **Retry** puts one back in the queue with its attempts reset; **Delete**
  removes it. The same from a terminal: `ket scripts dead-letters --env production [--retry <job_id>]`.

## Retries

A thrown error, a timeout or a rejected result fails the attempt. Retries back off exponentially (about 10 s, 20 s,
40 s … up to an hour). A circuit breaker that is open for the hook delays the job 30 seconds instead of failing
it. Details: [Delivery semantics](delivery-semantics.md).

## Next

- [HTTP routes, computed values and incoming webhooks](endpoints.md): other always-on entry points.
- [Test a script](testing.md): run a job or a schedule with test input.
