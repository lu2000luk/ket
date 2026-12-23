# Limits

Every number a script can run into, in one place. A limit that is hit ends in a `KetError` with a code you can
catch (`deadline_exceeded`, `quota_exceeded`, `forbidden_capability`) or a build error. The causes and fixes are
in [Troubleshooting](troubleshooting.md).

## Time

| What | Default | Maximum | Set with |
|---|---|---|---|
| Sync hook | per hook (e.g. 50 ms for `ai.onRequest.initialPickModel`, 5 s for `crash.report`) | per hook | `hook({ timeoutMs })` |
| `.background` hook | 5 s | 30 s | `hook({ timeoutMs })` |
| Durable hook, job, schedule | 30 s | 15 min | `hook({ timeoutMs })` on the handler |
| HTTP route | 1 s | 10 s | route `timeoutMs` |
| Scratchpad run | 10 s | 30 s | **Timeout**, `--timeout` |
| Module load (top-level code) | 2 s | | |

The [hook reference](../reference/hooks.md) lists each hook's sync timeout and its maximum. CPU time counts against
the same deadline: a loop that never awaits is stopped by the watchdog, and the invocation ends `killed`.

When a sync hook's deadline passes, the call site goes on with the hook's [fail mode](hooks.md#on-error-and-timeout).
Bridge calls still in flight fail with `deadline_exceeded`.

## Bridge calls per invocation

Every call into Ket (`users.get`, `kv.*`, `fetch`, connector queries (`utils.app.db`, calls of `utils.ket`), effects that write) counts.

| Invocation | Bridge calls | `fetch` | connector queries (`utils.app.db`, calls of `utils.ket`) | Response data |
|---|---|---|---|---|
| Sync, on the request path | 10 | 1 | 2 | 1 MiB |
| Sync | 100 | 10 | 20 | 8 MiB |
| `.background` | 100 | 10 | 20 | 8 MiB |
| Durable (durable hooks, jobs, schedules) | 1,000 | 100 | 200 | 32 MiB |
| Scratchpad | 1,500 | 20 | 50 | 8 MiB |

"Request path" hooks run while an app's request waits: the AI request and response hooks, `flags.evaluate`,
`computed.compute`, `http.route` and a few others (the "Sync: call site waits before" column of the
[hook reference](../reference/hooks.md) says what each holds up). "Response data" is the total size of what bridge calls return into the invocation. Past any
of these the call fails with `quota_exceeded`.

Move heavy work to `.background` or a [job](jobs-and-schedules.md#jobs) when it does not fit.

## Per invocation

| What | Limit |
|---|---|
| Log lines | 256 lines and 64 KiB; then one `[logs truncated]` line |
| Effects returned | 100 |
| Trace spans (`utils.trace.span`) | 256, each with at most 16 attributes of up to 1 KiB |

## Sizes

| What | Limit |
|---|---|
| Your source | 200 files, 1 MB together |
| Bundle | 10 MB (source map 20 MB) |
| npm imports per build | 500 files, 20 MB, 30 s to resolve |
| HTTP route request body | 128 KiB |
| HTTP route response body | 256 KiB |
| Computed value | 64 KiB of JSON |
| Incoming webhook | 1 MiB per request; 48 KiB of UTF-8 text reaches the script |
| Config var | 16 KiB per value, 64 KiB per environment, 500 vars |
| Secret | 64 KiB |
| `fetch` response | 8 MiB |

## Network

`fetch` in a script goes through Ket's egress proxy.

- **HTTPS only**, unless the instance sets [`KET_SCRIPTS_ALLOW_HTTP`](../reference/env-vars.md#ket_scripts_allow_http).
- **Always blocked**: loopback, link-local and cloud metadata addresses, whatever the settings say.
- **Private networks** (RFC 1918, CGNAT and IPv6 ULA addresses) are allowed, so scripts can reach in-house
  services, unless the policy blocks them.
- **Redirects** are followed up to 10 hops; each hop is checked again.
- **Timeout**: the invocation's remaining deadline, at most 10 s per request.
- **Response**: at most 8 MiB; a larger one fails with `quota_exceeded` and `details.reason: "response_too_large"`.

The project's egress policy narrows this further: **Script settings → Network egress (all environments)** in the
dashboard, or [`script_egress.update`](../reference/api/scripts/script_egress.update.md) (`scripts:admin`).

| Setting | Effect |
|---|---|
| `deny_hosts` | never these targets; checked first |
| `allow_hosts` | when not empty, only these targets; a listed target may be private even with `block_private_network` |
| `block_private_network` | refuse private addresses too (default off) |

Entries are a host (`api.example.com`), its subdomains (`*.example.com`), an IP or a CIDR; at most 200 per list.
Changes reach every node within 10 seconds.

A refused request fails with `forbidden_capability` and `details.reason` `egress_denied` (a denied host),
`egress_not_allowed` (not in the allowlist) or `egress_blocked` (a blocked address).

## Rates and concurrency

| What | Limit |
|---|---|
| Invocations in flight per node | 256 ([`KET_SCRIPTS_MAX_INFLIGHT`](../reference/env-vars.md#ket_scripts_max_inflight)) |
| Memory per workerd process | 1 GiB ([`KET_WORKERD_MEMORY_MAX`](../reference/env-vars.md#ket_workerd_memory_max)) when cgroups are on; see [Script resource limits](../hosting/script-limits.md) |
| Event hook lane per user | 64 queued events, then `shed` |
| Scratchpad | 30 runs a minute per member, 3 at once |
| HTTP routes | `rateLimit` per route |

When the pool is saturated Ket sheds `.background` work first, then sync hooks after the acknowledgement, and
request-path hooks last ([Under load](delivery-semantics.md#under-load)).

## Retention

| What | Kept |
|---|---|
| Invocation rows | 30 days |
| Log lines | 7 days |
| Captured inputs (replays) | 7 days |
| Dead letters | 30 days |

## Breakers and quarantine

- A [circuit breaker](debugging.md#circuit-breakers) opens for 30 s after 5 failures in a row, or more than 50 %
  failures over at least 20 calls in 10 s.
- A version killed 3 times in 10 minutes is [quarantined](deploying.md#pause-resume-and-quarantine).

## Next

- [Troubleshooting](troubleshooting.md)
- [Debug a script](debugging.md)
