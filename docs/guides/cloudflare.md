# Cloudflare Workers

Cloudflare can export the traces and logs of your Workers over OTLP. Ket takes them on its normal OTLP receiver, so
they show up in Traces and Logs next to your own services, with the Worker as the service. Logpush adds what a Worker
does not see: the requests of a zone, firewall events and audit logs.

Four parts, usable on their own:

- **Destinations**: Ket gives you a URL and a key per signal, you enter them at Cloudflare. No Cloudflare token.
- **Logpush jobs**: Cloudflare uploads a dataset to Ket every 30 seconds. By hand, or created by Ket.
- **A Tail Worker**: a small Worker that posts the logs and exceptions of your other Workers to Ket, for accounts with
  neither of the two above. By hand, or uploaded by Ket.
- **A connection**: a Cloudflare API token stored in Ket. Ket then makes the destinations at Cloudflare itself, turns
  the export of your Workers on without a deploy, watches all of it, and reads the
  [metrics of your Workers](#worker-metrics).

Requirements: Ket reachable from the internet over https (`KET_PUBLIC_URL`), and a Cloudflare plan with Workers
Observability export. Cloudflare prices exported events; see its
[observability pricing](https://developers.cloudflare.com/observability/pricing/).

## In the dashboard

**Settings > Integrations > Add > Cloudflare** opens "Connect Cloudflare". It also opens from the empty Traces and Logs
pages, and from Requests when requests come through Cloudflare and nothing is connected. Choose the environment and one of
two ways:

| | API token | Copy and paste |
|---|---|---|
| Ket's access to Cloudflare | a token you create for it | none |
| Destinations | made by Ket | you enter the values, in the order of Cloudflare's form |
| Workers | turned on after a preview of the Wrangler lines | you add the Wrangler lines and deploy |
| Logpush, metrics | chosen in the next steps, or skipped | a job by hand under **Logpush** |
| Who may | organization admins, or whoever manages a connection that exists | members with `integrations:write` and `keys:write` |

The last step waits for the first delivery and marks each destination when it arrives. You can close it: the same state is
on the Cloudflare page. A step you skipped is there too.

The page, **Settings > Integrations > Cloudflare**, has five tabs:

| Tab | What it has |
|---|---|
| Overview | the connection with **Check now** and **Replace token**, the destinations, what already sends here from Cloudflare with **Take over**, and everything Ket created with **Remove from Cloudflare** |
| Workers | every Worker with where its traces and logs go, the Workers a deploy turned off with **Turn on again**, and the Tail Worker |
| Logpush | the jobs, their datasets, filters and keys, and jobs that already deliver here |
| Metrics | usage and estimated cost, tracked Workers, Cron Triggers, and Ket's share of the query limit |
| Zones | traffic metrics and trace settings per zone |

Workers, Metrics and Zones need a connection. Click a destination, Worker or job for its delivery seen from both sides, its counters, limits and key. **New key** makes a
new one: Ket sets it at Cloudflare itself for a managed destination, and shows it once for a pasted one. The old key works
for one more day, or until the new one delivers.

The page offers what your role may do. Changing a destination or job that a connection manages needs `integrations:admin`
where the connection lives: an organization's connection needs an organization admin. Tracking a Worker needs
`monitors:write` in the project; dropping one or reading its history needs it in the organization.

The sections below do the same through the API.

## Send traces and logs

Create the destinations of an environment. Each signal gets its own, with its own key, and the answer shows each key
once. `KET_PAT` is a [personal token](../admin/access.md):

```sh
curl -X POST "https://ket.example.com/api/v1/environments/$ENV_ID/cloudflare/destinations" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"signals": ["traces", "logs"]}'
```

Then, at Cloudflare, open
[Observability > Destinations](https://dash.cloudflare.com/?to=/:account/observability/destinations), choose **Add
destination** and enter one per signal:

| Field | Traces | Logs |
|---|---|---|
| Destination name | `ket-prod-traces` | `ket-prod-logs` |
| Destination type | Traces | Logs |
| OTLP endpoint | `https://ket.example.com/otlp/v1/traces` | `https://ket.example.com/otlp/v1/logs` |
| Custom header | `Authorization`: `Bearer ket_sk_...` | `Authorization`: `Bearer ket_sk_...` |

Cloudflare sends an empty test request when you save. Ket answers it and sets the destination's `verified_at`, so you
know Cloudflare reaches Ket before any Worker runs.

Last, name the destinations in each Worker's Wrangler config and deploy it:

```toml
[observability]
enabled = true

[observability.traces]
enabled = true
destinations = ["ket-prod-traces"]
head_sampling_rate = 1
persist = false

[observability.logs]
enabled = true
destinations = ["ket-prod-logs"]
head_sampling_rate = 1
persist = false
invocation_logs = true
```

`persist = true` keeps the data at Cloudflare too. `cloudflare_destinations.guide` returns these values and the
snippet as TOML and JSONC with your names filled in; it never contains a key.

With a connection there is nothing to paste: see [Let Ket set it up](#let-ket-set-it-up).

## What Ket does with the data

Attributes stay as Cloudflare sends them. Ket adds or sets:

| Field | Value |
|---|---|
| Service | `service_map[<script>]` of the destination, else `service.name`, else `cloudflare.script_name`, else `faas.name`, else the script another span of the same invocation names, else `cloudflare-worker` |
| Source | `cloudflare` |
| Ray id | `cloudflare.ray_id` is copied to every span and log of the same invocation in the request |
| Status | `ERROR` when the outcome is `exception`, `exceededCpu` or `exceededMemory` and Cloudflare left the status unset |
| Resource | `ket.cf.destination`, and `cloud.account.id` when the connection uses one account |

Set `user.id` on a span and it links to that user, as with any other
[OpenTelemetry data](opentelemetry.md#linking-to-users-sessions-crashes-and-ai-calls).

Cloudflare may send the same request twice. Ket remembers each stored request for 15 minutes
(`KET_CLOUDFLARE_DEDUPE_S`) and drops the repeat, per node, or across nodes with Valkey.

## Exceptions as crashes

An uncaught exception of a Worker is a [crash](crashes.md) of the platform `cloudflare-worker`, with issues, alerts and
assignment like any other. It is grouped by Worker, exception type and the top function of the stack, or the
message when there is no stack; the release is the Worker's version id, and the tags have the ray id and the trace id.

Traces, logs, Logpush and the Tail Worker can all report the same exception. Ket keeps the first and drops the others,
by ray id, or by the start of the run for cron, queue and alarm runs. A trace may only say that the Worker failed, so for
messages and stacks send logs, `workers_trace_events` or the Tail Worker too. Such a trace waits 60 seconds
(`KET_CLOUDFLARE_EXCEPTION_WAIT_S`) for the details from another path before it becomes a crash and fires the hook.

These crashes count against the environment's crash rate. `KET_CLOUDFLARE_CRASHES=false` stores none; the logs and the
[hook](#scripts-and-hooks) stay.

## Requests that went through Ket

Ket joins Worker spans, Logpush rows and its own [request traces](request-analysis.md#edge-on-cloudflare) by trace id and
ray id. A request to Ket then shows the Worker around it, its log lines, and what Cloudflare's cache and firewall did.
Ket itself needs `KET_TRUSTED_PROXIES=cloudflare` to read the ray id
([reverse proxy guide](../hosting/reverse-proxy.md#cloudflare)). When it is not behind Cloudflare, call it from the Worker
with `@ket/js/edge` inside `withRequest(request, ...)`, which sends the ray id along.

A Worker's trace in Traces has a **Request trace** link when Ket kept a request of the same trace.

Paste a ray id (`230b030023ae2822-SJC`, or the 16 digits) into the command palette or the search of Requests to open its
request with the edge's row and the Worker's spans. In the search of Logs it finds the lines of that Worker run.

### One trace from the edge to Ket

Cloudflare can trace a zone and send the trace on to the origin ("Forward to origin"). A request then is one trace: the
edge, your Workers, Ket. With a connection whose token may edit **Zone Observability**:

```sh
curl -X PATCH "https://ket.example.com/api/v1/orgs/$ORG_ID/integrations/cloudflare/cloudflare/zones/example.com/tracing" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"forward_context": true}'
```

This turns the zone's tracing on without storing the traces at Cloudflare; pass `persist: true` to keep them there.
Leave `propagation_policy` at `reject` for a public site: `accept` lets any caller choose the trace. `dry_run` only shows
the result, and `cloudflare.remove` puts the zone's settings back. Without a token, change the same settings under
**Observability > Traces** of the zone at Cloudflare. The API is in beta at Cloudflare.

## Sampling and limits

- Cloudflare samples first, with `head_sampling_rate` per Worker and signal.
- `sample_ratio` on a destination samples again in Ket, by trace id, so a trace stays whole. `ERROR` spans and logs at
  `ERROR` or above are always kept.
- A destination takes 200,000 items per minute (`KET_CLOUDFLARE_ITEMS_PER_MIN`, or `items_per_min` on the
  destination). Above that Ket answers 429 with `Retry-After`. Items Ket could not store (503) do not count.
- The [OTLP limits](opentelemetry.md) and the environment's OpenTelemetry settings apply as well.

```sh
curl -X PATCH "https://ket.example.com/api/v1/environments/$ENV_ID/cloudflare/destinations/$DESTINATION_ID" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"sample_ratio": 0.2, "service_map": {"shop-api": "checkout"}}'
```

## Keys

A destination's key works only for its own signal's OTLP path. Every other endpoint refuses it: event ingest, the app
API, MCP and the other signal. A leaked key can write that one signal into that one environment and nothing else.

- **Rotate**: `cloudflare_destinations.rotate_key` returns a new key. The old one works 24 more hours by default
  (`grace_s`), so enter the new header at Cloudflare in that time. For a destination Ket manages it writes the header
  at Cloudflare itself and ends the old key as soon as data arrives with the new one.
- **Revoke**: `cloudflare_destinations.delete` stops the key at once, a key still in its grace period too. One that
  Ket manages is deleted at Cloudflare as well; delete a pasted one there yourself, or it keeps getting 401.

To refuse a destination's or job's key from anywhere but
[Cloudflare's own addresses](https://www.cloudflare.com/ips/), set `KET_CLOUDFLARE_RESTRICT_IPS=true`. It is off by
default, because Cloudflare does not document which addresses its deliveries come from: check with one destination first.
Refused requests get 403, and `last_error` names the address. A Tail Worker is a Worker and comes from Cloudflare too.

## Tail Worker

Cloudflare calls a [Tail Worker](https://developers.cloudflare.com/workers/observability/logs/tail-workers/) after each
run of the Workers that name it. Ket's sends one log per `console` call, one per uncaught exception with its stack, and
one for the run with its outcome. It also works for the user Workers of a dispatch namespace. Tail Workers need the
Workers Paid or Enterprise plan, and Cloudflare bills their CPU time, not their requests.

With a connection Ket uploads it with its own key and adds it to your Workers, without a deploy:

```sh
curl -X POST "https://ket.example.com/api/v1/environments/$ENV_ID/cloudflare/tail" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"integration": "cloudflare", "workers": ["shop-api"]}'
```

Then add it to the Wrangler config of each of these Workers, or their next deploy detaches it. Ket checks every 5 minutes
and says which Worker lost it:

```toml
[[tail_consumers]]
service = "ket-tail"
```

`cloudflare_tail.attach` and `cloudflare_tail.detach` change the list later; other Tail Workers of a Worker stay.

Without a connection, leave `integration` out. The answer has the code (`guide.worker_js`), its `wrangler.toml` and the
key, shown once. Save the first two as `index.js` and `wrangler.toml` in one directory and run:

```sh
npx wrangler deploy
npx wrangler secret put KET_KEY
```

It is a destination of mode `tail`: change its limits with `cloudflare_destinations.update`, its key with `rotate_key`, and
remove it with `delete`, which also takes it out of the Workers when Ket uploaded it. Its logs have the source
`cloudflare:tail`. Use it for Workers whose logs do not come over another way: the lines would be stored twice, the
exceptions once.

## Logpush

A Logpush job uploads one dataset of an account or a zone to Ket. Cloudflare has Logpush for Workers on its paid plan
and for the zone and account datasets on Enterprise.

| Dataset | Becomes |
|---|---|
| `workers_trace_events` | a log per `console` call, one per exception and one per invocation, with the Worker as the service |
| `http_requests` | edge requests, linked to the kept [request trace](request-analysis.md) of the same ray id |
| `firewall_events` | logs of the service `cloudflare-security`, and an edge request for each blocked request |
| `audit_logs_v2`, `audit_logs` | logs of the service `cloudflare-audit`, and chart annotations |
| `nel_reports` | logs of the service `cloudflare-nel`: failed requests as browsers saw them |
| `ai_gateway_events` | logs of the service `cloudflare-ai-gateway` with provider, model, tokens and cost; see [AI Gateway](#ai-gateway) |
| `zaraz_events` | product events; see [Zaraz](#zaraz) |
| 30 others: DNS, Gateway, Access, Spectrum, Page Shield, Turnstile and more | logs of the service `cloudflare-<dataset>`, every field as `cloudflare.<Field>` |

### Create a job

With a [connection](#connect-an-account) Ket creates the job at Cloudflare. `scope_id` is the zone's domain or id; an
account dataset needs none when the connection has one account:

```sh
curl -X POST "https://ket.example.com/api/v1/environments/$ENV_ID/cloudflare/logpush" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"dataset": "http_requests", "integration": "cloudflare", "scope_id": "example.com"}'
```

Without `integration` nothing happens at Cloudflare. The answer has what to enter there, and shows the key once:

```sh
curl -X POST "https://ket.example.com/api/v1/environments/$ENV_ID/cloudflare/logpush" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"dataset": "workers_trace_events"}'
```

- `curl`: a command that creates the job with your own Cloudflare token.
- `request_body`: the same as JSON, for Terraform or a script.
- `destination_conf`: the destination alone, for the dashboard. Choose **HTTP destination** and paste it:
  `https://ket.example.com/logpush/v1/workers_trace_events?header_Authorization=Bearer%20ket_sk_...`

`cloudflare_logpush.guide` returns the same without creating anything, with every field the dataset has. For a job made
in the dashboard, keep the output type NDJSON and send the fields in `required_fields`.

Cloudflare uploads a test file before it accepts a job. Ket answers it and sets `verified_at`.

A job for `workers_trace_events` also needs `logpush = true` in the Worker's Wrangler config.

### Jobs that exist already

`cloudflare_logpush.list` with `integration` also returns `unmanaged`: jobs of the account that deliver to this Ket but
are not in it. `cloudflare_logpush.adopt` takes one over. It keeps the job's fields, filter and state and replaces the
key in its destination.

### What is stored

- **Filter.** `http_requests` jobs start with a filter that leaves cache hits without an error at Cloudflare. Pass your
  own `filter` in Cloudflare's [filter syntax](https://developers.cloudflare.com/logs/logpush/logpush-job/filters/), or
  `null` for everything.
- **Edge requests.** A request with a kept trace in Ket is always stored with that trace. Of the others `edge_mode`
  `errors` (default) stores answers of 500 and above, blocked requests and Worker failures; `all` stores each one, up to
  500 a second per environment (`KET_LOGPUSH_EDGE_ROWS_PER_S`).
- **Annotations.** Successful changes in the audit logs mark the charts: Worker deploys as `deploy`, and WAF rules, DNS
  records and cache purges as `infra`. `annotate` chooses among `workers`, `waf`, `dns`, `cache`, `page_rules` and
  `logpush`; the actor's email is masked. Of 2,000 lines at most 50 changes are marked
  (`KET_LOGPUSH_MAX_ANNOTATIONS`); the logs have them all, and `last_error` says how many were left out.
- **Privacy.** IP addresses follow the environment's IP setting, URLs and paths lose their query string, and the PII
  policy applies.
- **Repeats.** Cloudflare uploads a file again after a failed delivery. Ket recognizes what it stored of it for 15
  minutes (`KET_CLOUDFLARE_DEDUPE_S`).

### AI Gateway

A job for `ai_gateway_events` shows AI calls that go through Cloudflare's AI Gateway instead of Ket's
[AI proxy](ai-gateway.md). Each call is a log with the usual attributes (`gen_ai.provider.name`, `gen_ai.request.model`,
`gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`) and its cost in `ket.ai.cost_micros`. Prompts and answers are
never requested. The dashboard template "Cloudflare AI Gateway" shows requests, cost and tokens per model, and the
errors.

### Zaraz

A job for `zaraz_events` stores what your site sends with
[`zaraz.track`](https://developers.cloudflare.com/zaraz/web-api/track/) as events of the environment, with the source
`import:cloudflare_zaraz`. Turn on the Logpush option in Zaraz's settings first. An event needs a user: `user_id`, or an
anonymous `client_id`, `clientId` or `distinct_id`, among its properties; one without any is counted in `sampled`. A page
that also runs Ket's SDK does not count twice: the same event of the same user within 2 seconds is left out.

### Limits of an upload

| Limit | Default | Setting |
|---|---|---|
| Size, decompressed | 100 MB | `KET_LOGPUSH_MAX_BODY_MB` |
| Lines | 500,000 | `KET_LOGPUSH_MAX_LINES` |
| Decompressed to compressed size, above 8 MiB | 200 to 1 | `KET_LOGPUSH_MAX_RATIO` |
| Time | 120 s | `KET_LOGPUSH_TIMEOUT_S` |
| One line | 1 MiB; longer ones are left out | |
| Jobs per environment | 50 | `KET_LOGPUSH_MAX_JOBS` |

Ket sets the first two on the jobs it creates, so Cloudflare cuts its files to fit. It also sets how long Cloudflare
collects logs before an upload: 30 seconds (`KET_LOGPUSH_UPLOAD_INTERVAL_S`, 30 to 300). After changing any of the
three, send `{"enabled": true}` to `cloudflare_logpush.update` for each job.

Cloudflare drops what a failing job could not deliver, so Ket refuses an upload only over these limits, for a wrong
key or dataset, or while it is over its write limit (503, sent again). A record it cannot read is counted in `rejected`,
with the reason in `last_error`.

### Keys of a job

A job's key opens only the upload path of its dataset. Everyone who can read the job at Cloudflare sees it in the
destination. `cloudflare_logpush.rotate_key` sets a new one at Cloudflare for a job Ket created or adopted, and returns
the new `destination_conf` for one made by hand; the old key works 24 more hours (`grace_s`).
`cloudflare_logpush.delete` deletes the job at Cloudflare too and stops the key at once. When the connection is gone, pass
`ket_only` and delete the job at Cloudflare yourself.

## Connect an account

`cloudflare.connect` stores an API token as an [integration](../admin/integrations/README.md) of kind `cloudflare`.
`cloudflare.token_check` runs the same check without storing anything:

```sh
curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/cloudflare/token-check" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d "{\"token\": \"$CLOUDFLARE_API_TOKEN\"}"
```

It lists the accounts and zones the token reaches and tries one read per feature. `missing` names each permission to
add:

| Feature | Permission at Cloudflare |
|---|---|
| Destinations | Account · Workers Observability · Read or Edit |
| Workers | Account · Workers Scripts · Read or Edit |
| Logpush jobs | Account · Logs · Read or Edit |
| Zone Logpush jobs | Zone · Logs · Read or Edit |
| Worker metrics | Account · Account Analytics · Read |
| Zone traffic | Zone · Analytics · Read, and Zone · Zone · Read for its name |
| Search and import of Workers Logs | Account · Workers Observability · Read |
| Tail Worker | Account · Workers Scripts · Edit |
| Backlog of queues | Account · Queues · Read |
| Trace settings of a zone | Zone · Zone Observability · Read or Edit |

Ket never tests a write by writing, so an Edit permission shows as unknown (`null`) when its read works. User tokens
and account-owned tokens both work; pass `account_id` for an account-owned token that cannot list its account. The
Global API Key is refused, because it cannot be limited.

The whole check takes at most 30 seconds (`KET_CLOUDFLARE_TOKEN_CHECK_TIMEOUT_MS`). Reads that got no answer show as
`null` and are listed in `not_checked` with the reason: run it again when Cloudflare is slow. One connection uses up to
20 accounts (`KET_CLOUDFLARE_MAX_ACCOUNTS`).

Ket checks the token every 5 minutes. Three failures in a row mark the connection failing, and it shows as degraded
in the 7 days before the token expires (`KET_CLOUDFLARE_TOKEN_WARN_DAYS`) or while Cloudflare cannot deliver a Logpush
job. To replace the token, call `cloudflare.connect` with the connection's `id`: the
new token must reach the same accounts.

## Let Ket set it up

With a connection whose token has the Edit permissions of Workers Observability and Workers Scripts, three calls
replace the pasting and the first deploy. `cloudflare` is the connection's name.

1. Make the destinations. Ket creates them at Cloudflare with their keys, all or none:

   ```sh
   curl -X POST "https://ket.example.com/api/v1/environments/$ENV_ID/cloudflare/destinations" \
     -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
     -d '{"integration": "cloudflare"}'
   ```

2. Look at your Workers, and where their traces and logs go now:

   ```sh
   curl "https://ket.example.com/api/v1/orgs/$ORG_ID/integrations/cloudflare/cloudflare/workers" \
     -H "Authorization: Bearer $KET_PAT"
   ```

3. Turn the export on. `dry_run` only shows the change:

   ```sh
   curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/integrations/cloudflare/cloudflare/workers/enable" \
     -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
     -d '{"scripts": ["shop-api"], "head_sampling_rate": 0.5, "dry_run": true}'
   ```

Destinations of other services stay in place, and so does every other setting of the Worker. A signal that was off is
turned on without storing it at Cloudflare (`persist: false`). `cloudflare_workers.disable` puts back what was there
before.

### Commit the config

`wrangler deploy` writes the `observability` block of the Worker's config file over these settings, and turns
observability off when the file has none. So copy the result's `wrangler_toml` or `wrangler_jsonc` into the Worker's
repository; `diff_toml` and `diff_jsonc` show the lines that change. `propagation_policy` can only be set through the
API: Wrangler documents no option for it.

Ket looks at the Workers it turned on every 5 minutes. When a deploy dropped the export, the connection shows as
degraded, `cloudflare_workers.list` shows the Worker as `removed` with the lines to put back, and
`cloudflare_workers.enable` turns it on again until they are committed.

### Destinations that exist already

`cloudflare_destinations.list` with `integration` also lists what sends to this Ket at Cloudflare without being
managed by it (`unmanaged`): one you pasted, or one Ket lost with an older backup. `cloudflare_destinations.adopt`
takes it over by name: Ket replaces its headers with a key of its own and sets its URL, and your Workers keep working.
A pasted destination of the environment keeps its row, settings and counters. A destination that sends to another
service is never taken over.

### Remove it again

`cloudflare.remove` takes everything back that Ket made with a connection: the Workers get their earlier settings, and
the destinations are deleted at Cloudflare and in Ket. What fails is listed with the reason, and you can call it again.
Do this before you delete the connection, because Ket cannot clean up without its token.

```sh
curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/cloudflare/connections/cloudflare/remove" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" -d '{}'
```

`cloudflare.status` lists what there is to remove. Every change at Cloudflare is in the audit log with Cloudflare's
request id.

## Workers Logs at Cloudflare

A Worker with `persist = true` keeps its logs at Cloudflare for up to 7 days. With a connection they are a source of the
Logs page, of boards and of `obs.query`: Ket asks Cloudflare when you search and merges the answer with its own logs,
without storing it. Choose the sources with the picker on the page.

To store the last days in Ket, for example on the day you connect, start an import. `from` can be at most 7 days back:

```sh
curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/integrations/cloudflare/backfill" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"from": "2027-01-25T00:00:00Z", "to": "2027-02-01T00:00:00Z", "signals": ["logs"]}'
```

End it (`to`) at the time the export to Ket began, or lines that arrived both ways are stored twice. Imported lines have
the source `import:cloudflare`.

## Delivery health

`delivery.state` of a destination:

| State | Meaning |
|---|---|
| `ok` | Data arrives. |
| `waiting` | Nothing arrived yet. After 24 hours (`KET_CLOUDFLARE_FIRST_DELIVERY_H`) `checklist` says what to check. |
| `silent` | Nothing for `silence_after_s` seconds, 1800 by default (`KET_CLOUDFLARE_SILENCE_AFTER_S`). Raise it for a Worker with little traffic, or set 0 for never. |
| `export_removed` | A deploy took it out of a Worker Ket had turned on. |
| `failing` | Cloudflare's last delivery failed, or the destination was deleted, turned off or changed there. |

`delivery.reason` says why and what to do. Cloudflare's side (`cloudflare`: last delivery, last error, the Workers that
name it) needs a connection and is read every 5 minutes. To be told, use the alert metric
[`cloudflare.delivery`](../admin/alerts.md#cloudflare-delivery). Logpush jobs have the same `delivery` and their own
`silence_after_s`.

## Worker metrics

Ket reads requests by status, errors, subrequests, CPU time and wall time of the Workers you track from Cloudflare's
analytics. Every tracked Worker is a monitor on the Nodes page (`cf.<script>`), next to your machines, with its
metrics in charts, boards, alerts and Grafana. This needs the connection above; the Worker itself needs no change.

```sh
curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/integrations/cloudflare/cloudflare/workers" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"script": "shop-api"}'
```

`cloudflare_workers.track` takes:

| Input | Default | |
|---|---|---|
| `account_id` | the connection's only account | needed when it uses several |
| `env_id` | the connection's `env_id` | the environment that gets the metrics |
| `error_ratio` | 0.05 | above this share of failed requests in 15 minutes the monitor is degraded |
| `backfill_days` | 7 | history to read, up to 31 days; 0 reads none |

Track it again to change `env_id` or `error_ratio`. `cloudflare_workers.untrack` stops reading and keeps what is
stored.

- **How fresh**: Ket reads every 5 minutes and leaves out the last 2, which Cloudflare still fills. Each read goes
  back 10 minutes further and replaces the minutes Cloudflare corrected.
- **History**: `cloudflare_metrics.backfill` reads up to 31 days again, a day at a time, into the hourly and daily
  charts. After Ket was down it reads the last 24 hours by itself (`KET_CLOUDFLARE_METRICS_CATCHUP_H`).
- **Progress**: `cloudflare_metrics.streams` shows each Worker with its state and the time up to which its metrics are
  stored, the reads with their last error, and a backfill in progress.

[Platform monitors](../hosting/krm/platform-monitors.md#cloudflare-workers) lists the metrics, their labels and the
monitor states. [Alerts](../admin/alerts.md#cloudflare-metrics) has the rules that ship with it: Worker errors over 2 %
and more than 10 exceptions a minute, both off until you enable them.

### Zones

End-user requests of a zone per status class are off by default. List the zone ids in `traffic_zones` of the
connection (`integrations.update`); each zone costs one query per read. When a Logpush job sends the zone's firewall
events to Ket, they become the metric `cloudflare.security.events`.

### Deploys

Ket lists the deployments of a tracked Worker when it changed, at the latest `KET_CLOUDFLARE_SCRIPTS_EVERY_S` (900)
seconds after. A new one marks the charts of its environment ("Cloudflare: deployed shop-api v3f2a1b9c"), fires the
[hook](#scripts-and-hooks) `cloudflare.deployChanged`, and has Ket check that the deploy did not drop the export. An
`audit_logs_v2` job makes this happen as soon as the audit log arrives.

### Cron Triggers and queues

Ket reads the Cron Triggers of tracked Workers and checks each minute that their runs arrived, from the traces and logs it
stores. A run that did not come within its minute and 10 more (`KET_CLOUDFLARE_CRON_GRACE_S`) is missed: the Worker's
monitor turns degraded, `cloudflare_crons.list` shows the time, and the alert metric
[`cloudflare.cron`](../admin/alerts.md#cloudflare-metrics) fires.

| `status` | Meaning |
|---|---|
| `ok` | The last run came. |
| `missed` | It did not. |
| `waiting` | Ket has not received a run of this trigger yet, so it cannot tell. |
| `sampled` | Every path its runs come over is sampled, so a missing run proves nothing. Set `head_sampling_rate` at Cloudflare and `sample_ratio` of the destination to 1, or add a `workers_trace_events` job or the Tail Worker without sampling or filter. |
| `unsupported` | The expression uses `L`, `W` or `#`, or both a day of the month and a weekday. |

A tracked Worker that consumes a queue also gets its backlog and retries as metrics.

### Usage and cost

`cloudflare_usage.get` returns the requests and CPU time of an account's Workers in this month, the traces and logs its
destinations sent to Ket, and an estimate of the cost. The estimate uses Cloudflare's list prices for Workers Paid on the
day in `pricing.read_on`. It knows no contract, discount or other product, so expect your bill to differ. The same numbers are
stored every hour (`KET_CLOUDFLARE_USAGE_EVERY_S`) on the monitor `cf.account.<account id>`, for charts and alerts.

### Cloudflare's query limit

Cloudflare allows 300 analytics queries per 5 minutes and user. Ket uses at most 30 % of it: one account with up to 100
Workers takes 2 queries per read, a zone takes 1. When that is not enough, zones are read less often first, then
Workers. Two settings of the connection change this: `budget_share` (0.05 to 0.9) and `metrics_every_s` (300 to 3600).
One connection tracks up to 200 Workers (`KET_CLOUDFLARE_MAX_WORKERS`) and 50 zones
(`KET_CLOUDFLARE_MAX_TRAFFIC_ZONES`). Ket lists the account's Workers every 15 minutes
(`KET_CLOUDFLARE_SCRIPTS_EVERY_S`) to see which ones were removed.

## Scripts and hooks

`utils.cloudflare` needs `capabilities({ cloudflare: "read" })`. It lists the environment's destinations, Workers and
Logpush jobs, and finds the edge's row of a ray id. `setWorkerExport` changes a Worker at Cloudflare and needs
`cloudflare: "admin"`, which `capabilities("all")` does not give.

Three hooks fire after Ket stored what happened, once per event ([hook reference](../reference/hooks.md)):

| Hook | When |
|---|---|
| `cloudflare.workerException` | a Worker threw an uncaught exception |
| `cloudflare.deployChanged` | a tracked Worker has a new deployment |
| `cloudflare.deliveryChanged` | a destination or Logpush job went silent, fails, was dropped by a deploy, or recovered |

This script posts new exceptions with the request they broke, notes each deployment, and turns the export on again when a
deploy dropped it:

```ts
capabilities({ cloudflare: "admin", notify: ["ops"] });

cloudflare.workerException.background = async (ctx) => {
  const edge = ctx.rayId ? await utils.cloudflare.edgeLog(ctx.rayId) : null;
  await utils.notify("ops", {
    title: `${ctx.worker}: ${ctx.exception.name}`,
    text: `${ctx.exception.message}${edge ? ` (${edge.method} ${edge.path}, ${edge.status})` : ""}`,
  });
};

cloudflare.deployChanged.background = async (ctx) => {
  console.log(`${ctx.worker} runs ${ctx.deployment.versionId}: ${ctx.deployment.message ?? "no message"}`);
};

cloudflare.deliveryChanged.background = async (ctx) => {
  if (ctx.change !== "export_removed") return;
  const jobs = await utils.cloudflare.logpushJobs();
  const destinations = await utils.cloudflare.destinations();
  const signals = destinations.find((d) => d.id === ctx.id)?.signals ?? [];
  for (const w of await utils.cloudflare.workers()) {
    if (!w.tracked || (w.traces && w.logs)) continue;
    const r = await utils.cloudflare.setWorkerExport(w.name, {
      traces: signals.includes("traces") || undefined,
      logs: signals.includes("logs") || undefined,
    });
    await utils.notify("ops", {
      title: `${w.name} exports to Ket again`,
      text: `Commit this to its Wrangler config:\n${r.wranglerDiff}\n${jobs.length} Logpush jobs are not affected.`,
    });
  }
};
```

## Troubleshooting

| Symptom | Cause |
|---|---|
| The Tail Worker sends nothing | Look at its own logs at Cloudflare: it writes what Ket answered. 401 means a wrong `KET_KEY`; `cloudflare_destinations.rotate_key` makes a new one. |
| A cron run shows as missed, but ran | Its trace or log did not reach Ket. Check `delivery.state` of the Worker's destination. Runs that come over a sampled destination or job never count as missed. |
| Workers Logs find nothing | The Worker does not store them at Cloudflare. Set `persist = true` for its logs. |
| `verified_at` stays empty | Cloudflare does not reach Ket. Check that `KET_PUBLIC_URL` is an https address reachable from the internet with a public certificate. |
| 401 at Cloudflare | The key was rotated and its grace is over, or the destination was deleted in Ket. Issue a key with `cloudflare_destinations.rotate_key`. |
| 403, "takes traces only" | The endpoint belongs to the other signal. Each destination has its own URL. |
| The dialog shows "Waiting" for long | The Workers were not deployed since, or got no request. Close it, and look at the destination on the Cloudflare page later: it says what to check. |
| Verified, but no data | The Worker does not name the destination in its Wrangler config, or was not deployed since. |
| The service is `cloudflare-worker` | No item of the invocation in that request named its script, a known gap in Cloudflare's export. The spans keep their other attributes. |
| "already has a destination" | Another destination in the account has the name. Adopt it, or pass another `name`. |
| Create fails with "test request" | Cloudflare tests the endpoint before it saves a destination and could not reach Ket. Check `KET_PUBLIC_URL` and the certificate. |
| Cannot delete a destination | The connection's token no longer works. Replace it with `cloudflare.connect`, or pass `ket_only=true` and delete the destination at Cloudflare. |
| 429 | The destination is over its limit; see [Sampling and limits](#sampling-and-limits). |
| 404 from `/logpush/v1` | The job's dataset and its URL differ, or Ket does not take the dataset. `cloudflare_logpush.guide` shows the right destination. |
| 413 from `/logpush/v1` | The file is over a [limit](#limits-of-an-upload). The message names the job setting to lower. |
| `rejected` grows on a job | The job sends CSV or a custom template, or lacks a required field. `last_error` counts the reasons. |
| No edge requests, but `sampled` grows | They are neither errors nor blocks and have no kept trace. Set `edge_mode` to `all` to store them. |
| A tracked Worker has no monitor | Ket has not seen it yet: it had no requests and the token cannot list Workers (Workers Scripts · Read). `cloudflare_metrics.streams` shows the error of the last read. |
| Metrics stop, `paused_until` is set | Cloudflare's query limit was reached, by Ket or by another tool with a token of the same user. Ket goes on after 5 minutes; a smaller `budget_share` leaves more for others. |
| `throttled` is true | The reads need more than their share of the limit. Raise `budget_share`, or list fewer zones. |
| A request shows no Worker spans | The Worker's trace was sampled out, the spans arrived more than `KET_CLOUDFLARE_JOIN_WINDOW_S` (120) seconds apart from the request, or the request has no ray id: the header counts only from Cloudflare's addresses. |

`last_error` on the destination or job holds the last refusal.
