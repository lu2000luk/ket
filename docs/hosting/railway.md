<!-- ket: aliases=guides/self-hosting/railway.md -->
# Running Ket on Railway

Ket knows when it runs on [Railway](https://railway.com). It reads Railway's variables at boot, adapts its
listener, clustering and tracing to the platform, and, once you give it a Railway token, it stores Railway's
service and replica metrics next to its own, enriches request traces with Railway's edge data, and changes its own
replica count and regions from Instance settings → Railway.

Everything here is optional: Ket runs on Railway like on any Docker host. The integration only adds what the
platform already knows.

## Deploying Ket on Railway

A production install is four services in one Railway project and environment:

| Service | Source | Storage | Networking |
|---|---|---|---|
| Ket | the Ket image (`ghcr.io/<owner>/ket:<version>`) | no volume (see [Volumes and replicas](#volumes-and-replicas)) | public domain on the service port; private `ket.railway.internal` |
| Postgres | Railway's Postgres service | its volume | private only |
| ClickHouse | `clickhouse/clickhouse-server` at the version Ket is tested with | volume at `/var/lib/clickhouse` | private only |
| Object storage | a Railway Bucket or any S3-compatible bucket | | |

Variables of the Ket service (`${{...}}` are Railway reference variables):

| Variable | Value |
|---|---|
| `KET_PUBLIC_URL` | `https://${{RAILWAY_PUBLIC_DOMAIN}}` or your custom domain |
| `KET_SECRET_KEY_BASE` | 64 random characters; it also derives the cluster cookie |
| `KET_ENCRYPTION_KEYS` | the vault keyring (`k1:<base64 key>`) |
| `KET_APP_DB_URL` | `${{Postgres.DATABASE_URL}}` |
| `KET_ANALYTICS_DB` | `clickhouse` |
| `KET_CH_URL` | `http://${{ClickHouse.RAILWAY_PRIVATE_DOMAIN}}:8123/ket` |
| `KET_CH_USER`, `KET_CH_PASSWORD` | the ClickHouse service's user and password |
| `KET_STORAGE_URL` | the bucket's `s3://` URL |
| `RAILWAY_DEPLOYMENT_DRAINING_SECONDS` | `30` (Ket drains its WAL and batchers on SIGTERM) |
| `KET_RAILWAY_TOKEN` | optional: a Railway token, stored as the connection on first boot ([Connecting](#connecting-ket-to-railway)) |

Do not set `KET_HTTP_PORT`, `KET_CLUSTER_STRATEGY` or `KET_ERLANG_COOKIE`: Ket derives them on Railway. For a small
single-node install, Ket alone with `KET_ANALYTICS_DB=duckdb`, `KET_APP_DB_URL=file:/var/lib/ket/app.db` and a
volume at `/var/lib/ket` works too, but it cannot scale past one replica.

Set the service's healthcheck path to `/_health/ready`. Railway can only reach the service port, so on Railway the
public listener also answers `/_health/live` and `/_health/ready` (status only; the admin port keeps the detailed
answers). Healthchecks run at deploy time only.

### What Ket adapts at boot

Railway is detected when `RAILWAY_ENVIRONMENT_ID` and `RAILWAY_SERVICE_ID` are set and `KET_RAILWAY` is not `off`.
Each adaptation is logged once and listed on the Railway page:

- `PORT` becomes the public listener's port when `KET_HTTP_PORT` is unset; the listener binds `::` so IPv6-only
  private networks reach it.
- The `railway` trusted-proxy preset is on ([edge headers](reverse-proxy.md#railway)).
- `KET_CLUSTER_STRATEGY` unset becomes `railway` when the backends allow several nodes, else `none` with the
  reason shown ([Clustering](#clustering)).
- With Railway tracing on and `KET_TELEMETRY_OTLP_ENDPOINT` unset, Ket's own traces go to Railway's OTLP receiver.

`KET_RAILWAY=off` turns detection and every adaptation off. `railway.status` (and the Railway page) shows the
detection, the adaptations, the cluster strategy and the connection.

## Connecting Ket to Railway

Detection needs no token. Metrics, edge logs, deploy events and scaling read Railway's API, which needs one.

When Ket runs on Railway without a connection, instance admins see a **Running on Railway** banner on the
environment overview and on Instance settings → Railway. **Connect** opens the flow:

1. **Pick a token kind.** Ket accepts every kind and tells you which one it got:

   | Kind | Reaches | Use it for |
   |---|---|---|
   | Project token (recommended) | one environment of one project | Ket's own service and the other services of its environment, scaling |
   | Workspace token | every project of one workspace | services in other environments or projects |
   | Account token | every workspace of the user | the same, across workspaces |

   Create a project token in the project's settings → Tokens, for the environment Ket runs in. A workspace or
   account token reaches much more than Ket needs; use one only for cross-project views.
2. **Check.** `railway.token_check` tries the token and lists what it can do (metrics, HTTP logs, traces,
   deployments, scale, usage), with its rate limit. A project token for another project or environment, or a
   bearer token that cannot see this project, is refused.
3. **Pick the environment** that receives Ket's metrics and edge data.
4. **Connect** (`railway.connect`) stores the token in the vault, starts the poller and a 7-day backfill.
5. **Pick services.** Ket's own service is always tracked. Tick Postgres, ClickHouse or your own app to track them
   too, each mapped to a Ket environment.

The token lives only in the vault: no Op, log or `secrets:reveal` returns it, and it is never given to a model.
To rotate it, connect again with the new token (another kind is fine when it reaches the same project and
environment); tracked services are kept.

**Without the dashboard**: set `KET_RAILWAY_TOKEN` (an env var or a file in `KET_SECRETS_DIR`). The first boot
checks it and stores it as the instance connection; later boots ignore it unless the connection was deleted.

**Sign in with Railway**: register an OAuth app at Railway with the redirect URL `<KET_PUBLIC_URL>/oauth/railway/callback`
and save its client id and secret on Railway → Overview (`railway_oauth.update`). The connect dialog then
offers **Sign in with Railway** instead of pasting a token; Ket refreshes the token before it expires.

Other orgs can add their own `railway` installs through Integrations to watch services of other Railway projects;
only the instance connection scales Ket and checks its cluster.

## Services and metrics

Each tracked service becomes a monitor on the Nodes page, and each replica gets its own row. Ket's replicas are the
nodes' self-monitors (`ket@<hostname>`), so one row carries Railway's metrics, KRM metrics when enabled and the
node's own report. See [Platform monitors (Railway)](krm/platform-monitors.md) for the monitor model, states and
metric names.

The poller runs every minute on a `jobs` node:

| Stream | Every | What |
|---|---|---|
| Instances | 60 s | replicas, their status and the latest deployment (deploy events when no webhook is registered) |
| Ket service metrics | 60 s (30 s samples) | CPU, memory, network, ephemeral disk per replica |
| Other service metrics | 60 s | the same for the other tracked services |
| Volumes | 5 min | volume usage, size and utilization, backups |
| HTTP metrics | 5 min | requests by status and duration quantiles of services with a public domain |
| Usage | 1 h | usage and estimated cost |
| Edge sync | 60 s | Railway HTTP logs for request traces ([Edge data](#edge-data-and-tracing)) |
| Logs | 60 s | deploy and build logs, only for services where you turned them on |

`railway_metrics.streams` shows each stream's interval, watermark and throttling; `railway_metrics.backfill`
reads up to 30 days back (Railway's retention) in 6-hour chunks into the rollups.

Railway series are KRM series: they land in the same tables, retention and rollups on ClickHouse, DuckDB and Doris,
and work in `krm_metrics.query`, insights, the query builder, `utils.metrics`, PromQL (`job="railway"`) and the
generated Grafana dashboards ("Railway: services" and "Railway: service"). The dashboard template "Railway service"
builds a board for one service.

### Rate budget

Railway limits API calls per token per hour (Free 100, Hobby 1 000, Pro 10 000). Background streams use at most
the install's `budget_share` of the hourly limit (default 50 %, 10–90 %); the rest stays free for request details,
scaling and the connect flow. When the hour's projected use exceeds the share, streams stretch from the lowest
priority up (up to 16× their interval) and the Railway page shows **throttled**; a 429 pauses every stream of the
token until `Retry-After`. With the defaults, one environment and five tracked services use about 375 calls an
hour. On Free, set the streams to 5 minutes.

### Deploy events, usage and logs

- **Deploys.** `railway_events.register` registers a project webhook with Railway that authenticates with a secret
  header (Railway does not sign webhooks). Without it, the instances stream sees deploys within a minute. Each
  deployment status becomes a deploy annotation on charts, the webhook events `railway.deploy_changed`,
  `railway.deploy_failed` and `railway.deploy_succeeded`, and the hook `railway.deployChanged`.
  `railway_deployments.list` reads the history live from Railway.
- **Usage and cost.** `railway_usage.get` shows each project's usage this month, the estimated month total and the
  cost per tracked service, priced at Railway's list prices (plan credits and discounts are not applied). The same
  numbers are the series `railway.usage`, `railway.cost.current` and `railway.cost.estimated`.
- **Logs.** `railway_services.update` with `logs: true` (and `build_logs: true`) imports deploy (and build) logs of
  that service into OpenTelemetry logs with `source = 'railway'`, through the environment's PII policy. Off by
  default: logs can be large.

## Edge data and tracing

Every request that reaches Ket through Railway's edge carries Railway's request id, edge region and the time it
entered the edge. Ket records them on the request trace with the replica, region and deployment that served it
([Edge on Railway](../guides/request-analysis.md#edge-on-railway)). The headers are trusted only from the edge: a service
on the project's private network cannot forge them ([reverse proxy guide](reverse-proxy.md#railway)).

With a connection, Ket also reads Railway's HTTP log of a request (`railway_edge.http_log`): the status the client
got, time at the edge and upstream, protocols, bytes and upstream errors. The edge sync mode of the install
(`railway_edge_settings.update`) decides when:

| Mode | What Ket fetches |
|---|---|
| `off` | only on demand, when you open a request |
| `kept` | every minute, the HTTP logs of the traces Ket kept |
| `errors` (default) | `kept`, plus every 5xx at the edge, so requests Ket never saw show as **edge only** |
| `all` | every HTTP log of Ket's service (sampled above `edge_all_max_per_s`, default 500/s) |

Edge-only requests are what users saw and Ket did not: 502s during a deploy, upstream connect errors, edge timeouts.
They are in `/requests` with the **Edge only** filter. HTTP logs are kept as long as the env's request traces and are
erased with the user's data.

**Railway tracing.** Turn tracing on for Ket's service in Railway and Ket adopts the edge's `traceparent`: Ket's
trace id is Railway's, the edge span is the parent of Ket's root span, and Ket imports Railway's edge spans (up to
64 per trace) into its own trace view. Ket's own traces go to Railway's receiver unless
`KET_TELEMETRY_OTLP_ENDPOINT` is set, and `railway_tracing.preset` creates an OTLP export ("railway-tracing") that
sends kept request traces, script spans and AI spans there, so Railway's trace view shows Ket's spans too.

## Clustering

Replicas of Ket's service find each other and form one cluster with no variable set:

- **Discovery.** Every 5 seconds each node resolves `RAILWAY_PRIVATE_DOMAIN` (one address per replica) and connects
  to the new addresses. Nodes that heartbeat in the app DB within 30 seconds are added too, so a partial DNS answer
  or a just-started replica does not split the cluster. A node missing from both for 3 polls is disconnected.
- **Names and ports.** `ket-entry` names each node `ket@<private address>` before the release starts (IPv6 with
  `inet6_tcp` in IPv6-only environments). Distribution listens on `KET_DIST_PORT` (9100 on Railway), epmd on 4369.
  The private network is WireGuard-encrypted, so distribution runs plain TCP by default.
- **Cookie.** `KET_ERLANG_COOKIE` when set; otherwise derived from `KET_SECRET_KEY_BASE`, the environment and the
  service, so replicas agree and other environments never do. **Rotating `KET_SECRET_KEY_BASE` changes the cookie:
  restart all replicas together** (a rolling restart splits the cluster in two for the overlap).
- **Deploys.** Railway starts the new replicas before draining the old ones; they cluster together during the
  overlap. On SIGTERM a node stops accepting, flushes its batchers and WAL, then exits within the draining time.

Clustering stays off when the app DB is a local SQLite file or the analytics backend is DuckDB (each replica would
have its own data); the Railway page says why.

**When a replica does not join**, open Railway → Cluster: each replica shows `clustered`, `joining` (first minute)
or `not_clustered` with the last connect error. **Diagnose** (`railway_cluster.diagnose`) runs the checks of
`ket doctor` on Railway (detection, strategy, private DNS, peers reachable on the distribution port and epmd, cookie
agreement, single-node backends) and shows Railway's DNS query and network flow logs of the failing replica when the
token can read them. The `railway.cluster` alert fires after 2 minutes of a running replica out of the cluster.

## Regions and region roles

Ket's replicas may run in several Railway regions and still form one cluster. The app DB lives in one region, the
**primary region** (default: the region of the replica that connected first). Roles per region
(`railway_roles.update`, Railway → Cluster) map a region to a `KET_ROLES` value; a replica with `KET_ROLES` unset
reads its roles from that map at boot, and a region not in the map runs `all`.

Replicas far from the database pay a round trip on every `jobs` and `query` call. The **edge preset** maps every
region but the primary one to `edge,api,ai,scripts`: ingest, the app API, the AI proxy and scripts answer close to
users, while jobs and queries stay next to the database. Changes apply on the next start of each replica, or at
once with **Restart replicas now** ticked when you save. Request traces and the Nodes page show each replica's region.

## Scaling

Railway → Scale shows replicas per region, the running replicas with their cluster state, the regions and the
plan's maximum (Free 1, Trial 2, Hobby 6, Pro 42). Edit the layout with the steppers, then:

1. **Preview** (`railway_scale.preview`) lists refusals and warnings and an approximate cost change.
2. **Apply** (`railway_scale.apply`) sends the change and follows it: the new deployment, the replicas running,
   each joining the cluster. A change fails after 10 minutes with Railway's last status.
3. **Roll back** (`railway_scale.rollback`) applies the previous layout as a new change. `railway_scale.changes`
   is the history; every change is in the audit log.

Refused:

- more than one replica while the app DB is a local SQLite file, the analytics backend is DuckDB, or
  `KET_STORAGE_URL` is a `file://` URL;
- a volume on Ket's service with more than one replica (Railway does not allow it);
- more replicas than the plan allows or than 64 cluster nodes; zero replicas of Ket's own service;
- a layout fixed in config as code (`railway.json`, `railway.toml` or Infrastructure as Code), unless you tick
  **Apply over config as code** (the next deploy may undo it);
- a second change while one is in flight.

Warned (apply after confirming): sleeping enabled (a sleeping replica leaves the cluster), draining under 30 s (Ket
offers to set it in the same change), `jobs` or `query` running outside the primary region, and the WAL on
ephemeral disk.

### Volumes and replicas

Railway does not allow a volume on a service with replicas. Ket's state lives in Postgres, ClickHouse and object
storage, so the Ket service needs no volume: keep `KET_WAL_DIR` on the container's disk. The WAL is then
ephemeral: Ket flushes batchers at least every second and drains on SIGTERM, but a hard kill can lose acknowledged
events not yet flushed.

### Autoscaling

Railway scales vertically only; Ket adds horizontal rules (Railway → Autoscale, `railway_autoscale.*`), off until
enabled, at most 20 per install:

- **Metric rules** read any KRM or Railway series (for example `container.cpu.usage` averaged over the replicas)
  and scale out by `step` per region when every minute of `for_s` is above `scale_out_above`, in when below
  `scale_in_below`.
- **Schedule rules** set replicas per time window in a time zone ("4 replicas 08:00–20:00 Europe/Rome, else 2").

Every rule keeps `min` ≥ 1 and `max` per region, waits `cooldown_s` (at least 5 minutes) between actions, never
acts while a change is in flight, and goes through the same preflight as a manual change. Each action is a scale
change in the history and an audit row. **Dry run** (`railway_autoscale.evaluate`) replays a rule over the last
hour and sends nothing.

### Other services

Tracked services are read-only by default. With `allow_writes` on a service (`railway_services.update`, needs
`integrations:admin`), Scale, autoscale, recommended settings and limits also work on it, for example your own app.
The checks that only concern Ket's nodes (backends, WAL, cluster) are skipped for other services.

## Recommended settings and limits

`railway_settings.check` (Railway → Overview) compares Ket's service with the recommended values and
`railway_settings.apply_recommended` applies the ones you pick in one update:

| Setting | Recommended |
|---|---|
| Healthcheck path | `/_health/ready` |
| Draining seconds | ≥ 30 |
| Overlap seconds | ≥ 20 |
| Restart policy | `ALWAYS` |
| Serverless (sleeping) | off |
| Volume | none when replicas > 1 (shown, never applied) |
| Tracing | on |

`railway_limits.update` sets the service's vCPU and memory limits.

Limits of the integration:

| Area | Limit |
|---|---|
| Connections | 10 `railway` installs per org; one instance connection |
| Tracked services | 50 per install; retired replica monitors deleted after 30 days |
| Polling | streams every 30 s at most; samples 10–300 s (default 30); background share 50 % of the hourly limit |
| Backfill | 30 days (Railway's retention) |
| Edge sync | 50 request ids per query; on-demand fetch once per trace (60 s negative cache); `all` ≤ 500 logs/s |
| Edge spans | 64 per trace |
| Scale | the plan's maximum and 64 cluster nodes; one change in flight per service; 10 minutes per change |
| Autoscale | cooldown ≥ 5 min; 20 rules per install |

## Alerts, scripts and the API

- **Alerts.** `krm.metric` and `krm.offline` work on Railway monitors, and four metrics read what only Railway
  knows: `railway.deploy`, `railway.cluster`, `railway.budget` and `railway.cost` ([alerts guide](../admin/alerts.md#railway-metrics)).
  Five rules ship disabled: replica not clustered, deploy failed, volume above 85 %, memory near the limit, API
  budget throttled.
- **Scripts.** `utils.railway` reads the status, replicas, edge logs and scale layout, and applies a layout with
  `capabilities({ railway: "admin" })` ([script reference](../reference/scripts/railway.md)). The hook families
  `railway.deployChanged`, `railway.replicasChanged` and `railway.scaleApplied` fire after the change is saved
  ([hook reference](../reference/hooks.md)).
  For example, add a replica in the busiest region when a deploy of the app service crashed, up to three
  replicas in all, and post the result:

  ```ts
  capabilities({ railway: "admin", notify: ["ops-ntfy"] });

  railway.deployChanged.background = async (ctx) => {
    if (ctx.status !== "CRASHED" || ctx.service.own) return;
    const { layout, max } = await utils.railway.scale.get({ service: ctx.service.id });
    const [region, n] = Object.entries(layout).sort((a, b) => b[1] - a[1])[0] ?? ["us-west2", 0];
    // a fixed cap: each scale change is a new deployment, so a crash loop would otherwise grow toward `max`
    const total = Object.values(layout).reduce((a, b) => a + b, 0);
    if (total >= 3 || (max !== null && n + 1 > max)) return;
    const change = await utils.railway.scale.apply(
      { ...layout, [region]: n + 1 },
      { service: ctx.service.id, reason: `deploy ${ctx.deploymentId} crashed` },
    );
    await utils.notify("ops-ntfy", { title: "Railway scale", text: `${region}: ${change.state}` });
  };
  ```

  `scale.apply` refuses a layout with warnings (preview it first with `scale.preview`), and works on another
  service only when it is tracked with `allow_writes`.
- **API and MCP.** Every feature is an Op: instance-level Ops (`railway.*`, `railway_scale.*`, `railway_roles.*`,
  `railway_settings.*`, `railway_limits.update`, `railway_autoscale.*`, `railway_cluster.diagnose`,
  `railway_oauth.*`) need `instance:admin`; tracked services, replicas, deployments and usage need `monitors`;
  edge logs need `analytics:read` (masked without `pii:read`). The agent uses the same Ops, so "why did replica 3
  restart" reads deployments, replica statuses and metrics.
- **RailQL.** With `config.railql` on, a `railway` install is a data source: `integrations.query` runs a RailQL
  query for insights and the SQL editor.

## Preview APIs

Several Railway features Ket uses are in preview: tracing, RailQL, HTTP metrics and per-replica metrics. They may
change or disappear without notice. Each is an optional stream with its own `unavailable` state: if Railway
changes one, that stream stops and the rest keeps working. Railway's GraphQL API has no version pin, so Ket checks
the fields it uses against a schema snapshot at most hourly and marks the install **degraded** when they drift; the
health page names the fields.

| Configuration | Default | Meaning |
|---|---|---|
| `KET_RAILWAY` | `auto` | `off` disables detection and every adaptation |
| `KET_RAILWAY_TOKEN` | — | bootstrap token for the instance connection |
| `KET_RAILWAY_API_URL` | `https://backboard.railway.com/graphql/v2` | the GraphQL endpoint |
| `KET_DIST_PORT` | 9100 with the `railway` strategy | Erlang distribution port |
| `KET_CLUSTER_STRATEGY` | `railway` when detected and allowed | `none` turns clustering off |
