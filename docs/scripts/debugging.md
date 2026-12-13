# Debug a script

Every handler run is an **invocation** with an id (`inv_…`), a status, timings, its log lines and its bridge
calls. Failed invocations also keep their exact input, so you can replay them against a fix.

```sh
ket scripts logs welcome --env production --status error,timeout
ket scripts replay inv_01jf3s8m4kq2t9x7n4k5m3w2ab --env production
```

## Find the invocation

Open the script and pick the **Invocations** tab. Each row shows the time, hook, status, duration and error.

- **Search hooks and errors**: text in the hook id, error name or message, or an exact trigger id (an event
  uuid, a job id).
- **Hook**, **Status** and **Duration** (**Over 100 ms**, **Over 1 s**, **Over 5 s**) filter the list.
- **Replayable** keeps only invocations whose input was captured.
- **Live** refreshes the list as new runs come in.
- **All logs** switches to the log lines of every invocation, with **Min level** and **Search log messages**.

The same list is [`script_invocations.list`](../reference/api/scripts/script_invocations.list.md), which also
filters by version, deployment, user and time range.

### Statuses

| Status | What happened | What the caller got |
|---|---|---|
| `ok` | the handler returned a valid result | the result |
| `error` | it threw, or returned something the hook does not accept (error name `InvalidResult`) | the hook's fail mode |
| `timeout` | it ran past its deadline | the fail mode |
| `killed` | the watchdog killed its process (a CPU loop past the deadline) or the process crashed | the fail mode |
| `effect_rejected` | an effect it returned was refused (see the error) | the result without that effect |
| `filtered` | the hook's `when` prefilter or `sample` skipped it (one row per minute, with the count) | nothing ran |
| `circuit_open` | its [circuit breaker](#circuit-breakers) is open | the fail mode, without running |
| `shed` | the pool was saturated, so a post-ack or background run was dropped | as if it failed |
| `rejected` | the pool was saturated, or too little of the deadline was left, on the request path | the fail mode |

Fail modes are listed per hook in [Hooks](hooks.md#on-error-and-timeout). A durable hook or job that ends in a
failure is retried; see [Delivery semantics](delivery-semantics.md).

## Read one invocation

Click a row. The drawer shows:

- **Facts**: time, duration (wall), CPU, bridge calls and their total time, version, node, and **cold start**
  when the version was loaded for this call.
- **Error**: name, message and the top stack frame.
- **Logs**: the run's `ctx.log.*` lines in order, including late lines from calls the handler did
  not await.
- **Bridge calls**: each call with its start offset, duration and outcome, as a waterfall.
- **Ctx** and **Result**: the captured input and what the version returned, when captured.

[`script_invocations.get`](../reference/api/scripts/script_invocations.get.md) returns the same.

### What is captured

| Invocation | Input captured |
|---|---|
| failed (any status but `ok` and `filtered`) | always |
| `ok`, outside production | a 1 % sample |
| `ok`, in production | never |

Captures are kept 7 days, log lines 7 days and invocation rows 30 days. Values tagged as personal data are masked
for members without `pii:read`. Secret-looking values in logs are redacted before they are stored.

## Logs

```ts
users.identified = async (ctx) => {
  ctx.log.info("identified", { plan: String(ctx.user.props.plan ?? "free") });
  if (!ctx.user.verified) ctx.log.warn("unverified identify");
};
```

Each line has a level (`debug`, `info`, `warn`, `error`), a message and attributes. An invocation keeps at most
256 lines and 64 KiB; later lines are replaced by one `[logs truncated]` line. Use `ctx.log`, not `console`:
`console.*` of a deployed script reaches only the server's own log.

From the terminal:

```sh
ket scripts logs welcome --env production              # the last 50 lines
ket scripts logs welcome --env production --follow     # then stream new ones (Ctrl-C stops)
ket scripts logs welcome --env production --status error --limit 20   # failed invocations instead
```

The API is [`script_logs.query`](../reference/api/scripts/script_logs.query.md): filter by script, version,
invocation, minimum level, text and time.

## Replay

Replay runs a captured input again, against the deployed version or a fix, without side effects: writes are
recorded as "would do", as in the [Test panel](testing.md#what-a-test-may-do).

| Where | How |
|---|---|
| Dashboard | **Replay** in the invocation drawer; **Open scratchpad** loads the input into the [scratchpad](scratchpad.md) |
| Editor | the [Test panel](testing.md#captured-invocations) lists captured invocations as inputs |
| CLI | `ket scripts replay inv_… --env production` (also `evt_…`: rebuild the ctx from a stored event) |
| Your machine | `ket scripts replay inv_… --env production --local` runs your working copy in local workerd and prints both results |
| API | [`scripts.test`](../reference/api/scripts/scripts.test.md) with `from: {inv_id}` or `from: {event_id}` |

An `ok` production invocation has no capture: replay from its event (`evt_…`) or reproduce it in staging.

## Traces

On a request, every handler is a span (`script <slug> <hook>`) in the request's trace, with one child per bridge
call. Add your own spans with `utils.trace`:

```ts
events.event("checkout").trigger = async (ctx) => {
  const total = await utils.trace.span("price", async () => 42, { items: 3 });
  utils.trace.event("priced", { total });
  ctx.log.info("priced", { requestId: utils.trace.requestId });
};
```

See [Request analysis](../guides/request-analysis.md) for the flamegraph and which requests are kept.

## Circuit breakers

Each pair of deployment and hook has a breaker. It opens for 30 seconds after 5 failures in a row, or when more
than half of at least 20 calls in 10 seconds fail. While open, calls do not run: they end `circuit_open` and the
hook's fail mode applies. Then one probe call runs; success closes it.

The **Hooks** page lists tripped breakers under **Circuit breakers**. **Reset** closes one on every node, for
example after fixing the API a script calls. The API is
[`script_breakers.list`](../reference/api/scripts/script_breakers.list.md) and
[`script_breakers.reset`](../reference/api/scripts/script_breakers.reset.md) (`scripts:deploy`).

Jobs and durable hooks wait 30 seconds while their breaker is open instead of spending an attempt.

## Dead letters

A job or durable hook that used up its retries becomes a dead letter, kept 30 days. **Jobs → Dead letters** lists
them with the hook, attempts and failure time (never the payload); **Retry** queues it again, **Delete** drops it.

```sh
ket scripts dead-letters --env production
ket scripts dead-letters --env production --retry job_01jf3t0c8w5n2x9y4z6a7b8c9d
```

## Quarantine

A version whose process the runtime had to kill 3 times in 10 minutes (an endless loop, a handler stuck past its
deadline) is quarantined: its deployments are paused, so a quarantined canary leaves everyone on stable. See
[Pause, resume and quarantine](deploying.md#pause-resume-and-quarantine).

## The handler registry

The **Hooks** page shows what the dispatcher runs: per hook, its handlers in order with script, priority, stable
and canary versions, timeout and fail mode, plus invocation counts. The API is
[`script_handlers.list`](../reference/api/scripts/script_handlers.list.md) and
[`script_handlers.stats`](../reference/api/scripts/script_handlers.stats.md) (counts per status since the nodes
started; read twice for a rate).

## Cached hooks

For hooks declared with `deps` ([Cached results](hooks.md#cached-results)), the **Invocations** tab shows a
**Cache** table: deps, TTL, hits, misses and hit rate, and cached runs carry a **cached** tag. **Clear cache**
([`script_cache.clear`](../reference/api/scripts/script_cache.clear.md)) drops the stored results when a handler
reads something its deps do not name. A deploy never needs it: the cache key includes the version.

## Next

- [Troubleshooting](troubleshooting.md): common errors and their fixes.
- [Limits](limits.md): deadlines and quotas.
