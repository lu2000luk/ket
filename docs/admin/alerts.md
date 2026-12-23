<!-- ket: aliases=guides/alerts.md -->
# Alerts

Ket watches its own health and your apps' numbers every minute and notifies the chat apps and incident tools you
installed as [integrations](integrations/README.md). Two kinds of rules feed one incident list:

- **Ops alert rules** (this guide): a metric over a window (`script.error_rate > 5 % over 5 min`), or an event
  (`export.failed`).
- **Crash alert rules** (`/settings/crash-alerts`): new and regressed issues, frequency, users. Their actions can be
  inline (Discord URL, email recipients, ...) or `{"integration": "<name>"}` to send through an install.

Pages: `/alerts` in an environment (its rules plus the project rules it inherits, its incidents, its settings) and
`/admin/alerts` for instance admins (the org-level rules: node, jobs and app database health).

## Rules

A threshold rule reads one metric, aggregates it over `window_s` (60 s .. 1 day) and compares it with a threshold.
`alert_rules.metrics` lists the catalog:

| Metric | Where it comes from | Level |
|---|---|---|
| `script.duration`, `script.errors`, `script.error_rate`, `script.timeouts`, `script.circuit_open` | script invocations (analytics) | env, project |
| `ai.error_rate`, `ai.latency` (`measure: ttft` for time to first token), `ai.spend` (USD) | AI requests (analytics) | env, project |
| `ingest.warnings` | ingestion warnings (analytics) | env, project |
| `ingest.wal_fill`, `ingest.flush_lag`, `disk.free_ratio`, `health.unready`, `analytics.errors`, `scripts.restarts`, `vm.memory` | every node's metrics, sampled every 15 s | org |
| `jobs.backlog`, `jobs.oldest_age` | the job queues | org |
| `appdb.size` | the app database | org |
| `integration.failing` | integration health checks | any |
| `import.cap.failed_ratio` | share of failed [Cap](integrations/cap.md) challenges | env |
| `import.value` | any imported metric, named by the filter `metric` (`cap.challenges`, `uptime.up`, `uptime.ping`, ...) | env |
| `cloudflare.delivery` | Cloudflare destinations that stopped delivering | env, project, org |
| `krm.metric`, `krm.check` | KRM series (`krm_samples`, rollups past raw retention) | env, project, org |
| `krm.offline`, `krm.buffer`, `krm.config` | KRM monitor state | env, project, org |

Analytics metrics work the same on ClickHouse, DuckDB and Doris. Filters take a value, a list, or a `*` glob
(`script: "checkout-*"`); `group_by` opens one incident per group (`script`, `provider`, `queue`, `node`, ...).
A project rule watches every environment of the project and opens one incident per environment.

`import.*` rules read the numbers integrations import by the hour or day: a window reaches back to the start of the
hour (or day) it begins in. They group and filter by `integration`, `site_key`, `country` and `monitor`.

### Resource monitor (KRM) metrics

For machines measured by [KRM](../hosting/krm/README.md):

- `krm.metric` watches any metric a monitor sends: filter `metric` (required, one name) and aggregate `avg`,
  `min`, `max`, `p95`, `last`, `sum`, `increase` or `rate` (counters, per second) over the window. Example: disk
  above 90 %: `{metric: "krm.metric", filters: {metric: "system.filesystem.utilization"}, aggregation: "max",
  op: ">", threshold: 0.9, group_by: ["monitor", "mountpoint"]}`.
- `krm.offline` counts monitors that stopped reporting; `krm.config` counts monitors whose agent rejected the
  pushed config version.
- `krm.check` counts the health checks that are down (`ratio`: their share), from `krm.check.up`.
- `krm.buffer` reads the agent's offline buffer: `measure` `dropping` (1 while batches drop, the default),
  `oldest_age_s` or `bytes`.

Every KRM metric takes `monitor` (a name glob) and `profile` (a profile name glob) as filters, and any label as a
filter or `group_by` key (series labels such as `mountpoint`, `state` or `check` for `krm.metric` and `krm.check`,
the monitor's labels for the others). Disabled and pending monitors never count.

One outage pages once: `no_data` of a `krm.metric` rule defaults to `alert` (the metric stopped on a monitor that
still reports), but while the monitor is offline its groups keep their state and `krm.offline` pages instead.
`krm.check` and `krm.buffer` only read monitors that still report, for the same reason.

The rule editor lists the metric names your monitors sent and, for the chosen metric, its label keys and values
(`alert_rules.metrics` with `krm: true` or `krm_metric`). Seven KRM rules ship disabled and without routes: monitor
offline for 2 minutes, node disk above 90 %, memory above 95 %, CPU steal above 20 %, TLS certificate expiring in
under 14 days, buffer dropping and watched process down (the
[process watches](../hosting/krm/collectors.md#watch-a-process) with `alert_if_absent`).

### Import metrics

| Metric | Scope | Value | Filters and `group_by` |
|---|---|---|---|
| `import.lag` | any | seconds since the last complete poll of each enabled Umami, Matomo or Plausible import; compare it with a few times the poll interval (`> 600` for a 60 s import) | `kind`, `name` |

### Railway metrics

On Railway ([Running Ket on Railway](../hosting/railway.md)) the services and replicas are KRM monitors, so
`krm.metric` and `krm.offline` watch their series ([platform monitors](../hosting/krm/platform-monitors.md)). Four metrics read
what only Railway knows:

| Metric | Scope | Value | Filters and `group_by` |
|---|---|---|---|
| `railway.deploy` | env | tracked services whose latest deployment is `FAILED` or `CRASHED` (filter `status` for other statuses) | `service`, `status` |
| `railway.cluster` | env | running replicas of Ket's service that are not in the cluster; use with `for_s: 120` | `replica`, `region` |
| `railway.budget` | any | Railway connections whose API budget is stretching the poller's streams; use with `for_s: 900` | `name` |
| `railway.cost` | env | Railway's estimated cost of the month (aggregation `last` or `max`) | `service`, or `connection` and `project` |

`railway.cost` by `service` reads the newest `railway.cost.estimated` point of each tracked service; filtered or
grouped by `connection` or `project` it reads each Railway project's month estimate from the usage stream
(the larger one per group). Example: `{metric: "railway.cost", op: ">", threshold: 50, group_by: ["project"]}`.
`service` matches the Railway service name (`*` globs). `railway.deploy`, `railway.cluster` and `railway.budget`
read a group without rows as 0.

The event `railway.deploy_failed` fires on each failed or crashed deployment of a tracked service and resolves on
`railway.deploy_succeeded`, for a rule that pages per deploy instead of per service state.

Five Railway rules ship disabled and without routes: Railway replica not clustered (2 minutes), Railway deploy
failed, Railway volume almost full (above 85 %), Railway memory near the limit (above 90 % for 10 minutes) and
Railway API budget throttled (15 minutes).

### Cloudflare delivery

`cloudflare.delivery` counts the [Cloudflare destinations and Logpush jobs](../guides/cloudflare.md#delivery-health) that are silent,
that Cloudflare reports an error or a change for, or that a deploy took out of a Worker. Filter or group by `name`,
`signal` (`traces`, `logs`, or a job's dataset), `kind` (`destination`, `logpush_job`) and `state` (`silent`, `failing`, `export_removed`; `waiting` and
`ok` count only when you filter for them). Example, one incident per destination:

```json
{ "metric": "cloudflare.delivery", "op": ">", "threshold": 0, "group_by": ["name"] }
```

The rule "Cloudflare delivery silent or failing" ships disabled and without routes. How long is silent is a setting of
each destination (`silence_after_s`), not of the rule.

### Cloudflare metrics

Tracked [Cloudflare Workers](../guides/cloudflare.md#worker-metrics) are KRM monitors, so `krm.metric` watches any of
their series, for example CPU time p99 above 40 ms: `{metric: "krm.metric", filters: {metric:
"cloudflare.worker.cpu_time", quantile: "0.99"}, aggregation: "max", op: ">", threshold: 40000, group_by:
["cloudflare.script"]}`. Four more metrics:

| Metric | Value | Filters and `group_by` |
|---|---|---|
| `cloudflare.error_ratio` | failed requests over all requests (0 to 1) of tracked Workers | `script`, `monitor` |
| `cloudflare.exceptions` | uncaught exceptions per minute, from the traces, logs, Logpush batches or Tail Worker events Ket received | `script` |
| `cloudflare.security` | firewall events per minute, from a `firewall_events` Logpush job | `action`, `source`, `zone` |
| `cloudflare.cron` | [Cron Triggers](../guides/cloudflare.md#cron-triggers-and-queues) of tracked Workers whose last run did not come, whatever the window | `script`, `cron` |

`cloudflare.exceptions` and `cloudflare.security` take the aggregation `count` for the total of the window, need no
tracked Worker, and read a group without rows as 0. A Worker that reports the same exception on several ways counts it
once. `cloudflare.error_ratio` is a few minutes behind: use a `window_s` of 600 or more. Logpush
batches also arrive minutes after their events: for `cloudflare.security`, and for the exceptions of Workers that only
send Logpush, use a `window_s` of 900 or more.

Three Cloudflare rules ship disabled and without routes: Cloudflare Worker errors (above 2 % for 10 minutes),
Cloudflare Worker exceptions (more than 10 per minute over 15 minutes) and Cloudflare cron run missed.

### Event rules, defaults and preview

Event rules (`kind: "event"`) fire on each event of their type: `export.failed`, `connector.failing`,
`git_remote.failing`, `git_source.failing`, `git_source.write_failed`, `integration.failing`, `dsr.failed`,
`dsr.overdue` (7 days before a deadline and at it), `dsr.form_flood`, `script.quarantined`, `script.canary_rolled_back`,
`flag.rollout_halted`, `flag.scheduled_change_failed`, `experiment.guardrail_breached`, `policy.halted`,
`ai.budget.threshold`. The ones with a recovery event (`export.succeeded`, `connector.recovered`, ...) resolve on it.

Each new org gets default rules at org level (WAL filling, analytics inserts failing, job backlog, script runtime
restarts, disk low, node not ready, script and AI error rates, integration failing). They have no routes: they show
incidents on `/admin/alerts` and notify only once you set default routes.

Before saving, **Preview** (`alert_rules.test`) evaluates the rule now and for the last 12 windows, and shows the
state each group would be in.

### States

`pending` while the condition holds for less than `for_s`, then `firing`. A firing incident resolves after
`resolve_after` clean evaluations (default 2). A window without data follows `no_data`: `keep` the state, count as
`ok`, or `alert`. A rule that fires again within 5 minutes of resolving reopens the same incident. More than 4
transitions in an hour mark the incident **flapping**: it notifies once, then again only when it has been stable
for 30 minutes.

## Routes and quiet hours

A rule's `routes` name integrations with `notification_channel`; with none, the scope's **default routes**
(`alert_settings`: env, then project, then org) get it. A route has `min_severity` (default `warning`),
`notify_resolved` (default: only channels that resolve natively, such as PagerDuty, Grafana IRM and Alertmanager)
and optional own quiet hours.

Quiet hours are `{from: "22:00", to: "07:00", tz, days, mode, except_severity}`. `suppress` records the notification
as suppressed and sends nothing; `defer` sends one summary per route when the window ends. Severities in
`except_severity` (default `critical`) always go out.

`repeat_interval_s` (default 4 h, 0 never) re-notifies a firing incident nobody acknowledged. Acknowledging stops
repeats; resolve notices still go out. `alert_rules.mute` silences a rule for some minutes.

A channel answering HTTP 429 is retried after its `Retry-After`; the incident's notifications list shows every
delivery with its status and last error. **Send test** on an incident sends one test message through its routes.

## Incidents of other tools

Integrations that receive alerts ([Grafana](integrations/grafana.md), [Alertmanager](integrations/alertmanager.md),
[Uptime Kuma](integrations/uptime-kuma.md), [Cap](integrations/cap.md)) open and resolve incidents in the same list.
They need no rule. They notify your Ket channels only when the integration's `forward` setting is on, through the
default routes. A test alert opens no incident.

## From scripts

`utils.notify(integration, {title, text, severity?, url?, dedupKey?})` sends through an install visible in the
script's environment, from background and durable hooks (not from a request's sync hooks). The script must
declare it (`"*"` allows every install, `capabilities("all")` too):

```ts
capabilities({ notify: ["ops-ntfy"] });
await utils.notify("ops-ntfy", { title: "Import done", text: "42 rows", severity: "info" });
```

It resolves to `{ok: true}` or `{ok: false, error}`. The same send is the Op `integrations.notify`.

## API

`alert_rules.{metrics,list,get,create,update,delete,mute,test}`, `alert_incidents.{list,get,ack,resolve,notify_test}`
and `alert_settings.{get,update}` (`alerts:read` / `alerts:write`; org-level rules need `instance:admin`). All are
REST (`/api/v1/orgs/:org_id/alert-rules...`), MCP tools and agent tools.
