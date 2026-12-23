# Run hooks in n8n, Node-RED, Activepieces or Windmill

An external script has no code. It names the hooks it handles and the workflow that handles them, and Ket sends
each invocation there as a signed HTTP request. Versions, canaries, rollbacks, git, invocations and the circuit
breaker work as for any script.

| Tool | Integration kind | Setup |
|---|---|---|
| n8n | `n8n` | [n8n](../admin/integrations/n8n.md) |
| Node-RED | `node_red` | [Node-RED](../admin/integrations/node-red.md) |
| Activepieces | `activepieces` | [Activepieces](../admin/integrations/activepieces.md) |
| Windmill | `windmill` | [Windmill](../admin/integrations/windmill.md) |
| Any HTTPS endpoint | `workflow` | [HTTP workflow](../admin/integrations/http-workflow.md) |

## Create one

In n8n and Activepieces, the [Ket Trigger](../admin/integrations/n8n.md#the-ket-nodes) node and the
[Ket piece](../admin/integrations/activepieces.md#the-ket-piece) create, deploy and delete the script for you. By hand:

1. Add the integration (**Settings → Integrations**) with the tool's URL and a signing secret.
2. **Scripts → New script**, then **Runs in: Another tool**.
3. In the **Editor** tab choose the integration, the workflow's path or URL and the hooks. **JSON** shows the same
   file as text.
4. **Send test** calls the workflow and shows its answer. Nothing is stored or deployed.
5. **Deploy**, stable or as a canary.

## The file

The script's one source file is `ket.external.json`:

```json
{
  "hooks": [
    { "id": "events.trigger.background:order_paid", "durable": true },
    { "id": "schedules.cron:nightly", "cron": "0 3 * * *", "timezone": "Europe/Rome" }
  ],
  "external": {
    "integration": "n8n",
    "path": "ket/orders",
    "mode": "async",
    "timeout_ms": 10000,
    "pii": "masked"
  }
}
```

| `external` | Meaning |
|---|---|
| `integration` | the install's name; it resolves per environment, so staging can use another server |
| `path` or `url` | where in the tool: a path for n8n, Node-RED and Windmill, the full URL for Activepieces and HTTP workflows (`workflow` defaults to the install's own URL). A URL must be on the install's origin |
| `target` | Windmill only: `script` (default), `flow` or `route` |
| `mode` | `async` (default) or `reply` |
| `timeout_ms` | 100 to 30000, default 10000. The upper limit is [`KET_EXTERNAL_HOOK_MAX_TIMEOUT_MS`](../reference/env-vars.md#ket_external_hook_max_timeout_ms) |
| `pii` | `masked` (default) or `full` |

| Hook field | Meaning |
|---|---|
| `id` | the hook id |
| `durable` | queue the invocation and retry it until the tool accepts it |
| `cron`, `timezone`, `catch_up` | for `schedules.cron:<name>` |
| `node` | for `journeys.node:<key>`: `{"name": "Score", "outputs": ["high", "low"]}` |
| `sample`, `priority` | as in [hook options](hooks.md) |

`name` and `description` are allowed beside `hooks` and `external`. An unknown setting is refused.

## Which hooks

A hook can leave Ket when nothing waits for it or a job already runs it. The **External** column of the
[hook reference](../reference/hooks.md) says which:

- `.background`: the background form of the hook (`crash.issueCreated.background`).
- `yes`: always-durable hooks: `schedules.cron`, `jobs.run`, `webhooks.receive`, `cohorts.entered`, `cohorts.left`,
  `users.deleted`.
- `reply`: `journeys.node`, where the workflow's answer is the result.

Hooks a request or an insert waits for, such as `ai.onRequest.initialPickModel` or `events.transform`, are refused
when the version is built, with the reason `hook_not_external`. A script with `journeys.node` hooks uses
`mode: "reply"` and has no other hooks.

A workflow has no bridge. It changes data by calling Ket's [REST API](../reference/api/README.md) with a service
key.

## The request

`POST`, `Content-Type: application/json`, signed as in
[Standard Webhooks](https://github.com/standard-webhooks/standard-webhooks/blob/main/spec/standard-webhooks.md):

| Header | Value |
|---|---|
| `webhook-id` | `inv_…`, the same for every attempt of a delivery: use it to drop duplicates (`delivery_id` in the output of the Ket Trigger and the Ket piece) |
| `webhook-timestamp` | unix seconds of this attempt |
| `webhook-signature` | `v1,<base64 HMAC-SHA256 of "<id>.<timestamp>.<body>">`; two values, separated by a space, while a previous secret is set |
| `ket-hook`, `ket-env` | the hook id and the environment id |
| `ket-test` | `1` for tests |
| `traceparent` | the trace of the invocation |

The key is the signing secret's text. Of a `whsec_…` secret it is the base64-decoded part after the prefix.

```json
{
  "type": "ket.hook.invoke",
  "timestamp": "2026-11-30T10:00:00Z",
  "data": {
    "invocation_id": "inv_…",
    "attempt": 1,
    "hook": "events.trigger.background:order_paid",
    "org": "org_…",
    "project": "prj_…",
    "env": "env_…",
    "script": { "slug": "orders-to-n8n", "version": 3 },
    "trigger_id": "…",
    "test": false,
    "ctx": { "event": { "name": "order_paid", "properties": { "total": 42 } } },
    "ctx_truncated": false,
    "ctx_url": null
  }
}
```

`ctx` is the hook's [context](context-and-effects.md) as JSON.

**Personal data.** With `pii: "masked"`, properties tagged PII, email addresses, IP addresses, phone numbers, names
and postal addresses become `"‹pii›"`. Email and IP addresses are also found inside longer text. Ids stay, so the workflow can call back; an app that uses email addresses as
user ids sends them. `pii: "full"` sends everything. It is a [capability](capabilities.md) (`pii`), so the first
deploy with it needs a member who may grant capabilities.

**Large contexts.** A request is at most 256 KiB
([`KET_EXTERNAL_HOOK_MAX_BYTES`](../reference/env-vars.md#ket_external_hook_max_bytes)). A longer `ctx` is cut field
by field, `ctx_truncated` is `true` and `ctx_url` returns the whole of it: one `GET`, no key, within 15 minutes. It
needs [`KET_PUBLIC_URL`](../reference/env-vars.md#ket_public_url), else `ctx_url` is `null`.

## The answer

In `async` mode any 2xx is a success and the body is ignored. An execution, job or run id in the answer is kept as
the invocation's run id in the tool.

In `reply` mode the 2xx body is the hook's result as JSON. For `journeys.node`:

```json
{ "port": "high", "data": { "score": 9 } }
```

| Answer | Status | Then |
|---|---|---|
| 2xx | `ok` | |
| 2xx in `reply` mode with another shape | `invalid_result` | retried when durable |
| no answer in time, `408`, or `204` in `reply` mode | `timeout` | retried when durable |
| 3xx | `error` | redirects are not followed: use the final URL |
| 410 | `error` | the script's deployment in this environment is paused and the integration is marked failing |
| 401, 403 | `error` | retried when durable; check the integration's credentials |
| 404 | `error` | retried when durable; activate the workflow and check its path |
| 429 | `rejected` | the durable retry waits for `Retry-After` |
| 503 | `error` | the durable retry waits for `Retry-After` |
| other 4xx, 5xx, connection or TLS failure | `error` | retried when durable |

A `.background` hook without `durable` gets one attempt. Durable and always-durable hooks retry with the
[usual backoff](jobs-and-schedules.md) and end as a dead letter. When a tool is unreachable or answers 5xx several
times in a row, calls to that integration stop for 30 seconds (`circuit_open`).

## Test it

**Send test** builds the version, sends one request with `ket-test: 1` and shows the status, headers, body and run id
of the answer. With n8n, **n8n test URL** calls `/webhook-test/`, which works while the n8n editor listens.

[`scripts.test`](../reference/api/scripts/scripts.test.md) does the same: `version_id` tests a version that is not
deployed, `test_url: true` uses n8n's test webhook. A test really runs the workflow, so the agent and MCP clients
need a member's approval for it. `scripts.test_cases` refuses external scripts.

## Git and the CLI

In git the file is `scripts/<slug>/ket.external.json`, alone in its folder (a `script.json` may sit beside it). A
push builds and deploys it as [any other script](git.md). With the CLI, `ket scripts push` and `ket scripts deploy`
send it; `ket dev` skips it.

## Invocations

Each attempt is one row in the **Invocations** tab, with the round trip as its duration, one log line (method, path,
status) and the first 1 KiB of the answer. [`script_invocations.list`](../reference/api/scripts/script_invocations.list.md)
returns them with `runtime: "external"` and `external_ref`, the run id in the tool.
