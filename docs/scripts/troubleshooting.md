# Troubleshoot scripts

Find the failing run first: the script's **Invocations** tab, filtered by **Status**, shows the error name, message
and logs ([Debug a script](debugging.md)). Then look the message up below.

## The script never runs

| Check | Fix |
|---|---|
| Is it deployed in this environment? | Saving makes a version; **Deploy** makes it run. The script list shows where each script runs. |
| Is the deployment paused or quarantined? | **Deployments** tab: **Resume**, or deploy a fixed version. |
| Is the hook right? | `events.event("signup")` runs for events named exactly `signup`. The **Hooks** page lists what is installed per hook. |
| Did a `when` prefilter or `sample` skip it? | Those runs show as `filtered` (one row per minute). |
| Is it a `.background` hook under load? | Background work is shed first: look for `shed`. |
| Is it a branch deployment? | Branches run only for users a [branch flag](git.md#branch-flags) routes to them, and their cron hooks are never scheduled. |
| Is it a cron schedule? | **Jobs → Schedules** shows the next run and whether the schedule is enabled in this environment. |

## Errors from bridge calls

A failing call throws a `KetError` with `code`, `message` and sometimes `details`.

### `forbidden_capability`

| Message | Cause | Fix |
|---|---|---|
| `this invocation lacks the <cap> capability` | the script did not declare it | add it to `capabilities({...})` and deploy; a new capability needs [approval](capabilities.md#approving-new-capabilities) |
| `<op> is not available in <hook>` | this hook's variant does not allow that call (for example a notification on the request path) | move the work to `.background` or a job |
| `details.reason: "recursion"` | an AI call from an AI provider hook | do not call the AI gateway from its own provider hooks |
| `details.reason: "egress_denied"`, `"egress_not_allowed"`, `"egress_blocked"` | the [egress policy](limits.md#network) refused the URL | change the policy, or call another host |
| `details.peer_scope` is set | the other Ket instance does not share that Op ([Ket to Ket](../guides/ket-to-ket.md#use-it-from-a-script)) | its admin adds the Op to the share; then run `ket_peers.handshake` here |
| `details.reason: "scratch_read_only"` | a write in a read-only scratch run | run it with **Writes** |
| `details.reason: "not_scratch"` | `utils.scratchpad` outside the scratchpad | load the data with the bridge (`users.get`, …) |
| `reading secrets needs secrets:read` | `secrets.get` in a scratch run without that permission | ask for `secrets:read`, or use `secrets.ref` |

### `read_only_cached_hook`

`<op> is not available in a hook with deps`: a hook declared with `deps` may be answered from its cache, so it may
only read. Writes, `events.trigger`, jobs and `utils.ext.call` are refused; `fetch` allows GET and HEAD only. Drop
`deps` or move the write to a `.background` hook. See [Cached results](hooks.md#cached-results).

### `quota_exceeded`

| Message | Fix |
|---|---|
| `more than <n> bridge calls in this invocation` (also `net.fetch`, `appdb.query`) | batch the work, or move it to `.background` or a durable job, which allow more ([Limits](limits.md#bridge-calls-per-invocation)) |
| `more than <n> response bytes in this invocation` | read less (pagination, smaller queries) |
| `details.reason: "response_too_large"` | a `fetch` response over 8 MiB: ask the API for less |

### `deadline_exceeded`

The hook's deadline passed while a call was waiting. Raise `timeoutMs` up to the hook's maximum, make the call
faster, or move the work to `.background`. On a sync hook the call site has already gone on with the
[fail mode](hooks.md#on-error-and-timeout).

### `unknown_model` and `unknown_client`

`ctx.models("<alias>")` names an alias the environment does not have, or `ctx.clients("<slug>")` a client that
does not exist. Check **AI → Models** or the project's clients, or guard with `ctx.models.has(alias)`. Run
`ket types` so the editor knows your aliases and client slugs.

### Other codes

| Code | Meaning |
|---|---|
| `not_found` | the user, flag, key or job does not exist |
| `invalid_input` | the arguments are wrong; `details` names the field |
| `conflict` | a concurrent write won (retry, or use an idempotency key) |
| `rate_limited` | a rate limit of the target (a connector, an AI provider) |
| `unavailable` | Ket could not reach a dependency in time; retry, or let the durable hook retry |
| `upstream_error` | a provider answered with an error |
| `connector_error` | a [connector](../reference/api/connectors/README.md) call failed; `details` has the connector's error |

## Invocation statuses

| Status | Fix |
|---|---|
| `error` with `InvalidResult` | the return value does not match the hook's result type ([hook reference](../reference/hooks.md), "Returns") |
| `effect_rejected` | the effect is not allowed for this hook or variant; `.background` cannot apply effects that only matter before the call site moves on |
| `timeout` | see `deadline_exceeded` above |
| `killed` | a loop that never awaits, or a crash of the runtime process; three in 10 minutes quarantine the version |
| `circuit_open` | the [breaker](debugging.md#circuit-breakers) opened after repeated failures; fix the cause, then **Reset** on the **Hooks** page |
| `rejected` | a request-path hook could not start in time (pool saturated, or too little deadline left) |
| `shed` | the pool was saturated; background work goes first |
| `error` with `status_<code>` or `connect`, `invalid_result` | an [external script](external-scripts.md#the-answer): what its workflow answered; the log line shows the start of the answer |

## Build errors

The editor's problems list and `ket scripts push` show build diagnostics with their source.

| Diagnostic | Cause | Fix |
|---|---|---|
| `esbuild` syntax errors | the code does not parse | fix the line shown |
| `tsc` errors | a type error; a warning unless the project requires a clean type-check | fix it, or run `ket types` if the editor's types are out of date |
| `deps`: a package or version not found | esm.sh does not have it, or cannot reach it | check the name and version; for air-gapped installs see [npm packages](imports.md#air-gapped-installs) |
| `module evaluation: …` | the top-level code threw, used top-level `await`, or took over 2 s | move work into handlers ([Code that runs at import](imports.md#code-that-runs-at-import)) |
| `no .background variant` | the hook has no `.background` | use the sync variant |
| `a hook id is registered twice` | two assignments to the same hook in one script | merge them into one handler |
| `the bundle is over 10 MB` | large npm packages | import only what you use |
| `<hook> cannot run outside Ket` | an external script names a hook something waits for | use the variant the message names, or a JavaScript script |

Warnings such as `unknown hook option` or `schedule <n> has no schedules.cron:<n> handler` do not block the build.

## Deploy problems

| Symptom | Cause | Fix |
|---|---|---|
| The deploy waits for approval | the environment is [protected](git.md#protected-environments-and-deploy-requests), or the script adds capabilities you cannot grant | another member approves it under **Repository → Deploy requests** |
| A CI deploy is refused listing capabilities | an API key cannot add capabilities without `scripts:grant` | deploy that change once from the dashboard, or give the key `scripts:grant` |
| `there is no integration named <name> in this environment` | an external script's integration is missing or off here | add it under **Settings → Integrations**, or turn it on for this environment |
| An external script fails with `status_404` | the workflow is off, or its path is wrong; n8n's test URL answers only while its editor listens | activate the workflow, check the path, then **Send test** |
| An external script fails with `status_401` or `status_403` | the tool refused the integration's credentials | correct them under **Settings → Integrations** |
| An external script's deployment paused itself | its workflow answered 410: it was deleted or unpublished | publish the workflow or fix the path, then **Resume** |
| A canary rolled back | its error rate or p99 exceeded the stable version's ([automatic rollback](deploying.md#automatic-rollback-and-steps)) | open the canary's failed invocations |
| `ng env/<env> build failed: scripts/<slug>: …` on `git push` | a build failed; nothing moved | fix it and push again |
| `ng … mirrored from <url>` | the branch follows a [linked remote](git.md#linked-remotes) | push to the remote instead |
| `429 too many failed logins` from git | 10 failed sign-ins in 5 minutes | wait 5 minutes; use an API key when the organization requires 2FA or SSO |

## Users show as unverified

`ctx.user.verified` is `false` when an event came from a public key without a valid user token. With
**Require verified identity** on, server-side flags then answer their default with reason `UNVERIFIED`, and
`pk_verified` routes answer `403 identity_unverified`. Send a [user token](../recipes/identity-verification/README.md)
from your backend. The metric `ket_identity_token_invalid_total{reason}` counts rejected tokens by reason.

## Local runs differ from production

`ket dev` and `@ket/script-test` use local data by default: users, config and secrets come from your fixtures and
`.env.local`. Use `ket dev --remote` to read the environment's data, or replay a captured invocation with
`ket scripts replay inv_… --env <env> --local` ([Develop locally](local-development.md)).

## Next

- [Debug a script](debugging.md)
- [Limits](limits.md)
