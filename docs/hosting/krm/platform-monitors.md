<!-- ket: aliases=guides/krm/platform-monitors.md -->
# Platform monitors (Railway, Cloudflare)

A platform monitor is a KRM monitor without an agent: the platform measures the machine and Ket reads the numbers
from its API. Two platforms have them: Railway ([Running Ket on Railway](../railway.md)) and
[Cloudflare Workers](#cloudflare-workers), at the end of this page. Platform monitors live on the Nodes page next to agent monitors, use the same tables, retention, rollups, alerts, queries,
live boards and Grafana dashboards, and have no token, no agent API and no config editor: their settings are the
tracked service's (`railway_services.update`) or Worker's (`cloudflare_workers.track`).

## Monitors

| Monitor | Name | Holds |
|---|---|---|
| Service | `rw.<service>` (one per tracked service, permanent) | the replicas' sum (CPU, memory, network) or max (ephemeral disk), HTTP metrics, volumes and backups, usage and cost |
| Replica | `rw.<service>.<first 8 of the replica id>` | the replica's own series |
| Ket's replicas | `ket@<hostname>`, the node's self-monitor | the replica's Railway series, KRM agent series when enabled, and the node's own report |

Platform monitors carry `platform` (`railway`), `platform_ref` (project, environment, service, deployment and
replica ids, region and names) and `group_key` (`railway:<service id>`); `krm_monitors.list` filters by
`platform` and `group_key`. Ket's replicas are matched by `RAILWAY_REPLICA_ID`, else by region, deployment and the
nearest start time, so the poller's replica monitor and `krm_self.enable` end up as one monitor.

### States

A monitor without an agent takes its state from Railway's instance status:

| Railway | Monitor |
|---|---|
| `RUNNING` | `online` |
| `INITIALIZING`, `RESTARTING` | `pending` |
| `CRASHED`, `UNRESPONSIVE` | `degraded` |
| `EXITED`, `STOPPED` | `offline` |
| `REMOVING`, `REMOVED`, or absent from the latest deployment for 10 minutes | `retired` |

A monitor with an agent keeps the agent's state and shows Railway's beside it. Every deploy creates new replica ids,
so replica monitors are short-lived: retired monitors are hidden by the Nodes page's default filter (**Retired** in
the state filter shows them), do not count toward the monitor cap, and are deleted after 30 days. Their series stay
queryable through the `railway.replica_id` label until their own retention. `krm.statusChanged` fires for platform
monitors too.

## Metrics

| Railway measurement | Ket metric | Unit |
|---|---|---|
| `CPU_USAGE` | `container.cpu.usage` | `{cpu}` |
| `CPU_LIMIT` | `railway.cpu.limit` | `{cpu}` |
| `MEMORY_USAGE_GB` | `container.memory.usage` | `By` |
| `MEMORY_LIMIT_GB` | `railway.memory.limit` | `By` |
| usage ÷ limit | `railway.memory.utilization` | ratio |
| `NETWORK_RX_GB`, `NETWORK_TX_GB` | `container.network.io` (`network.io.direction` `receive` / `transmit`, counter) | `By` |
| `EPHEMERAL_DISK_USAGE_GB` | `container.filesystem.usage` | `By` |
| volume `DISK_USAGE_GB`, size | `railway.volume.usage`, `railway.volume.size`, `railway.volume.utilization` (label `railway.volume`) | `By`, ratio |
| `BACKUP_USAGE_GB` | `railway.backup.usage` | `By` |
| HTTP requests by status | `railway.http.requests` (`http.response.status_code`, counter) | `{request}` |
| HTTP duration | `railway.http.duration` (`quantile` `0.5`, `0.9`, `0.95`, `0.99`) | `ms` |
| usage this month and the month estimate | `railway.usage` (`railway.measurement`), `railway.usage.estimated` | the measurement's unit |
| cost this month and the month estimate | `railway.cost.current`, `railway.cost.estimated` | `USD` |
| edge-only 5xx | `railway.http.errors_edge_only` | `{request}` |

Every series carries `railway.project`, `railway.environment`, `railway.service`, `railway.service_id` and
`railway.region`; replica series also `railway.replica_id` and `railway.deployment_id`. Project totals of usage and
cost sit on the service monitor of Ket's service (else the first tracked one) with `railway.scope = project`. The
metric catalog (`krm_metrics.catalog`) lists them under the collector `railway`.

In PromQL a Railway series answers as `job="railway"`, `instance="<monitor>"`, with labels such as
`railway_service` and `railway_replica_id`. The query builder's "Node metrics" preset, `utils.metrics`,
the `krm_metric` insight source and the generated Grafana dashboards read them like any KRM series.

## Nodes page

With Railway monitors in the list, rows group under **Machines** and **Railway**. Each service is a sum row (name,
replica count, CPU and memory as summed usage over summed limit) followed by its replicas, Ket's first, with Region,
Erlang node, Roles, Cluster (clustered, joining, not clustered with the connect error) and Instance (Railway's
status). A replica that runs but that no Ket node answers for shows with no Erlang node until it joins.

## Alerts

`krm.metric` and `krm.offline` work on platform monitors unchanged, for example memory of any replica above 90 %
of its limit: `{metric: "krm.metric", filters: {metric: "railway.memory.utilization"}, aggregation: "avg",
op: ">", threshold: 0.9, for_s: 600, group_by: ["monitor"]}`. The Railway-only metrics are in the
[alerts guide](../../admin/alerts.md#railway-metrics).

## Cloudflare Workers

Every Worker tracked with `cloudflare_workers.track` is a monitor named `cf.<script>`, every zone in the connection's
`traffic_zones` one named `cf.zone.<zone>`, and every account with a tracked Worker one named `cf.account.<id>` for its
usage. They carry `platform` `cloudflare`, `platform_ref` (`kind`, `account_id`,
and `script_name` or `zone_id` and `zone`) and `group_key` `cloudflare:<account id>`. Setup, history and limits:
[Cloudflare Workers](../../guides/cloudflare.md#worker-metrics).

| State | When |
|---|---|
| `online` | the Worker exists or has requests |
| `degraded` | more than its `error_ratio` (5 % by default) of the requests in the last 15 minutes failed, or the last run of a Cron Trigger is missing |
| `retired` | gone from the account's list of Workers for 24 hours, untracked, or its connection is off or deleted |

A Worker is never `offline`: one without traffic is not down. Retired monitors are deleted after 30 days
(`KET_CLOUDFLARE_RETIRED_KEEP_DAYS`).

| Ket metric | Unit | Labels besides the account and the Worker or zone |
|---|---|---|
| `cloudflare.worker.requests` (counter) | `{request}` | `cloudflare.status`: `success`, `clientDisconnected`, `scriptThrewException`, `exceededResources`, `internalError` |
| `cloudflare.worker.errors` (counter) | `{request}` | |
| `cloudflare.worker.subrequests` (counter) | `{request}` | |
| `cloudflare.worker.cpu_time` | `us` | `quantile`: `0.5`, `0.99` |
| `cloudflare.worker.wall_time` | `us` | `quantile`: `0.5`, `0.99` |
| `cloudflare.zone.requests` (counter) | `{request}` | `http.response.status_class`: `2xx` to `5xx` |
| `cloudflare.security.events` (counter) | `{event}` | `cloudflare.action`, `cloudflare.source` |
| `cloudflare.queue.backlog` | `{message}` | `cloudflare.queue`: messages waiting, on the Worker that consumes the queue |
| `cloudflare.queue.retries` | `{retry}` | `cloudflare.queue`: retries per message handled |
| `cloudflare.usage.requests` | `{request}` | the account's total of the month |
| `cloudflare.usage.cpu_time` | `ms` | the same for CPU time |
| `cloudflare.usage.observability_bytes` | `By` | traces and logs its destinations sent this month |
| `cloudflare.usage.cost_estimate` | `USD` | an estimate from list prices |

Worker series carry `cloudflare.account` and `cloudflare.script`, zone series `cloudflare.account` and
`cloudflare.zone`. There is one point per minute, an hour per point in history that was backfilled. The metric catalog
lists them under the collector `cloudflare`.

In PromQL they answer as `job="cloudflare"`, `instance="<monitor>"`: `sum by (cloudflare_script)
(rate(cloudflare_worker_requests_total{job="cloudflare"}[5m]))`. The dashboard template "Cloudflare worker" shows one
Worker with its logs and traces, and the generated Grafana dashboards add "Cloudflare: workers" and "Cloudflare:
worker". Alerts: [Cloudflare metrics](../../admin/alerts.md#cloudflare-metrics).
