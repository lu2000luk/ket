# 27 — Railway integration

Status: v1 plan · 2026-12-05. Owner ruling R-46 (10-decisions Part 2). Roadmap **Milestone I** (09, #563–#577). This file is binding for running Ket on Railway: detecting Railway, the guided connect flow and its token, Railway service and replica metrics stored as KRM metrics, edge data on Ket's request traces, automatic BEAM clustering over Railway private networking, multi-region role placement, scaling Ket from its own instance settings, the per-replica view on the Nodes page and in request traces, and the Railway template (§28, built later as roadmap row #578). It extends plan 26 (KRM): Railway metrics use the KRM monitors, tables, rollups, alerts, query APIs, live boards and Nodes page as they are. Where it disagrees with 01 §7.1 ("one region per install") or 26 §9.1 (monitor states and sources), this file wins for Railway; those sections stay valid for everything else.

Why a new file: plan 26 measures machines through an agent Ket ships. On Railway the platform already measures every service and replica, its edge already sees every request before Ket does, and its API can change how many replicas run and where. None of that needs an agent, but all of it needs a GraphQL client, a token model, a rate-limit budget, cluster discovery that fits Railway's network, and a way to change Ket's own deployment safely.

Railway facts below come from the docs at docs.railway.com, the changelog and the forum as read on 2026-12-05, and from an introspection of the public GraphQL schema at `https://backboard.railway.com/graphql/v2` run on 2026-12-05 (introspection works without a token; data queries need one). **[schema]** marks a name confirmed in that introspection: the field exists, but its behaviour was not tried with a token. **[verify]** marks a fact not confirmed from a primary source; the build row confirms it and records fixtures before it lands. Several Railway features used here are in preview ("Priority Boarding"): tracing, RailQL, HTTP metrics and the replica metrics view; §26 covers that risk.

**Hook ids in this file are written in bold, not as code**, until their build rows add them to `packages/script-types/hooks.json` (same rule as 16, 25 and 26). The type sketch is a `ts nocheck` block; the authoritative `.d.ts` (03 §7) changes with the build rows.

## 1. Goals and non-goals

Goals

- **G1 Knows where it runs.** Ket detects Railway from its `RAILWAY_*` variables and shows a guided "Running on Railway: connect" flow in the dashboard (owner ruling 1).
- **G2 Any token.** The flow accepts a project token (the default, least privilege), a workspace token or an account token, tells which one it got and what it can and cannot do, and stores it in the vault (ruling 1).
- **G3 Platform metrics as KRM metrics.** CPU, memory, network, disk, volume, backup and HTTP metrics of Ket's own service and every replica by default, plus any other service the admin picks, stored in the KRM tables with KRM's retention and rollups on ClickHouse, DuckDB and Doris, and usable in alerts, queries, scripts and Grafana like any KRM metric (ruling 2).
- **G4 Edge data on request traces.** Ket's request traces (13, `Ket.Trace`) carry Railway's request id, edge region, replica and edge timing, and the request detail and waterfall show Railway's HTTP log and edge spans next to Ket's spans (ruling 3).
- **G5 No-config cluster.** Replicas of Ket's service find each other over Railway private networking and form the BEAM cluster without any variable set by hand (ruling 4a).
- **G6 Scale from Ket.** Replica count and regions of Ket's service are changed from Ket's instance settings through the Railway API, with a preview, preflight checks, an audit row and a rollback (ruling 4b).
- **G7 One node per replica.** Each replica (and its region) is its own node on the Nodes page and in request traces (ruling 4c).
- **G8 Every feature is an Op** (R-3): REST, MCP, the agent and scripts use the one registry.

Non-goals

- The Railway template and deploy button are not built in Milestone I: the owner added them as a Later row (#578), designed in §28.
- No other hosting platforms in R-46. The columns and integration capabilities are named generically (`edge_*`, `platform_*`) so a later ruling can add Fly.io, Render or Kubernetes without a migration of their names.
- No changes to services Ket was not asked to touch: Ket reads every tracked service, and writes (scale, limits, settings) only to Ket's own service unless the admin turns on writes for another tracked service (§16 idea 8).
- No live Railway account in tests: a fake Railway GraphQL server and fixtures only (§25). No benchmarks run by agents (owner rule).

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| KRM monitors, tables, rollups, alerts, Nodes page | 26, #551–#558 | Railway services and replicas become monitors with `platform = 'railway'` (§6); metrics land in `krm_samples` (§8) |
| Self-monitor and `SelfReport` | 26 §10, #553 | Ket's replicas: the self-monitor of a node is also that replica's Railway monitor (§15) |
| Request ids and `Ket.Trace` | 13 §12–§17, #256–#259 | edge headers on the root span, new `request_traces` columns, edge spans in `otel_spans` (§9–§11) |
| OTLP receiver and span store | 12 §6.2, #235 | Railway edge spans stored as OTel spans (§10.3) |
| Integrations framework and vault | 12 §2, #230 | the `railway` kind, its credentials, health and runs (§5) |
| Proxy presets and client IP | 12 §3, #231 | the `railway` preset for the edge headers (§9.1) |
| Alert engine | 12 §4, #232 | Railway metrics through `krm.metric`, plus `railway.deploy` and `railway.budget` (§8.3) |
| Annotations | 22 §19, #431 | deploys as annotations (§16 idea 1) |
| Query APIs, Grafana | 21 §5.3, #403–#405; 26 §15, §17, #555, #559 | Railway series in PromQL and generated dashboards (§8.4) |
| `libcluster`, `Ket.Cluster`, roles | 01 §7.1, D2; `server/lib/ket/cluster.ex` | the `railway` strategy (§12); today `Ket.Cluster` only keeps the `:pg` role groups and no topology is configured (`KET_CLUSTER_STRATEGY` arrives with #126) |
| Node heartbeats | `Ket.Boot.Heartbeat`, `ket_node_heartbeats` (#201) | fallback peer discovery (§12.2) |
| `ket-entry` and `Ket.CLI` | 11 §9, #199 | node naming at boot (§12.3) |

## 3. Railway facts

### 3.1 Variables a service sees ([variables reference](https://docs.railway.com/reference/variables))

| Group | Variables |
|---|---|
| Identity | `RAILWAY_PROJECT_ID`, `RAILWAY_PROJECT_NAME`, `RAILWAY_ENVIRONMENT_ID`, `RAILWAY_ENVIRONMENT_NAME`, `RAILWAY_SERVICE_ID`, `RAILWAY_SERVICE_NAME` |
| Replica and deploy | `RAILWAY_REPLICA_ID`, `RAILWAY_REPLICA_REGION` (e.g. `us-west2`), `RAILWAY_DEPLOYMENT_ID`, `RAILWAY_SNAPSHOT_ID` |
| Domains | `RAILWAY_PUBLIC_DOMAIN`, `RAILWAY_PRIVATE_DOMAIN` (`<service>.railway.internal`), `RAILWAY_TCP_PROXY_DOMAIN`, `RAILWAY_TCP_PROXY_PORT`, `RAILWAY_TCP_APPLICATION_PORT` |
| Volume | `RAILWAY_VOLUME_NAME`, `RAILWAY_VOLUME_MOUNT_PATH` |
| Git (GitHub-triggered deploys only) | `RAILWAY_GIT_COMMIT_SHA`, `RAILWAY_GIT_AUTHOR`, `RAILWAY_GIT_BRANCH`, `RAILWAY_GIT_REPO_NAME`, `RAILWAY_GIT_REPO_OWNER`, `RAILWAY_GIT_COMMIT_MESSAGE` |
| User-set settings | `RAILWAY_DEPLOYMENT_OVERLAP_SECONDS`, `RAILWAY_DEPLOYMENT_DRAINING_SECONDS`, `RAILWAY_HEALTHCHECK_TIMEOUT_SEC`, `RAILWAY_DOCKERFILE_PATH`, `RAILWAY_RUN_UID`, `RAILWAY_SHM_SIZE_BYTES` |
| Also injected | `PORT` ([healthchecks](https://docs.railway.com/deployments/healthchecks)); with tracing on: `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`, `OTEL_EXPORTER_OTLP_HEADERS`, `OTEL_SERVICE_NAME`, `OTEL_SERVICE_VERSION` ([tracing](https://docs.railway.com/observability/tracing.md)) |

`RAILWAY_STATIC_URL` is no longer in the reference **[verify that it is deprecated]**; Ket does not read it. Whether `RAILWAY_REPLICA_ID` equals the `deploymentInstanceId` the API returns is **[verify]**; §6.2 matches on it and falls back to region plus start time.

### 3.2 Tokens ([public API](https://docs.railway.com/integrations/api))

| Kind | Reach | Header | Created at |
|---|---|---|---|
| Project | one environment of one project | `Project-Access-Token: <token>` | project settings → Tokens; API `projectTokenCreate(input: {projectId, environmentId, name})` **[schema]** |
| Workspace | every project of one workspace | `Authorization: Bearer <token>` | account tokens page with a workspace selected |
| Account | every workspace and project of the user | `Authorization: Bearer <token>` | account tokens page with "No workspace" |
| OAuth | the scopes the user approved | `Authorization: Bearer <token>` | an OAuth app ([verify scopes and the app registration flow]) |

- A project token names its own scope: `query { projectToken { projectId environmentId } }` **[schema]**. Bearer tokens answer `me` (account) **[schema]**; a workspace token's answer to `me` is **[verify]**.
- Rate limits per token: Free 100, Hobby 1 000, Pro 10 000 requests per hour; Hobby 10 and Pro 50 requests per second. Responses carry `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset`, `RateLimit-Policy`, and `Retry-After` with HTTP 429 when over ([public API](https://docs.railway.com/integrations/api)).

### 3.3 Metrics API ([metrics](https://docs.railway.com/observability/metrics))

- `metrics(startDate!, endDate, measurements!, groupBy, sampleRateSeconds, averagingWindowSeconds, projectId, environmentId, serviceId, volumeId, volumeInstanceExternalId, workspaceId, includeDeleted)` **[schema]**: there is no `deploymentId` argument; per-deployment and per-replica series come from `groupBy`.
- Result: `[{measurement, tags {projectId, environmentId, serviceId, deploymentId, deploymentInstanceId, region, volumeId, volumeInstanceId, pluginId}, values [{ts, value}]}]` **[schema]**.
- `MetricMeasurement` **[schema]**: `CPU_USAGE`, `CPU_USAGE_2`, `CPU_LIMIT`, `MEMORY_USAGE_GB`, `MEMORY_LIMIT_GB`, `NETWORK_RX_GB`, `NETWORK_TX_GB`, `DISK_USAGE_GB`, `EPHEMERAL_DISK_USAGE_GB`, `BACKUP_USAGE_GB`, and agent token and spend measurements Ket ignores.
- `MetricTag` (for `groupBy`) **[schema]**: `DEPLOYMENT_ID`, `DEPLOYMENT_INSTANCE_ID`, `REGION`, `SERVICE_ID`, `ENVIRONMENT_ID`, `PROJECT_ID`, `VOLUME_ID`, `VOLUME_INSTANCE_ID`, `PLUGIN_ID`, and others.
- Per-replica values through `groupBy: [DEPLOYMENT_INSTANCE_ID]` **[verify]** (the dashboard has a Sum view and a Replica view; public network traffic shows only in the Sum view). One query over a whole environment (no `serviceId`, `groupBy: [SERVICE_ID, …]`) **[verify]**. Units (GB as 10⁹ bytes, CPU in vCPU) and whether network values are per sample or cumulative are **[verify]**.
- Retention: "up to 30 days" per project; the sample resolution is not documented **[verify]**.
- HTTP metrics (preview, [changelog 2025-10-03](https://railway.com/changelog/2025-10-03-http-service-metrics)): `httpMetrics(serviceId!, environmentId!, startDate!, endDate!, method, path, statusCode, stepSeconds)` → `{samples {ts, value}}`, `httpDurationMetrics(…)` → `{samples {ts, p50, p90, p95, p99}}`, `httpMetricsGroupedByStatus(…)` → `[{statusCode, samples}]` **[schema]**; per service, not per replica.

### 3.4 HTTP logs, edge headers and tracing

- **Edge headers on every proxied request** ([specs and limits](https://docs.railway.com/networking/public-networking/specs-and-limits)): `X-Railway-Request-Id` (for correlating with the HTTP logs), `X-Railway-Edge`, `X-Request-Start` (Unix ms at the edge), `X-Real-IP`, `X-Forwarded-Proto` (always `https`), `X-Forwarded-Host`. `X-Forwarded-For` is not documented **[verify]**. A client sending `X-Railway-Debug` gets `X-Railway-Upstream-Zone` back. Edge limits: 15 minutes per request, 32 KB of headers.
- **HTTP logs** ([logs](https://docs.railway.com/observability/logs)): `httpLogs(deploymentId!, filter, limit, anchorDate, beforeDate, afterDate, beforeLimit, afterLimit)` **[schema]** returns `HttpLog {requestId, timestamp, method, path, host, httpStatus, totalDuration, upstreamRqDuration, edgeRegion, upstreamAddress, upstreamErrors, upstreamProto, downstreamProto, srcIp, clientUa, rxBytes, txBytes, responseDetails, deploymentId, deploymentInstanceId}` **[schema]**. The filter language takes `@requestId:<id>`, `@httpStatus`, `@totalDuration` with numeric comparisons, `@edgeRegion`, `@path` and `AND`/`OR`/`-` ([logs](https://docs.railway.com/observability/logs)); whether `timestamp` is the start or the end of the request, and `OR` over many request ids, are **[verify]**. Subscriptions `httpLogs`, `deploymentLogs`, `environmentLogs` exist **[schema]**; their WebSocket URL and subprotocol (`graphql-transport-ws` on the same URL per third-party docs) are **[verify]**.
- **Log retention** by plan: Free 3 days, Hobby 7, Pro 30, Enterprise up to 90. **No log drains** ("Railway does not have a log drain setting"); logs are read through the API only.
- **Tracing** (preview, [tracing](https://docs.railway.com/observability/tracing.md)): with tracing on for a service (`ServiceInstanceUpdateInput.tracingEnabled` **[schema]**), the edge creates a server span and forwards a W3C `traceparent`; Railway runs an OTLP receiver (traces only, HTTP and gRPC) and injects the `OTEL_*` variables; optional eBPF auto-instrumentation (`autoInstrumentationEnabled` **[schema]**). Limits: up to 50 traced requests per second per service per edge node, 1 000 spans per 10 s per replica; traces are kept as long as logs. API: `tracingStatus(environmentId!)`, `traces(environmentId!, serviceId, startDate, endDate, filter, limit)` → `TraceSummary {traceId, startedAt, durationMs, spanCount, errorCount, hasEdge, rootServiceName, rootSpanName, rootUrlPath, …}`, `trace(environmentId!, traceId!, maxSpans)` → `TraceSpan {traceId, spanId, parentSpanId, name, kind, component, startedAt, durationMs, statusCode, statusMessage, spanAttributes, resourceAttributes, events, links, serviceId, serviceName, deploymentId, deploymentInstanceId}` **[schema]**.
- **RailQL** (preview, [RailQL](https://docs.railway.com/observability/railql.md)): `railqlQuery(environmentId!, query!, startDate!, endDate, stepSeconds, rows, histogram)` **[schema]** over metrics, logs, HTTP, DNS, network flows and spans; breaking changes are expected.

### 3.5 Private networking ([private networking](https://docs.railway.com/networking/private-networking), [how it works](https://docs.railway.com/networking/private-networking/how-it-works))

- `<service>.railway.internal` over a WireGuard mesh per environment; reachable across regions; runtime only (not during the build); no access across environments or projects.
- Environments created after 2025-10-16 resolve to IPv4 and IPv6; older ("legacy") environments are IPv6 only, so listeners bind `::` ([library configuration](https://docs.railway.com/networking/private-networking/library-configuration)).
- A lookup returns one address per replica with no private load balancing (Railway staff on the [forum](https://station.railway.com/questions/does-private-networking-dns-return-one-r-595a5b07)) **[verify]**. No per-replica DNS name exists. Which ports are open between services on the private network (all of them) is **[verify]**.

### 3.6 Replicas and regions ([scaling](https://docs.railway.com/deployments/scaling), [regions](https://docs.railway.com/deployments/regions), [plans](https://docs.railway.com/pricing/plans))

- Regions: `us-west2`, `us-east4-eqdc4a`, `europe-west4-drams3a`, `asia-southeast1-eqsg3a`; `regions(projectId)` → `{name, country, location, region, deploymentConstraints}` **[schema]**.
- `ServiceInstance.numReplicas` and `region` **[schema]**; `ServiceInstanceUpdateInput` has `numReplicas`, `multiRegionConfig` (JSON, `{"<region>": {"numReplicas": n}}`), `region`, `drainingSeconds`, `overlapSeconds`, `healthcheckPath`, `healthcheckTimeout`, `restartPolicyType`, `sleepApplication`, `tracingEnabled` and more **[schema]**. Mutations: `serviceInstanceUpdate(serviceId!, environmentId, input!)`, `serviceInstanceDeploy`, `serviceInstanceRedeploy`, `serviceInstanceLimitsUpdate`, and the staged-changes path `environmentStageChanges` + `environmentPatchCommit` **[schema]**. Whether `serviceInstanceUpdate` alone rolls the replicas or a deploy or patch commit is needed is **[verify]**.
- Replica maximum per service (all regions together): Free 1, Trial 2, Hobby 6, Pro 42, Enterprise 50. Public traffic goes to the nearest region, then a random replica there; no sticky sessions; Railway's autoscaling is vertical only.
- `Deployment.instances {id, region, status}` **[schema]** lists replicas; `DeploymentInstanceStatus`: `INITIALIZING`, `RUNNING`, `RESTARTING`, `CRASHED`, `EXITED`, `UNRESPONSIVE`, `STOPPED`, `REMOVING`, `REMOVED`, … **[schema]**.
- Config as code: `railway.json` / `railway.toml` (`deploy.numReplicas`, `deploy.multiRegionConfig`) is deprecated for new services and works for legacy ones until 2027-01-01; the replacement is Infrastructure as Code (`.railway/railway.ts`, `replicas: n | {region: n}`) ([IaC reference](https://docs.railway.com/infrastructure-as-code/reference.md)). A service whose replicas are set in code can have its API change overwritten by the next deploy **[verify]**; §14.3 handles it.

### 3.7 Other facts used

- **Volumes:** one volume per service, and "replicas cannot be used with volumes" ([volumes](https://docs.railway.com/volumes/reference)); `VolumeInstance {mountPath, currentSizeMB, sizeMB, region, state}` **[schema]**.
- **Deployments:** `deployments(input: {projectId, environmentId, serviceId, status}, first, after)`, `DeploymentStatus` (`QUEUED`, `BUILDING`, `DEPLOYING`, `SUCCESS`, `FAILED`, `CRASHED`, `REMOVED`, `SLEEPING`, …), `deploymentEvents` steps, `deploymentRestart`, `deploymentRollback` **[schema]**.
- **Webhooks** ([webhooks](https://docs.railway.com/observability/webhooks)): per project, payload `{type, details, resource {workspace, project, environment, service, deployment}, severity, timestamp}`, **not signed** (up to 20 custom headers act as a shared secret), 30 s timeout, 3 retries; API `notificationRuleCreate` **[schema]**.
- **Usage:** `usage(measurements!, projectId, workspaceId, startDate, endDate, groupBy)`, `estimatedUsage(measurements!, projectId, workspaceId)` **[schema]**.
- **Healthchecks** run at deploy time only; **serverless** sleeping (`sleepApplication`) stops a service 5–10 minutes after its last outbound packet ([serverless](https://docs.railway.com/deployments/serverless)).

# Part A — Detection and connection

## 4. Detection (`Ket.Railway.Env`)

- At boot, `Ket.Railway.Env.read/1` parses the §3.1 variables into a struct (`project`, `environment`, `service` ids and names, `replica_id`, `region`, `deployment_id`, `private_domain`, `public_domain`, git facts, `volume_mount_path`, `tracing` when the `OTEL_*` variables point at Railway) and keeps it in `persistent_term`. Railway is detected when `RAILWAY_ENVIRONMENT_ID` and `RAILWAY_SERVICE_ID` are set and `KET_RAILWAY` is not `off`.
- **Boot adaptations** (only when detected; each is logged once at boot and listed on the Railway page):
  - `KET_HTTP_PORT` unset and `PORT` set: the public listener uses `PORT`.
  - The public listener binds `::` (dual stack) so private-network callers reach it in IPv6-only environments.
  - `KET_CLUSTER_STRATEGY` unset: the effective strategy is `railway` when the backends allow more than one node, else `none` with a dashboard warning (§12.1).
  - `KET_TRUSTED_PROXIES` gains the `railway` preset (§9.1).
  - `KET_TELEMETRY_OTLP_ENDPOINT` unset and Railway tracing on: Ket's own traces (#125) go to Railway's receiver (§16 idea 4).
  - The public listener also answers `/_health/live` and `/_health/ready` (status only, no details), because Railway's healthcheck can only reach the service port; the admin port keeps the detailed answers.
- `Ket.Railway.Env` is read-only and works without a token; everything that calls the API needs the connection (§5).
- **`railway.status`** (Op) returns the detection struct, the adaptations, the effective cluster strategy and its peers, the connection state and the preflight list of §14.2. The instance health page and `ket doctor` show the same (§16 idea 13).

## 5. Connect flow and tokens

### 5.1 The `railway` integration kind

- New kind `railway` on the integrations framework (12 §2.3) with four new capabilities, named generically for later platforms: `platform_metrics` (§6–§8), `platform_edge` (§9–§11), `platform_scale` (§13–§14) and `platform_events` (§16 idea 1). An install holds the token in `credentials_enc` (vault, write-only), and in `config`: the token kind, the Railway project and environment ids it was validated against, the tracked services (§6.1), the env mapping, poll settings and the edge sync mode.
- **The instance connection.** One install is the instance's own (instance setting `railway.connection_id`); it is the one used for Ket's service, the cluster checks and scaling. Other installs (in any org, through `integrations.create`) can track services of other Railway projects with a workspace or account token.
- Health (12 §2.4): every 5 minutes a cheap call (`projectToken` or `me`), the rate-limit headers, and the schema fingerprint (§25); three failures → `failing`.

### 5.2 Guided flow ("Running on Railway: connect")

1. **Banner.** When Railway is detected and no instance connection exists, the dashboard shows a banner to `instance:admin` members on the home page and on Instance settings → Railway: "Running on Railway" with the project, environment, service and replica count read from the variables, and **Connect**.
2. **Token choice.** The dialog explains the three kinds in one line each and recommends a **project token** for this environment (least privilege: Ket's own service, the other services of this environment, scaling). It links to the project's token page (`https://railway.com/project/<RAILWAY_PROJECT_ID>/settings/tokens` **[verify the URL]**) and says that a workspace or account token is needed to see other environments or projects.
3. **Check.** `railway.token_check {token}` tries the token as a project token (`Project-Access-Token`, `projectToken`), then as a bearer token (`me`, then `projects`), and returns `{kind, project_id?, environment_id?, workspaces?, projects_visible, can: {metrics, http_logs, traces, deployments, scale, usage}, rate_limit}` where each `can` entry comes from one probe query (a probe that returns "Not Authorized" is false). A project token for another project or environment than `RAILWAY_*` is refused with a clear message; a bearer token that cannot see this project is refused.
4. **Pick.** Defaults are preselected: Ket's own service (always tracked, cannot be untracked while connected), the env that receives the metrics (the self-monitor env of 26 open default 2), edge sync `kept` (§10.2). The admin can tick other services of the environment (or of other environments and projects with a bearer token), each mapped to a Ket env.
5. **Save.** `railway.connect` creates the install, stores the token, writes the instance setting, starts the poller and the first backfill (§7.4), and lands on the Railway page with the first replica rows filling in.

- **Bootstrap without the dashboard:** `KET_RAILWAY_TOKEN` (env or `KET_SECRETS_DIR`) is checked and stored as the instance connection on first boot when none exists; later boots ignore it unless the install was deleted. The value is never logged.
- **Rotation:** `integrations.update` with new credentials re-runs the check; a token of another kind is accepted when it reaches the same project and environment.

**As built (#563, Milestone I).** `Ket.Railway` (context) with `Env`, `Client`, `GQL`, `Queries`, `Budget`, `TokenCheck` and the kind `Ket.Railway.Kind` (registered in `Ket.Integrations.Kinds`; capabilities `platform_metrics`, `platform_edge`, `platform_scale`, `platform_events` added to 12 §2.3).
- **Detection and adaptations.** `config/runtime.exs` calls `Env.read/1` and `Env.adapt/2` before `Ket.Config.from_env/2` (`PORT` → `KET_HTTP_PORT`; Railway's `OTEL_EXPORTER_OTLP_ENDPOINT` → `KET_TELEMETRY_OTLP_ENDPOINT`, which #125 reads; "points at Railway" = a host under `railway.internal`, `railway.app` or `railway.com` **[verify]**), and stores the detection map and the adaptation list in `config :ket, Ket.Railway`. The public listener binds `::` and answers `/_health/live` and `/_health/ready` with `{status}` only. `Ket.Proxy` adds the `railway` preset to the trusted proxies whenever Railway is detected (env or stored settings alike; `KET_RAILWAY=off` drops it). The preset's ranges are every address outside the `private` preset's ranges, link-local, `0.0.0.0/8` and `::/8`, and it owns `X-Real-IP`; the edge headers of §9 are #566's. If Railway's edge turns out to connect from CGNAT (`100.64.0.0/10`) **[verify]**, #566 narrows the excluded ranges to the node's own private network. The cluster strategy is computed (`Env.strategy/2`: `railway`, or `none` with the reason) and reported, not yet applied: `KET_CLUSTER_STRATEGY` parsing arrives with #126 and the `railway` topology with #569, which add `railway` to its values.
- **Ops paths.** Instance-level Ops follow the existing instance-admin convention `/api/v1/orgs/:org_id/admin/railway` (`railway.status` GET, `railway.token_check` POST `…/token-check`, rest and MCP, risk `read`, nothing stored or audited; `railway.connect` POST `…/connect`, rest only, `token` a sensitive input). `railway.connect` installs the connection at the org level of the calling org and stores `railway.connection_id` as a JSON row of `instance_settings` (the table `Ket.Config.Instance` uses; it ignores keys that are not boot settings); calling it again is the rotation path for the instance connection (same project and environment required, tracked services kept), so `integrations.update` of the token is not re-checked: a wrong token shows on the next health check.
- **Config shape.** `Ket.Integrations.Schema` has no arrays of objects, so tracked services are `services` (Railway service ids) plus `service_envs` (service id → Ket env id); #564 may widen the schema. `budget_share` is per install (the budget is per token) instead of an instance setting; default 0.5, 0.1–0.9. `edge_sync` defaults to `errors` (open default 5).
- **Token kinds.** The introspection of 2026-12-09 confirms `projectToken { projectId environmentId project environment }`, `me { workspaces }` and `projects(workspaceId)`. A bearer token that `me` refuses and `projects` accepts is taken for a workspace token **[verify against a real workspace token]**. OAuth tokens are bearer tokens and report as `account` until §16 idea 12. Railway tokens have no read-only scopes, so `can.scale` means the token reads Ket's service instance.
- **Schema snapshot.** `scripts/railway-schema.mjs` introspects the API (or reads a saved answer) and writes `server/priv/railway/schema.json` (compact: type → fields with argument and return types, input fields, enum values) for the root fields this plan names, input types whole and object types three levels deep; a later row that needs more adds its root fields there and re-runs it. The schema guard test validates every operation in `Ket.Railway.Queries`; the health check fetches the used types with `__type` aliases at most hourly per install and answers `{:degraded, fields}` on a drift (a new optional `health/2` result of the integrations framework: status `degraded`, not a failure).
- **Budget.** Node-local ETS per token hash: hourly limit, remaining and reset from the headers (reset as epoch seconds, or seconds from now when small), background calls refused at their share, 429 pause until `Retry-After` (seconds; 60 when absent), per-second bucket derived from the hourly limit (≤ 100: 5/s, ≤ 1 000: 10/s, else 50/s). `Budget.plan/3` is the stretch the poller (#564) applies.
- **Bootstrap.** `KET_RAILWAY_TOKEN` is checked on boot of a `jobs` node with an app DB and stored in the oldest org when no instance connection exists; with no org yet (a fresh install) it retries every minute, as it does while Railway is unreachable. The banner, connect dialog and Railway settings page are #575's; poller start and first backfill on connect are #564's.

# Part B — Metrics

## 6. Services, replicas and monitors

### 6.1 Tracked services

A tracked service is `{railway_service_id, environment_id, project_id, env_id (Ket), measurements, sample_s, http_metrics, volumes}` in the install's `config.services`. Ket's own service is always tracked; Postgres, ClickHouse and the customer's app in the same environment are one tick away. `railway_services.list` shows every service the token sees with its tracked state; `track`, `untrack` and `update` change it.

### 6.2 Monitors (extends 26 §9.1)

- New columns on `krm_monitors`: `platform` (null for agents, `railway`), `platform_ref` (JSON: project, environment, service, deployment and replica ids, region, Railway names), `group_key` (text, e.g. `railway:<service id>`; the Nodes page groups by it) and the new state `retired`.
- **Service monitor**, one per tracked service, permanent: name `rw.<service-slug>` (the 26 §5.1 name rule, deduplicated with a numeric suffix), holding service-level series: HTTP metrics, volume and backup usage, cost (§16 idea 2), and the replica-sum series.
- **Replica monitors**, one per replica (`deploymentInstanceId`), created on first sight by the poller with `group_key` of their service: name `rw.<service-slug>.<first 8 of the replica id>`. **Ket's own replicas** are the exception: the replica monitor is the node's self-monitor `ket@<hostname>` (26 §10), created by the poller when KRM is not enabled on that node and adopted by `krm_self.enable` when it is, matched by `RAILWAY_REPLICA_ID` (§3.1 **[verify]**; fallback: region plus the closest instance start time). So one Nodes row carries Railway metrics, KRM agent metrics when enabled, `SelfReport` and the Erlang node name (§15).
- **State** of a monitor without an agent comes from Railway: instance `RUNNING` → `online`; `INITIALIZING`, `RESTARTING` → `pending`; `CRASHED`, `UNRESPONSIVE` → `degraded`; `EXITED`, `STOPPED` → `offline`; `REMOVING`, `REMOVED` or absent from the latest deployment for 10 minutes → `retired`. A monitor with an agent keeps the agent's state (26 §9.1) and shows the Railway state beside it.
- **Churn.** Every deploy creates new replica ids, so replica monitors are short-lived: `retired` monitors are hidden by the Nodes page's default filter and deleted after `railway.retired_keep` (default 30 days); their series stay queryable through the service monitor's labels (`railway.replica_id`, §7.2) until their own retention. Replica monitors do not count toward the 26 §25 monitor cap while retired.
- Railway monitors have no token, no agent API and no config editor; their settings are the tracked-service settings (§6.1). **krm.statusChanged** (26 §15.3) fires for them too.

## 7. Poller

### 7.1 Schedule (`Ket.Railway.Poller`, jobs role)

One Oban cron job per minute, one global job per install (a unique job, as `Ket.Krm.Rollup` is), runs the due streams of that install in priority order within the budget (§7.3):

| Stream | Query | Default every | Priority |
|---|---|---|---|
| Instances | `environment(id).serviceInstances … latestDeployment {id status instances {id region status}}` per tracked environment **[verify the selection path]** | 60 s | 1 |
| Ket service metrics | `metrics(projectId, environmentId, serviceId, startDate, measurements: [...], groupBy: [DEPLOYMENT_INSTANCE_ID, REGION, DEPLOYMENT_ID], sampleRateSeconds)` | 60 s, `sampleRateSeconds` 30 | 2 |
| Other service metrics | one query per environment without `serviceId`, `groupBy: [SERVICE_ID, DEPLOYMENT_INSTANCE_ID, REGION]`, filtered to tracked services; per-service queries when the environment query is refused or untagged **[verify]** | 60 s | 3 |
| Volumes | `metrics(volumeId, measurements: [DISK_USAGE_GB])` and `VolumeInstance` sizes | 5 min | 4 |
| HTTP metrics | `httpMetricsGroupedByStatus` and `httpDurationMetrics` per tracked service with a public domain, `stepSeconds` 60 | 5 min | 5 |
| Usage | §16 idea 2 | 1 h | 6 |
| Edge sync | §10.2 | 60 s | 7 |

- Each metrics query starts at the stream's watermark minus a 5-minute overlap (late or revised points replace through `krm_samples`' replace key, 26 §12.1) and ends now. Watermarks live in the install's `cursor` (12 §2.2).
- A per-replica query that returns no `deploymentInstanceId` tags (grouping not supported for the token or the plan) falls back to `DEPLOYMENT_ID` grouping and marks the service `per_replica: false`; the Nodes page then shows the service sum and the replica count only.

### 7.2 Mapping

| Railway | Ket metric (unit, kind) | Labels |
|---|---|---|
| `CPU_USAGE` | `container.cpu.usage` (`{cpu}`, gauge) | replica set below |
| `CPU_LIMIT` | `railway.cpu.limit` (`{cpu}`, gauge) | |
| `MEMORY_USAGE_GB` | `container.memory.usage` (`By`, gauge, × 10⁹ **[verify GB vs GiB]**) | |
| `MEMORY_LIMIT_GB` | `railway.memory.limit` (`By`, gauge) | |
| `NETWORK_RX_GB`, `NETWORK_TX_GB` | `container.network.io` (`By`; counter when cumulative, else a gauge per sample turned into a counter by accumulation **[verify which]**) | `network.io.direction` = `receive` / `transmit` |
| `EPHEMERAL_DISK_USAGE_GB` | `container.filesystem.usage` (`By`, gauge) | |
| `DISK_USAGE_GB` (volume) | `railway.volume.usage` (`By`, gauge); `railway.volume.size` from `sizeMB`; `railway.volume.utilization` (ratio) | `railway.volume` (name), `railway.volume_id` |
| `BACKUP_USAGE_GB` | `railway.backup.usage` (`By`, gauge) | `railway.volume` |
| `httpMetricsGroupedByStatus` | `railway.http.requests` (`{request}`, counter by accumulation) | `http.response.status_code` |
| `httpDurationMetrics` | `railway.http.duration` (`ms`, gauge) | `quantile` = `0.5`, `0.9`, `0.95`, `0.99` |
| `CPU_USAGE_2`, agent token and spend measurements | not stored (**[verify]** what `CPU_USAGE_2` measures; added to the map when known) | |

- Every series carries `railway.project`, `railway.environment`, `railway.service` (names), `railway.service_id`, `railway.region`, and on replica series `railway.replica_id` and `railway.deployment_id`. Names follow the semconv rule of 26 §4.1 and are added to the KRM catalog (`krm_metrics.catalog`) under the collector name `railway`.
- Replica series are written under the replica monitor; the service monitor gets the sum (CPU, memory, network) or max (ephemeral disk) per timestamp, computed by the poller, so service charts need no cross-monitor query.
- Points are written through the `krm` WAL record kind and batcher (26 §12.4) as if a monitor had sent them; the series cap per monitor applies.

### 7.3 Budget (`Ket.Railway.Budget`)

- Per token, from the response headers: the hourly limit, remaining and reset. Background streams may use at most `railway.budget_share` of the hourly limit (default 50 %); the rest is kept for on-demand calls (request detail, scaling, the connect flow).
- When the projected use of the hour exceeds the share, streams stretch from the lowest priority up (×2 per step, up to 16×); the Railway page shows `throttled` with the stretched intervals. A 429 pauses every stream of the token until `Retry-After`.
- Expected use with defaults, one environment, five tracked services: instances 60/h, metrics 120/h, volumes 12/h, HTTP 120/h, usage 1/h, edge sync ≤ 60/h: about 375 requests per hour, inside Hobby's 1 000 at the 50 % share. On Free (100/h) the flow says so and defaults every stream to 5 minutes.
- The per-second limit is respected by a token bucket in the client (Hobby 10/s, Pro 50/s, Free assumed 5/s **[verify]**).

### 7.4 Backfill

On connect and on `track`, `railway_metrics.backfill {service, days}` (default 7, at most 30 = Railway's retention) reads history in 6-hour chunks at `sampleRateSeconds` 300 and writes it through the late-data path of 26 §12.2, so the 1 m, 1 h and 1 d rollups are filled even where raw retention (72 h) has passed. Backfill runs at the lowest priority and is resumable from its cursor; it never pushes live streams past their interval.

**As built (#564, Milestone I).** `krm_monitors` gained `platform`, `platform_ref` and `group_key` and the state `retired` (migration `20270101090100_krm_monitors_platform`); `krm_monitors.list` filters by `platform` and `group_key`, and retired monitors do not count toward the monitor cap. `Ket.Railway.Mapping` (pure, §7.2), `Ket.Railway.Monitors` (states, churn, retirement after 10 min absent, self-monitor adoption) and `Ket.Railway.Poller` (Oban, queue `integrations`, cron every minute, one job per enabled install) carry the streams; Ops `railway_services.list|track|update|untrack` and `railway_metrics.streams|backfill`. Deviations and seams:
- Per-service settings (`measurements`, `http_metrics`) live in a new config key `service_settings`; `services` and `service_envs` keep their #563 meaning.
- Railway gauges of network and request counts are turned into counters by accumulation in the cursor (`acc`, pruned after 2 days); backfill accumulates separately and never writes at or after the live series' first point. Backfill chunk ends are exclusive (`endDate = next chunk start - 1 ms`); 4 chunks per run.
- Ket's replicas are matched by `RAILWAY_REPLICA_ID`, else by region and deployment id with the nearest start time, against `Monitors.local_nodes/0` (this node only): the `:pg` node info of #572 plugs in through the `nodes` option of `Poller.poll/3`. The self-monitor of #553 is not in this base: adoption renames the replica monitor to `ket@<host>` with `self` set, or merges into an existing `ket@` monitor.
- Not built here: the catalog entries and hooks (#565), edge-log sync (#567) and the usage stream (#573); their streams are named in `Ket.Railway.Poller`'s moduledoc.

## 8. Storage, alerts and queries (reused from 26)

### 8.1 Storage and retention

No new metric tables. Railway series live in `krm_samples`, `krm_rollups` and `krm_series` with the env's KRM retention (26 §5.3: raw 72 h, 1 m 30 d, 1 h 400 d, 1 d 5 y), on ClickHouse, DuckDB and Doris with the parity of 26 §12. The `krm_settings` per-metric retention applies to the `railway.*` and `container.*` names.

### 8.2 Nodes page and live boards

Service and replica monitors appear in `/nodes` and stream on live boards (26 §16) through the same ingest-time subscription check; the "Railway service" board template (§24) is added to `dashboards.templates`.

### 8.3 Alerts

- `krm.metric` and `krm.offline` (26 §14) work on Railway monitors unchanged: "memory of any replica of `api` > 90 % of `railway.memory.limit` for 5 min", "volume `pg-data` utilization > 0.85", "p99 of `railway.http.duration` > 2 000 ms".
- New catalog metrics (#232 engine): `railway.deploy` (deployments of tracked services by status: fire on `FAILED` or `CRASHED`, §16 idea 1), `railway.budget` (the API budget is throttling streams for more than 15 min), `railway.cluster` (a running replica of Ket's service is not in the BEAM cluster for 2 min, §12.4), `railway.cost` (§16 idea 2).
- Shipped rules (seeded disabled, no route): Ket replica not clustered 2 min, a tracked deploy failed, volume > 85 %, memory > 90 % of limit for 10 min, API budget throttled 15 min.

### 8.4 Queries, scripts, PromQL, Grafana

- `krm_metrics.query`, the `krm_metric` insight source, the query builder's "Node metrics" preset, `utils.metrics` and the PromQL subset (26 §15) read Railway series like any other; PromQL labels follow 21 §5.3.4 (`railway_service`, `railway_replica_id`, …) plus `job = "railway"` and `instance = <monitor>`.
- Generated Grafana dashboards (26 §17.2) gain "Railway: services" and "Railway: service (`$service`)" when a connection exists.

**As built (#565, Milestone I).** `Ket.AlertRules.Railway` adds the four catalog metrics: `railway.deploy` (the latest deployment status the instances stream keeps on the service monitor's `platform_ref`; filters and group-by `service`, `status`), `railway.cluster` (running replicas of Ket's service whose monitor is not `clustered`: the `clustered` flag #569/#572 set in `platform_ref`, else the Ket node's adoption, `Ket.Railway.Monitors.clustered?/1`), `railway.budget` (scope `any`: installs whose cursor says `throttled`) and `railway.cost` (the newest `railway.cost.estimated` point through the `krm.metric` path; the usage stream of #573 writes that series). The five shipped rules are seeded disabled with their own org marker (`alerts_railway_seeded`), also once into orgs seeded before them; the memory rule reads a new derived series `railway.memory.utilization` (usage over limit at the same timestamp, per replica and service, `Ket.Railway.Mapping`). The `railway` collector and its metrics live in `server/priv/krm/platform_catalog.json`, merged into `krm_metrics.catalog` and the PromQL HELP (the agent's `catalog.json` stays the agent's). PromQL: a series with `railway.service_id` answers as `job="railway"` (else `krm`) and keeps its `quantile` label. Grafana: `Ket.Grafana.Generate` keys `railway` and `railway-service`, generated when the env has a non-retired Railway monitor. The "Railway service" board template is `server/priv/dashboard_templates/railway_service.json` (`$service` from the `railway.service` label); its loader and template dialog arrive with #558's merge.

# Part C — Request traces

## 9. Edge headers on Ket's requests

### 9.1 Trust: the `railway` proxy preset

- New preset `railway` in `KET_TRUSTED_PROXIES` and the `proxy` admin setting (12 §3), on by default when Railway is detected. It trusts `X-Railway-Request-Id`, `X-Railway-Edge`, `X-Request-Start` and `X-Real-IP` (client IP; `X-Forwarded-For` when present **[verify]**) from the edge.
- **Who counts as the edge.** Railway publishes no edge address ranges **[verify]**. A container is reachable from outside only through the edge, and from inside the project only over the private network. So the preset trusts any peer **outside** the private network ranges and ignores these headers from private-network peers (another service in the project could set them). The private ranges are read from the node's own private address family at boot (`fd12::/16` for IPv6 **[verify]**, the IPv4 private range of new environments **[verify]**) and listed on the proxy settings page.
- When the preset is off, the headers are ignored and nothing in §9–§11 runs.
- As built (Milestone I, review of #570): the edge-peer assumption is a spike to verify against real Railway peers (tests use fakes). The preset is dropped when `RAILWAY_TCP_PROXY_DOMAIN` is set (a TCP proxy reaches the container from public addresses past the HTTP edge; `railway.status` says so in its `trusted_proxies` adaptation), and a manual `railway` entry in `KET_TRUSTED_PROXIES` or the proxy setting is ignored when Railway is not detected.

### 9.2 What is recorded

On the root span (13 §14) and in new `request_traces` columns on all three backends (migration with the `-- ket:sql_exposed: true` header kept; DSR coverage unchanged, these columns hold no subject):

| Column | Type (CH) | From |
|---|---|---|
| `edge_kind` | LowCardinality(String) | `railway` when the request came through Railway's edge, else empty |
| `edge_request_id` | String | `X-Railway-Request-Id` (≤ 128 bytes, `A-Za-z0-9._:-`; else dropped) |
| `edge_region` | LowCardinality(String) | `X-Railway-Edge` (its format is **[verify]**; stored as sent, normalized to the region when it names one) |
| `edge_queue_us` | UInt32 | Ket's root start − `X-Request-Start`, clamped to 0..15 min; a negative raw value (clock skew) stores 0 and sets the span attribute `ket.edge.skew = true` |
| `replica_id`, `replica_region`, `deployment_id` | String, LowCardinality(String), String | this node's `RAILWAY_REPLICA_ID`, `RAILWAY_REPLICA_REGION`, `RAILWAY_DEPLOYMENT_ID` (empty off Railway) |

- Span attributes: `railway.request_id`, `railway.edge`, `railway.replica_id`, `railway.region`, `railway.deployment_id`, `ket.edge.queue_us`; resource attributes on Ket's exported spans gain `cloud.provider = "railway"` **[verify that a semconv value exists; else `ket.platform`]** and `cloud.region`.
- The tail decision variables (13 §16.2) gain `edge_queue_ms`, `edge_region` and `replica_region`, so "keep requests that waited more than 200 ms at the edge" is one expression.
- When Railway tracing is on, the edge's `traceparent` is adopted as 13 §12.2 already says; Ket's trace id is then Railway's, and Ket's root span's parent is the edge span.

**As built (Milestone I, #566).** `Ket.Trace.Edge` reads the headers in `KetWeb.RequestId.finish/1` only when the proxy resolution put the peer in the `railway` preset's ranges (#563's preset; it owns `X-Real-IP` only, `X-Forwarded-For` keeps the generic walk). `edge_kind = 'railway'` is set only when `X-Railway-Request-Id` or `X-Railway-Edge` is valid; `X-Railway-Edge` is kept when it is 1–64 bytes of `A-Za-z0-9._/-`, and `railway/<region>` is stored as `<region>`. `X-Request-Start` is read by magnitude (seconds, ms as Railway sends, µs or ns; an optional `t=` prefix), so other proxies' forms work too. The decision variables follow 13 §16.2's namespaces: `edge.kind`, `edge.region`, `edge.queue_ms` (only when a start time was sent), `replica.id`, `replica.region`. OpenTelemetry has no `cloud.provider` value for Railway, so spans carry the resource attributes `ket.platform = "railway"` and `cloud.region` (stored spans and exported ones). Added: `request_traces.list` filters `edge_kind`, `edge_request_id`, `edge_region`, `min_edge_queue_ms`, `replica_id`, `replica_region`, `deployment_id`; `request_traces.get` also finds a request by its edge request id; a bloom filter on `edge_request_id` (ClickHouse index, Doris `bloom_filter_columns`). DuckDB and Doris carry the columns in 0258's CREATE (0566 is a no-op there, like 0262). Cloudflare's `cf-ray` (28 §13, #583, not built in this run) adds its own clause to `Ket.Trace.Edge.read/3` with `edge_kind = 'cloudflare'`.

## 10. Enrichment from Railway

### 10.1 The `edge_http_logs` table

New analytics table on ClickHouse, DuckDB and Doris (parity per 11 §4), one row per Railway HTTP log fetched:

| Column | Type (CH) | Notes |
|---|---|---|
| `env_id` | UUID | the Ket env of the tracked service |
| `ts` | DateTime64(3) | `HttpLog.timestamp` |
| `edge_kind` | LowCardinality(String) | `railway` |
| `edge_request_id` | String | `requestId` |
| `request_id` | UUID | Ket's `req_` when a kept trace has this edge id, else zero |
| `user_id` | String | copied from the matched `request_traces` row (DSR subject), else empty |
| `service_id`, `deployment_id`, `replica_id` | String ×3 | Railway ids |
| `method`, `path`, `host` | LowCardinality(String), String, LowCardinality(String) | path query strings stripped as in 13 §20.1 |
| `status` | UInt16 | `httpStatus` |
| `total_ms`, `upstream_ms` | Float32 ×2 | `totalDuration`, `upstreamRqDuration` |
| `edge_region`, `upstream_address`, `upstream_proto`, `downstream_proto` | LowCardinality(String) ×2, String, LowCardinality(String) | |
| `upstream_errors`, `response_details` | String ×2 | ≤ 1 KiB each |
| `ip` | String | `srcIp` per the env's `ip_mode` (02 §6.5) |
| `user_agent` | String | `clientUa` |
| `rx_bytes`, `tx_bytes` | UInt64 ×2 | |
| `edge_only` | UInt8 | 1 when no Ket trace exists for it (§10.2) |
| `retention_days` | UInt16 | the env's request trace TTL (13 §16.1) |

CH `ReplacingMergeTree`, sort key `(env_id, edge_request_id)`, partition `toDate(ts)`, per-row TTL by `retention_days`, bloom filter on `request_id`; DuckDB with the writer's upsert and the Janitor; Doris Unique Key. Headers `-- ket:sql_exposed: true` and `-- ket:dsr subject_columns=user_id`; erasure also deletes rows whose `request_id` belongs to an erased user's request traces. Writes go through a new WAL record kind `edge_http_log` and its batcher.

### 10.2 When Ket fetches

- **On demand.** `request_traces.get` on a trace with `edge_request_id` and no `edge_http_logs` row calls `httpLogs(deploymentId: <deployment_id>, filter: "@requestId:<id>", anchorDate: <ts>, beforeLimit: 5, afterLimit: 5)` once (2 s timeout, counted in the on-demand budget), stores the row and returns it in a new `edge` field. A miss (logs not yet indexed, or past Railway's log retention) is cached for 60 s and shown as "Edge log not available".
- **Edge sync** (the poller's stream, per tracked service with a public domain), mode per install: `off`; `kept` (default): every minute, the edge ids of traces kept in the last window are fetched in batches of ≤ 50 ids with an `OR` filter **[verify]**, one query per deployment; `errors` (default on next to `kept`): also every HTTP log with `@httpStatus:>=500` of the window, stored with `edge_only = 1` when no Ket trace has its id; `all`: every HTTP log of Ket's service through the `httpLogs` subscription **[verify the WebSocket transport]**, for installs that want Railway's view of all traffic (volume warning in the dialog).
- **Edge-only requests** are the requests Ket never saw: 502s during a deploy, upstream connect errors, edge timeouts. `/requests` lists them with an "edge only" badge (§11.2), and they feed the `railway.http.errors_edge_only` counter on the service monitor.

### 10.3 Railway edge spans

- When `tracingStatus(environmentId)` says tracing is on for Ket's service, edge sync and the on-demand path also call `trace(environmentId, traceId: <trace id>, maxSpans: 64)` for kept traces whose trace id came from the edge's `traceparent` (`client_traced` with `railway.edge` set, 13 §12.2).
- Returned spans that are not Ket's own (component `edge`, and spans of other services auto-instrumented by Railway) are written to `otel_spans` with their `service_name` (`railway-edge` for the edge), the same trace id and `retention_days` of the kept trace, through the OTLP storage path of #235. The waterfall of #259 then shows them with no special case: the edge span is the parent of Ket's root, and a customer's app that called Ket over the public domain shows above it.
- Ket's own spans already exported to Railway (§16 idea 4) are skipped by span id.

**As built (#567):**

- `edge_http_logs.user_id` is a `UUID` (zero when unmatched) like `request_traces.user_id`, so DSR's `user_id` parameters match on every backend. The key is `edge_request_id` alone (CH sort key, DuckDB primary key, Doris Unique Key with merge-on-write and no partitioning): an edge-only row of Ket's own service sits in the instance env, and when its kept trace shows up in a later run the matched row (in the trace's env) replaces it. The sync's already-matched check is bounded to the window ± 1 h. DuckDB upserts it like the other versionless replacing tables. The table is `sql_exposed: true` but has no SQL-editor view yet, like `krm_samples`.
- The Ops are `railway_edge.http_log` (`GET /api/v1/environments/:env_id/railway/edge/:id`, by edge request id or `req_` id) and `railway_edge_settings.get` / `railway_edge_settings.update` (`/api/v1/orgs/:org_id/integrations/:id/railway/edge`), because Op names have two parts. The install config holds `edge_sync` (default `errors`), `edge_spans` (default on) and `edge_all_max_per_s` (default and max 500).
- The edge stream is the poller's `edge` stream (priority 7, every 60 s, one call per public tracked service). Its window starts at the last watermark minus 2 min (first run: the last 5 min, at most 1 h back). A log matched to a kept trace lands in that trace's env with its `request_id`, `user_id` and `retention_days`. An edge-only log of Ket's own service lands in the instance env, like env-less requests. One of another tracked service lands in that service's env. Both take the env's request trace TTL.
- `all` reads the window with the same paged `httpLogs` query, up to `edge_all_max_per_s` × the window (≤ 30 000 logs). A full page is cut there and the run is marked `sampled`. The subscription replaces this once its WebSocket transport is verified (§25).
- Imported spans get `scope_name = 'railway'` and the attribute `ket.source = railway`. `Ket.Traces.Read` reads `service_name = 'ket' OR scope_name = 'railway'`, starts the span window one edge queue time plus 60 s before the root, and adds the Railway ancestors of Ket's root to its subtree. `tracingStatus` is read at most every 10 min and cached in the install cursor. At most 20 traces get spans per run.

## 11. Request detail and waterfall

### 11.1 Detail (`/requests/$requestId`, extends #259)

- An **Edge** section in the header when `edge_kind` is set: edge region, replica (a chip linking to its node, §15), deployment, edge status next to Ket's status (a mismatch is highlighted: the client got the edge's status), total at the edge vs upstream vs Ket's duration, edge queue time, upstream address and errors, protocols (`downstream_proto` → `upstream_proto`), bytes, and "Open in Railway" (the service's observability URL **[verify the URL pattern]**).
- `request_traces.get` returns `edge: {http_log, spans_imported, source: "railway", fetched_at}`; `format: "tree"` adds one `edge` line above the root.

### 11.2 Waterfall and list

- Without Railway spans, the waterfall draws a synthetic **edge** bar from the HTTP log (`ket.synthetic = true`, never stored): from `ts − total_ms` (or `ts` when the log timestamp is the start **[verify]**) for `total_ms`, with a nested **upstream** segment of `upstream_ms` aligned to Ket's root, and the **queue** segment of `edge_queue_us` before it. With Railway spans (§10.3) the real spans replace the synthetic bar.
- `/requests` gains filters replica, replica region, edge region, edge status, "edge only", and columns replica and edge region (hidden by default). Edge-only rows open a detail with the HTTP log only.
- Flamegraph (#259) is unchanged: edge time is not CPU time and stays out of it.

**As built (#568).**

- The Edge section sits under the facts panel of `/requests/$requestId` (and `/admin/requests/$requestId`) when the trace has `edge_kind`: edge status next to Ket's status (a mismatch gets a warning: the client got the edge's status), at the edge / upstream / Ket / queue times as one stacked bar, edge region, replica (a chip; it links to the Nodes page once #572 adds replica nodes, until then plain), deployment, protocols, bytes, upstream address and errors, response details, and "Open in Railway". A trace with an edge id and no log shows "Edge log not available".
- "Open in Railway" opens the log's service in Railway's dashboard (`https://railway.com/project/<RAILWAY_PROJECT_ID>/service/<service_id>?environmentId=<RAILWAY_ENVIRONMENT_ID>`): `request_traces.get`'s `edge` gained `console_url`. A deep link to the filtered HTTP log view is not used: its URL pattern is still **[verify]**.
- The waterfall draws the synthetic edge bar (`railway.edge`, the log's region in its name), with `edge.queue` (`edge_queue_us`) and `edge.upstream` (`upstream_ms`) nested in it and Ket's root under upstream; bars are laid out from Ket's root start, not the log's timestamp, so clock skew between Railway and the node cannot move them. With imported Railway spans (`ket.source = railway`) the real spans are drawn instead. Synthetic and Railway spans get their own color ("Edge") and open in the span drawer like Ket's; the flamegraph shows Ket's spans only.
- `/requests` filters: replica region, edge region and replica (from the rows' values, or the URL), and two that read `edge_http_logs` through the new `railway_edge.list` (`railway_edge.list_instance` on `/admin/requests`): edge status (2xx–5xx) and "Edge only". With either set the list shows edge logs (edge status, total, upstream, region, replica, an "Edge only" badge); a matched row opens its request, an edge-only row opens a detail with the HTTP log only (`railway_edge.http_log`, `railway_edge.http_log_instance`). Columns replica and edge region are hidden by default. The edge filters show when a row came through an edge, an edge log exists in the range, or an edge filter is in the URL.

# Part D — Cluster, regions and scale

## 12. Auto clustering (ruling 4a)

### 12.1 Strategy

- `KET_CLUSTER_STRATEGY=railway` (a new value next to `gossip`, `k8s_dns`, `epmd`, 01 §7.1), chosen automatically when Railway is detected and `KET_CLUSTER_STRATEGY` is unset. Gossip (UDP multicast) does not cross Railway's WireGuard mesh **[verify]**, and libcluster's `DNSPoll` resolves A records only **[verify for libcluster 3.6.0]**, so Ket adds its own strategy module `Ket.Cluster.Railway` (a `Cluster.Strategy` behaviour under the existing libcluster supervisor).
- **Single-node backends.** The automatic choice is `none` when the app DB is a local SQLite file or the analytics backend is DuckDB (both refuse more than one node, 01 §5, 11 §6), and the Railway page shows why; setting `railway` explicitly with such a backend is refused at boot exactly as other strategies are (11 boot preflight).

### 12.2 Discovery

- Every 5 s (jittered ±1 s), `Ket.Cluster.Railway` resolves `RAILWAY_PRIVATE_DOMAIN` for AAAA and A records (`:inet_res`), turns each address into the node name `<basename>@<address>` (basename from this node's name, default `ket`), connects to the new ones and lets libcluster drop the gone ones.
- **Fallback peers** from the app DB: names in `ket_node_heartbeats` with a beat in the last 30 s and the same basename (the heartbeat name starts with the Erlang node, `Ket.Boot.Heartbeat.name/0`). This covers a DNS answer that lists only some replicas **[verify DNS behaviour]** and the seconds after a replica starts.
- With an API connection, `railway_replicas.list` compares Railway's running instances with `Node.list/0` and marks replicas `clustered`, `joining` (started < 60 s ago) or `not_clustered`; the last fires `railway.cluster` (§8.3).

### 12.3 Node names, distribution and the cookie

- **Name at boot.** `ket-entry` runs `ket railway node-name` (a `Ket.CLI` command, no VM boot of the server, unit-tested in Elixir) before starting the release when Railway is detected and `RELEASE_NODE` is unset. It lists the container's addresses and picks the one that `RAILWAY_PRIVATE_DOMAIN` resolves to (retrying for up to 30 s while DNS catches up), else the first address in the private ranges of §9.1; it prints `RELEASE_DISTRIBUTION=name`, `RELEASE_NODE=ket@<address>` and the distribution flags, which `ket-entry` exports.
- **Address family.** IPv4 when the private domain has an A record for this node (new environments), else IPv6 with `-proto_dist inet6_tcp` (`inet6_tls` when distribution TLS is on, 01 §7.1); IPv6 literals as node hosts are **[verify on OTP 29]**, with the fallback of a generated `/etc/hosts`-style name through a custom `-kernel inetrc` file mapping `r<replica id>.ket.internal` to the address.
- **Ports.** The distribution listener uses `KET_DIST_PORT` (default 9100 when the strategy is `railway`; `inet_dist_listen_min = max`), and epmd listens on 4369 on both families (`ERL_EPMD_ADDRESS` unset) **[verify that private networking allows these ports between replicas]**.
- **Cookie.** `KET_ERLANG_COOKIE` when set; otherwise, on Railway only, derived as base32(HMAC-SHA256(`KET_SECRET_KEY_BASE`, "ket-cluster:" ‖ `RAILWAY_ENVIRONMENT_ID` ‖ ":" ‖ `RAILWAY_SERVICE_ID`)) truncated to 32 characters. Replicas share the service's variables, so they agree; other environments and services never do.
- **Distribution TLS.** The private network is WireGuard-encrypted, so the `railway` strategy runs plain TCP distribution by default and keeps the 01 §7.1 TLS option when the admin provides certificates **(open default 6)**.

### 12.4 Joining, leaving and deploys

- Railway starts the new deployment's replicas before draining the old ones (`overlapSeconds`, `drainingSeconds`). Old and new replicas cluster together during the overlap, as a rolling upgrade under #126 does; the shard ring and role groups rebalance through the existing `:pg` monitors.
- On SIGTERM, Ket leaves the cluster after draining: it stops accepting on the public listener (the edge retries on another replica **[verify edge retry behaviour]**), flushes batchers and the WAL, then exits within `drainingSeconds` (§14.2 sets it to at least 30 s).

### 12.5 As built (Milestone I, #569)

- **Strategy choice** lives in `Ket.Config.from_env/2`: on Railway (`Ket.Cluster.Railway.detected?/1`) an unset `KET_CLUSTER_STRATEGY` becomes `railway`, or stays `none` with `cluster_strategy_note` ("clustering is off: …") when the app DB URL is `file:` or the backend is DuckDB; the note is logged at boot and returned by `railway_replicas.list`. Any strategy other than `none` with such a backend is refused at boot (11 boot preflight), not only `railway`.
- **libcluster 3.6.0's `DNSPoll` does resolve A and AAAA** (verified in its source); Ket keeps its own strategy for the heartbeat fallback, the jitter and partial answers. Both families resolve, but a node keeps only the answers of its own family (its node host is an IP literal), so a dual-stack environment does not try `ket@<IPv6>` for nodes named by IPv4. A node absent from both DNS and heartbeats for 3 polls in a row is disconnected (flapping answers never drop a live node); `Ket.Cluster.Railway.snapshot/0` is the last poll.
- **Cookie** is set on the node by the strategy at start (`Node.set_cookie/1`) as well as exported by `ket-entry`, so a release started without `ket-entry` still agrees with its replicas.
- **`ket-entry`** runs `ket railway node-name` for the server commands (`start`, `daemon`) and `ket railway node-name --client` (no fixed port, no DNS wait) for `rpc`, `remote`, `restart`, `stop`, `pid`, `eval` and every `Ket.CLI` command, so remote shells and `ket analytics freeze` reach the replica's node with the derived cookie. A failure logs one line and starts the node without clustering. Off Railway, `KET_DIST_PORT` alone fixes the server's port.
- **Node info** (`Ket.Cluster.NodeInfo`, the `:pg` group of §15) is built here: the facts are the group name, so `NodeInfo.all/0` is one ETS read. `railway_replicas.list` (`monitors:read`, the `monitors` resource as #551 registers it) merges it with the strategy's last poll: `clustered`, `joining` (found < 60 s ago, not connected) or `not_clustered` with the last connect error. Railway's instance list (instance status, `joining` from the instance start time) merges in when the API client of #563 is on the same branch; #572 adds the Nodes page rows.
- **IPv6 literal node names** (`ket@fd12::7` with `-proto_dist inet6_tcp`) are covered by an `:ipv6`-tagged peer test, excluded where the runner has no IPv6 loopback. Distribution TLS: an `ELIXIR_ERL_OPTIONS` asking for `inet_tls` becomes `inet6_tls` on IPv6.
- **Drain on SIGTERM** is #126's `Ket.Cluster.Drain` unchanged; a test drives the signal handler while writers append and proves every acknowledged WAL record survives the stop.

## 13. Multi-region (amends 01 §7.1)

- 01 §7.1 says "one region per install". On Railway, Ket's replicas may run in several regions and still form one cluster over the private network; the full mesh, the `:pg` groups and the shard ring are unchanged. The ≤ 64 node cap stays.
- **Role placement per region.** Instance setting `railway.region_roles` maps a region to a `KET_ROLES` value. At boot, a node with `KET_ROLES` unset and `RAILWAY_REPLICA_REGION` set reads its roles from the setting (app DB, before the role subtrees start); a region not in the map runs `all`. Changes apply on the next start of each replica; `railway_roles.update` offers "restart replicas now" (`deploymentRestart` **[schema]**).
- **Primary region.** `railway.primary_region` (default: the region of the replica that connected first, editable) is where the app DB should live. The scale dialog warns when another region would run `jobs` or `query` against a far-away database, and offers the preset "outside the primary region: `edge,api,ai,scripts`" (the hot paths that read ETS snapshots and write the WAL locally). The default stays `all` everywhere **(open default 7)**.
- Request traces and the Nodes page show the region of every replica (§15), so the latency from a far region to the database is visible per span (`db.*` spans of #257).

**As built (Milestone I, #570).** `Ket.Railway.Roles`.
- **Boot.** `Ket.Application` starts admin, Peep and `Ket.Boot` (repo, migrations, stored instance settings) first when `Roles.boot_region/2` gives a region (on Railway, `KET_ROLES` blank, `RAILWAY_REPLICA_REGION` set, an app DB that is not a local SQLite file, not DuckDB); `Roles.at_boot/2` reads the mapping, puts `roles` (with the implied `state`) and `roles_source` (`region` or `default`) into `config :ket, :boot`, and the rest (Oban depth poller, cluster, Railway, keys, jobs, role subtrees, public listener) starts with them. Elsewhere the one-shot start is unchanged; the Oban depth poller now starts after the repo on every node. An invalid stored value or an unreadable table runs `all` with a warning.
- **Values** are stored canonical (`all`, or role names in `KET_ROLES` order, validated by the `KET_ROLES` parser); `railway_roles.update` merges `region_roles` (null removes a region), sets `primary_region` (null: back to the default), and `preset: "edge"` maps `preset_regions` (default: Railway's four regions plus any mapped or running one) except the primary region to `edge,api,ai,scripts`; it needs a primary region.
- **Lockout guard** (review of #570): `railway_roles.update` refuses (`invalid_input`, reason `no_api` / `no_jobs`) a mapping under which no replica would run `api` or `jobs`: the regions Ket nodes run in (nodes with `KET_ROLES` keep their roles), else the primary region.
- **Primary region default.** The first `railway.connect` stores the connecting replica's region; until one is stored the view shows this replica's region with `primary_region_source: "this_node"`.
- **Warnings** (`Roles.warnings/3`, which #571's preview reuses) cover mapped regions and regions Ket nodes run in (`Ket.Cluster.NodeInfo`, which now carries `roles_source`); the view lists every node with `expected_roles` and `restart_needed` (null and false for nodes whose roles come from `KET_ROLES`).
- **Restart replicas now** looks up `serviceInstance.latestDeployment` through the instance connection before the transaction (refused with `conflict`, reason `not_connected` or `not_on_railway`, and nothing stored), then sends `deploymentRestart` after the change commits; the output says `requested` and a failed restart is logged. Ops paths: `GET`/`PATCH /api/v1/orgs/:org_id/admin/railway/roles` (instance-admin convention of #563), rest and MCP.
- The region-role editor in Instance settings → Railway and the scale dialog's warnings are #575's and #571's.

## 14. Scale from Ket (ruling 4b)

### 14.1 Ops and flow

- Instance settings → Railway → **Scale** shows the current layout (replicas per region from `ServiceInstance.numReplicas` and the environment config's `multiRegionConfig` **[verify where the API returns it]**), the running replicas with their cluster state, the regions available (`regions(projectId)`) and the plan's replica maximum.
- `railway_scale.preview {layout: {"<region>": n, …}}` returns the diff, the preflight result (§14.2), the role placement each region will get (§13), and an approximate cost change (the current per-replica cost from `estimatedUsage` × the replica delta, labelled approximate).
- `railway_scale.apply {layout, reason?}` writes a `railway_scale_changes` row (`rsc_`: `{connection, service, before, after, actor, reason, state: pending | applying | waiting | done | failed | rolled_back, deployment_id, error, started_at, finished_at}`), sends the change (`serviceInstanceUpdate(serviceId, environmentId, input: {multiRegionConfig})`, or `numReplicas` for a single region; through `environmentStageChanges` + `environmentPatchCommit` when the environment uses staged changes **[verify which path applies the change and whether a deploy is triggered]**), then watches the deployment until every new replica is `RUNNING` and clustered (§12.2), or fails after 10 minutes with the last Railway status.
- `railway_scale.rollback {rsc_id}` applies the `before` layout as a new change. `railway_scale.changes` lists the history. Every change is in the audit log.

### 14.2 Preflight (refusals and warnings)

Refused (with the reason and the fix):

- More than one replica in total while the app DB is a local SQLite file, the analytics backend is DuckDB, or `KET_STORAGE_URL` is a `file://` URL (each replica would have its own disk).
- A volume attached to Ket's service with more than one replica (Railway does not allow it, §3.7); the fix text explains moving the WAL to ephemeral disk (`KET_WAL_DIR` under the container) and objects to S3.
- More replicas than the plan allows; zero replicas for Ket's own service (Ket would stop itself mid-change).
- A layout whose replicas are fixed in config as code (`railway.json`, `railway.toml` or IaC) **[verify detection through `railwayConfigFile` and `resolvedFileConfig`]**: refused with "edit your config file" unless the admin ticks "apply anyway" (the next deploy may undo it).

Warned (applied after confirmation): `sleepApplication` on (a sleeping replica leaves the cluster), `drainingSeconds` < 30 (Ket offers to set it in the same change), a region running `jobs` or `query` outside the primary region (§13), a WAL on ephemeral disk (unflushed events on a killed replica are lost; batchers flush at least every second).

### 14.3 Who may scale

`instance:admin` only; scaling is refused for a project token that cannot write the service (the probe of §5.2 step 3). Scaling services other than Ket's is §16 idea 8.

### 14.4 As built (Milestone I, #571)

`Ket.Railway.Scale`, `Ket.Railway.ScaleChange` (`railway_scale_changes`, backed up with its `railway` install), the watch job `Ket.Railway.Jobs.ScaleWatch` (queue `integrations`), Ops under `/api/v1/orgs/:org_id/admin/railway/scale` (instance-admin convention of #563; `get` and `preview` read, `apply` and `rollback` write with `confirm: always`, `changes` paged; rest and MCP). `Ket.Railway.own_service/0` is the API target that `railway_roles.update`'s restart also uses.
- **Reads.** One `KetScaleState` query: the service instance (replicas, region, sleeping, draining and overlap seconds, `railwayConfigFile`, `usesConfigAsCode`, `resolvedFileConfig`, the latest deployment with its instances), the environment's config (`decryptVariables: false`) and volume instances, the project's `subscriptionType` and `regions`. The layout is the config's `services.<id>.deploy.multiRegionConfig` when present, else `numReplicas` in the service's region **[verify where the API returns it]**. Plan maximum from `subscriptionType` (free 1, trial 2, hobby 6, pro 42; anything else 50).
- **Preflight.** Refusals `no_change`, `zero_replicas`, `in_flight`, `plan_max`, `cluster_max` (64), `volume` (the API's volume instances or `RAILWAY_VOLUME_MOUNT_PATH`), `config_as_code` (a `propertyFileMapping` key naming `numReplicas` or `multiRegionConfig`; without a mapping, `usesConfigAsCode` **[verify the keys]**), `unknown_region`, and for more than one replica `Railway.preflight/1`'s `app_db`, `analytics_db`, `storage`. Warnings `sleeping`, `draining` (dropped with `set_draining`, which adds `drainingSeconds: 30` to the change), `far_region` (`Roles.warnings/3`), `wal`, and `config_as_code` when `force` is set. Apply needs `accept_warnings` when there are warnings (`conflict`, reason `confirm_warnings`). Each refusal and warning has an item `{check, region, message}`; the message says the fix.
- **Cost.** `estimatedUsage` of the project (CPU, memory, egress) at Railway's list prices, divided by Ket's current replicas, times the delta: `basis: "project"`, labelled approximate, null when the token cannot read usage. The units of `estimatedValue` are **[verify]**; #573's usage series replace this.
- **Apply path** (this row's choice; no live account to verify against): `path: "update"` (default) sends `serviceInstanceUpdate` with `numReplicas` when the service stays in its one region, else `multiRegionConfig` with removed regions as `null`; when neither a new deployment nor the new layout appears within 60 s, one `serviceInstanceRedeploy` rolls the replicas. `path: "staged"` sends one `environmentPatchCommit` with the patch `services.<id>.deploy.multiRegionConfig` (and `drainingSeconds`), which deploys; Ket never commits changes someone else staged, so `environmentStageChanges` is not used **[verify the patch shape]**.
- **Watch.** The job snoozes 10 s per step and survives the deployment replacing its node. `done` when the latest deployment's `RUNNING` instances per region equal the new layout and each is a clustered Ket node (`Ket.Cluster.NodeInfo`, matched by replica id, else by deployment and region); `failed` when a new deployment ends `FAILED`, `CRASHED`, `REMOVED` or `SKIPPED`, Railway answers a GraphQL error, or 10 minutes pass (the error carries the last deployment status and the running and clustered layouts). Transport errors and rate limits retry until the deadline. An open change older than 15 minutes (a watch lost with its node) no longer blocks a new one.
- **Finish.** An audit row `railway_scale.finished` (actor `system`), `rolled_back` on the change a finished rollback undid, and the telemetry event `[:ket, :railway, :scale, :finished]` with the change: the hook family **railway.scaleApplied** (#565) attaches there. Autoscale (#574) calls `Scale.apply_layout/4` with its own actor; other tracked services behind `allow_writes` (#574) reuse `Scale.preview/3` and `create/3` with that service's target. The Scale view (#575) reads `railway_scale.get`.

## 15. Per-replica view (ruling 4c)

- **Nodes page.** Railway services are groups (`group_key`); Ket's service group lists one node per replica: the monitor `ket@<hostname>` with the region badge and flag, the Erlang node name, roles, cluster state, deployment id and age, the Railway instance status, and the Railway metrics charts next to KRM and `SelfReport` charts when the self-monitor runs. Other services list their replicas the same way, without the Ket-only fields. A service row shows the sum series and the replica count.
- **Node info registry.** Each node publishes `{replica_id, region, deployment_id, roles}` in a `:pg` group (`Ket.Cluster.join_group/2`), so any node maps an Erlang node to its replica without an API call; `railway_replicas.list` merges it with Railway's instance list.
- **Request traces.** `request_traces.node` (existing) plus `replica_id` and `replica_region` (§9.2) make every trace point at its replica; the detail's replica chip opens the node; `/requests` filters by replica and region; the waterfall labels cross-node spans (shard owner calls, 13 §13.2) with the other node's replica and region.

### 15.1 As built (Milestone I, #572)

- **Node info** (`Ket.Cluster.NodeInfo`, #569) also publishes `hostname` and `started_ms`. `Ket.Railway.Monitors.cluster_nodes/0` turns the group into the poller's adoption candidates (the nodes with a replica id or region), so the poller on any node adopts every replica of Ket's service, not only its own; it falls back to `local_nodes/0` while the group is empty. An adopted monitor keeps the node's Erlang name and roles in `platform_ref` (`node`, `roles`).
- **Self-monitor adoption the other way round:** `Ket.Krm.Self.ensure_monitor/3` (what `krm_self.enable` runs on each node) renames the poller's `rw.<service>.<id>` replica monitor whose `platform_ref.replica_id` is this node's `RAILWAY_REPLICA_ID` to `ket@<hostname>` and marks it `self`, instead of creating a second monitor. The region-and-start-time fallback stays with the poller.
- **`railway_replicas.list`** merges Railway's instance list as the poller last stored it on Ket's replica monitors (`Monitors.own_replicas/1`, no API call): rows gain `hostname`, `monitor_id`, `monitor_name` and `railway_status`, and a running replica no node answers for is listed with `node: null` and `via: ["railway"]` (`joining` for its first minute, then `not_clustered`). This is the data the `railway.cluster` alert metric (§8.3) will read; the metric itself is not built here.
- **`krm_monitors.list`** takes `hide_retired` (ignored when `state` is given); the Nodes page sends it, and the state filter has `Retired`.
- **Nodes page:** with Railway monitors in the list, rows group under "Machines" and "Railway"; each service is a sum row (service name, replica count, CPU and memory as the summed usage ÷ summed limit) followed by its replicas (Ket's `ket@` replicas first) with the columns Region (city name, region id on hover), Erlang node, Roles (`all` for every role), Cluster (Ket's replicas: clustered, joining, not clustered with the connect error on hover) and Instance (Railway's status; deployment and start on hover). Railway rows' sparklines are `container.*` usage ÷ `railway.*.limit` from the live stream. Grouping is client-side over the loaded pages (100 monitors a page).
- **Request traces:** a span recorded by `Ket.Trace.child/2` in a process on another node (shard owner calls) carries `ket.node`, `ket.replica_id` and `ket.replica_region` (`Ket.Trace.on_node/2`); the request waterfall shows a chip with the region and the replica's short id on such spans. The `request_traces` columns `replica_id` and `replica_region` and the `/requests` filters are #566/#568's.
- **Not built here** (their rows): the "Railway service" board template and Grafana dashboards (#565), the region badges' flags (no flag glyphs on Windows browsers; the city name is shown), the replica chip in the request header (#568), the `railway.cluster` alert metric (#565).

# Part E — Common

## 16. Other ideas (beyond the rulings)

Each is **included by default** (owner rule: features default yes) unless marked otherwise.

1. **Deploy events.** The `railway` kind's inbound endpoint (12 §2.2) receives Railway webhooks for the project, authenticated by a random secret custom header (Railway does not sign payloads) and registered for the admin with `notificationRuleCreate` **[verify that notification rules carry webhook channels and custom headers]**; the poller's deployments stream is the fallback when no webhook is registered. Events become annotations (#431: "Deploy `api` 3f2a1c… succeeded"), the `railway.deploy` alert metric, and the hook family **railway.deployChanged** (§18). Included.
2. **Usage and cost.** `estimatedUsage` and `usage` per project (and workspace with a bearer token) hourly into `railway.cost.estimated` and `railway.usage.*` series on the service monitors and a project monitor; a cost card on the Railway page; the `railway.cost` alert metric ("estimated month > $X"). Included.
3. **Railway logs import.** Deploy logs (and optionally build logs) of tracked services into `otel_logs` with `source = 'railway'` and the replica labels, through `deploymentLogs` paging or the `environmentLogs` subscription **[verify]**; off by default per service (volume), one toggle. Logs pass the env's PII policy at ingest. Included (off by default).
4. **Ket's own telemetry to Railway.** When Railway tracing is on, Ket's own traces (#125) default to Railway's OTLP receiver (§4), and an `otlp` integration preset "Railway tracing" exports kept request traces there (#401 path) so Railway's trace view shows Ket's spans. Traces only (the receiver accepts no logs or metrics). Included.
5. **Recommended settings.** `railway_settings.check` compares Ket's service with the recommended values (healthcheck path `/_health/ready` on the public port (§4), `drainingSeconds` ≥ 30, `overlapSeconds` ≥ 20, `restartPolicyType` `ALWAYS`, `sleepApplication` off, no volume when replicas > 1, tracing on); `railway_settings.apply_recommended` applies the chosen ones in one `serviceInstanceUpdate`. Included.
6. **Vertical limits.** `railway_limits.update {vcpus, memory_gb}` through `serviceInstanceLimitsUpdate` **[schema]**, with the replica and plan limits shown. Included.
7. **Horizontal autoscaling by Ket.** Railway autoscales vertically only; Ket adds rules on any KRM or Railway metric (`railway_autoscale.*`): `{metric query, scale_out_above, scale_in_below, for_s, min, max, step, cooldown_s ≥ 300, regions}` and time schedules ("4 replicas 08:00–20:00 Europe/Rome, else 2"), evaluated by the alert engine's minute loop, applied through §14 with the same preflight, never below 1 or above the plan maximum, every action an `rsc_` row and an audit entry. Off by default. Included.
8. **Scaling other tracked services.** The same Scale view for any tracked service when the install has `allow_writes` for it (`integrations:admin`), e.g. the customer's app. Included (writes off per service by default).
9. **Volume watch.** Volume usage, size and utilization series (§7.2) with the shipped 85 % rule; "grow volume" links to Railway (Ket does not resize). Included.
10. **Edge-only errors.** §10.2 `errors` mode: requests that never reached Ket shown in `/requests`. Included (on).
11. **RailQL as a data source.** The `railway` kind also gets `data_source` (12 §7.2): `integrations.query` runs a RailQL query in an environment for insights and the SQL editor's federated sources. Preview API; off by default. Included.
12. **Sign in with Railway.** The connect flow offers OAuth when the admin registers a Railway OAuth app (client id and secret in the vault; redirect `KET_PUBLIC_URL` + `/oauth/railway/callback`) **[verify the scopes for metrics, logs and service updates]**. Included (shown only when configured).
13. **`ket doctor` and the cluster troubleshooter.** `ket doctor` gains Railway checks (detection, private DNS answer, peers reachable on the distribution port, cookie agreement, single-node backends with replicas). The Railway page's cluster panel shows, for a replica that does not join, the last DNS answer and connection error, and Railway's `dnsQueryLogs` and `networkFlowLogs` for that replica **[schema]** when the token can read them. Included.
14. **Railway services in the agent.** The dashboard agent and MCP get the Railway Ops with the usual exposure, so "why did replica 3 restart" reads deployments, instance statuses and metrics. Included (no new code beyond the Ops).
15. **Railway template and deploy button.** Owner addition: designed in §28, built later (#578).
16. **Other platforms** (Fly.io, Render, Kubernetes APIs) on the same `platform_*` capabilities and `edge_*` columns. **Not included**: each needs its own research and ruling.

**As built (#573, Milestone I; ideas 1–6 and 9).** Seams for the rows not built here are named at the end.

- **Deploy events** (`Ket.Railway.Deploys`). The `railway` kind declares `meta.inbound` with the existing `bearer` scheme (a new scheme would need a table rebuild of the endpoints' CHECK): `railway_events.register` (`integrations:admin`) creates the endpoint when an install made before #573 lacks one (`Ket.Integrations.ensure_inbound/1`), calls `notificationRuleCreate` (workspace, project, eight `Deployment.*` event types **[verify]**, one webhook channel with `Authorization: Bearer <endpoint secret>` as a custom header **[verify the channel shape]**) in `prepare/3` and keeps `events_rule_id` in the install's config; registering again (after an inbound secret rotation) deletes the replaced rule with `notificationRuleDelete` **[verify]**, best effort, and deleting the install leaves the rule at Railway (401s until removed there). A missing or wrong secret is 401 at the edge. `Ket.Railway.Kind.receive/3` parses the documented `{type, details, resource}` and the older flat shape. The poller's fallback reuses the `instances` stream (its `latestDeployment` now selects `meta`): a deployment or status the cursor did not hold is an event, with no extra API call (no separate deployments stream). One event per deployment and status, deduplicated on the deploy annotation's `status:<S>` tag (`source_ref` `railway:<deployment>`): the annotation ("Deploy ket 3f2a1c9 failed", tags `railway`, `status:…`, `service:…`), the webhook events `railway.deploy_changed` (always), `railway.deploy_failed` (FAILED, CRASHED) and `railway.deploy_succeeded` (SUCCESS; each with its own dedupe key; object `id` = the service id, so the alert subject is the service), and the hook family `railway.deployChanged` (index 45; sync and `.background` both dispatched, the sync one off the caller's process (never holding the webhook request or the poll loop), its result ignored and waited for at most 30 s; script global `railway`, interface `Ket.RailwayHooksApi`, leaving `RailwayApi` to `utils.railway`, #565). The §8.3 metric `railway.deploy` is the event metric **`railway.deploy_failed`** (recovery `railway.deploy_succeeded`), seeded disabled as "Railway deploy failed".
- **Usage and cost** (`Ket.Railway.Usage`, stream `usage`, priority 6, hourly, one `KetUsage` call per project; a token without usage access skips it). Railway answers quantities, not money, so `Mapping.usage/4` prices them with Ket's table of Railway's list prices **[verify]** (vCPU $20 and memory $10 per month-unit, egress $0.05/GB, volume and backup $0.15/GB-month; plan credits not applied). Series: `railway.usage` (label `railway.measurement`) and `railway.cost.current` per tracked service on its service monitor; project totals `railway.cost.current`, `railway.cost.estimated`, `railway.usage.estimated` on the anchor service monitor (Ket's own, else the first tracked) with `railway.scope = project` instead of a separate project monitor. The summary per project lives in the install's cursor (`usage`) and backs `railway_usage.get` (`refresh: true` reads now) and the threshold metric **`railway.cost`** (source `railway`, labels `connection`, `project`). The cost card is the dashboard's (#575).
- **Log import** (`Ket.Railway.Logs`, stream `logs`, priority 8, every minute, only for services with `logs` / `build_logs` on through `railway_services.update`): `deploymentLogs` of the latest deployment from a watermark (10 min back at first sight, then 5 min behind now), pages of 500, at most 5 a run (a full page inside one millisecond moves the next read 1 ms past it, dropping that millisecond's remaining lines, instead of re-reading it forever); `buildLogs` from the start until the build is over and a read is short. Pages go through `Ket.Otel.Import.write/6` (new `source` option) as OTLP/JSON with `source = 'railway'`, so normalization, the env's PII policy, `integration_id` and the anti-join dedupe are the importer's; `environmentLogs` subscriptions are not used.
- **Tracing** (`Ket.Railway.tracing_preset/3`, Op `railway_tracing.preset`, `integrations:write`): an `otlp` install `railway-tracing` with the detected `OTEL_EXPORTER_OTLP_ENDPOINT`, `http/protobuf`, signals `request_traces`, `script_spans`, `ai_spans`, and `OTEL_EXPORTER_OTLP_HEADERS` (now read by `Env`, dropped from `railway.status`) as its `headers` credential; refused with `no_tracing` when tracing is off and no endpoint is given. Ket's own traces to the receiver were already §4's `telemetry_otlp` adaptation.
- **Settings and limits** (`Ket.Railway.Settings`; `railway_settings.check` reads `serviceInstance` and the volumes, also for a tracked `service_id`; `apply_recommended` and `railway_limits.update` act on Ket's own service only, through the instance connection, in `prepare/3`, one `serviceInstanceUpdate` / `serviceInstanceLimitsUpdate`). The volume check is shown, never applied. `railway_settings.check` routes under `/api/v1/orgs/:org_id/admin/railway/settings`, like the other instance Ops.
- **Deployments** (`railway_deployments.list`): live from Railway, paged with Railway's cursor as `after`, `events: true` adds `deploymentEvents` steps.
- **Seams not built here**: the other hook families, `utils.railway`, the `railway.budget` and `railway.cluster` alert metrics and the other shipped rules (#565); settings and limits for other services behind `allow_writes` (§16 idea 8, #574); the usage and cost card and the recommended-settings panel, which need the Railway settings page (#575, built on `railway_usage.get` and `railway_settings.*`); RailQL, OAuth and the cluster troubleshooter (#574).

**As built (#574, Milestone I; ideas 7, 8 and 11–13).**

- **Autoscale** (`Ket.Railway.Autoscale`, table `railway_autoscale_rules` keyed by the install and a name, no id prefix, backup class `{:via, integration_id}`; at most 20 rules per install, off until `enabled`). A `metric` rule reads `krm_metrics` through `Ket.Krm.Read.query/2` at one-minute steps (`metric`, `agg`, `combine` across the matching series `avg|max|min|sum`, `monitor_id` defaulting to the service's Railway monitor, else the `railway.service_id` label, and `labels` filters); it scales out (in) by `step` per region when every minute of the last `for_s` (60..3600 s, default 300) is above `scale_out_above` (below `scale_in_below`) and the newest point is at most 3 minutes old, otherwise `no_data` or `hold`. A `schedule` rule (`timezone`, `default`, `windows` of `{days, from, to, replicas}`, overnight windows wrap) sets each region to the replicas in force and calls Railway only when its target moves or its last read is 15 minutes old. Bounds per region: `min` ≥ 1, `max` ≤ 64 (the plan maximum stays the preflight's; as built: a metric rule with `scale_out_above` must set `max`); `regions` empty means the service's regions now, and scaling in never adds a region. Order of a tick: signal, schedule quiet check, the target (`Ket.Railway.service_target/2`), a change in flight (`in_flight`), `cooldown_s` (≥ 300, default 600, counted from the newest action of any rule on the same service so two rules cannot flap it), then the layout and `Scale.apply_layout/4` with actor `railway_autoscale:<name>` and `accept_warnings` (the admin enabled the rule); a refusal is kept as `refused` in `last_evaluation`, never retried until the next tick. Each action is an `rsc_` change and an audit row `railway_autoscale.action` (actor `system`). `Ket.Railway.Jobs.Autoscale` runs every minute on queue `integrations` (crontab `* * * * *`). `railway_autoscale.evaluate` replays a rule over the last hour from the layout now (or `layout`) and sends nothing; decisions are `scale_out`, `scale_in`, `schedule`, `hold`, `no_data`, `cooldown`, `in_flight`, `refused`, `error`.
- **Other services** (idea 8). `railway_services.track/update` take `allow_writes` (default false; setting it needs `integrations:admin`, else `forbidden`). `railway_scale.get/preview/apply/rollback/changes`, `railway_settings.apply_recommended`, `railway_limits.update` and the autoscale rules take `service_id`: a tracked service is read freely, written only with `allow_writes` (`conflict`, reason `writes_off`). The scale path skips what concerns only Ket's nodes for another service (single-node backends, storage and WAL, the 64-node cluster limit, far-region warnings, role placement); its change is `done` once the new replicas run, `clustered` is null. These Ops keep `instance:admin`; only turning `allow_writes` on needs `integrations:admin`.
- **RailQL** (idea 11, `Ket.Railway.RailQL`): the `railway` kind gains `data_source` and `query/3`; `integrations.query` sends `railqlQuery` with the text as a variable (`query` ≤ 4 000 chars, `environment_id`, `workspace_id`, `from`/`to` in ms or ISO 8601, default the last hour, `step_s`, `rows` `{older, cursor, columns}`) and answers `kind: series` (`unit`, `step_s`, `timestamps`, `series` of `labels`/`values`, `warnings`) or `kind: rows` (`columns`, `rows`, `display`, `cursor`, `more`). Off until the install's `config.railql` is true. `Ket.Railway.GQL` gained inline fragments (`{:on, type, selections}`) checked against the snapshot's `possibleTypes`; the RailQL result types were added to `priv/railway/schema.json` by hand from Railway's docs (**[verify]** with `scripts/railway-schema.mjs`, which now records `possibleTypes`).
- **Sign in with Railway** (idea 12, `Ket.Railway.OAuth`): Ops `railway_oauth.get` / `update` (client id, secret sealed with `Ket.Vault` in instance setting `railway.oauth_client`, scopes, default `openid email offline_access workspace:viewer project:member` **[verify]**) and `railway_oauth.start` / `complete`. Discovery at the API origin's `/oauth/.well-known/openid-configuration` (token endpoint must be on the API host), PKCE S256, a hashed `state` good for 10 minutes bound to the admin and org (`railway.oauth_pending`, at most 20 live), client secret basic at the token endpoint, then the token check and `Ket.Railway.connect/4` as with a pasted token (`config.oauth`, `token_expires_at`, credential `refresh_token`). `GET /oauth/railway/callback` (`KetWeb.RailwayOAuth`) runs `railway_oauth.complete` as the session's admin and redirects to `/?railway=connected` or `/?railway_error=<code>`. `Ket.Railway.Jobs.OAuthRefresh` (every 5 minutes) renews tokens expiring within 15 minutes and keeps a rotated refresh token. The ID token is not used, so it is not validated.
- **Doctor and troubleshooter** (idea 13): `Ket.Cluster.Doctor.railway/3` (detection, strategy, private DNS, the other replicas on the distribution port and epmd, cookie agreement, single-node backends with replicas) is added to `ket doctor`'s online checks on Railway and to `railway_cluster.diagnose`, which also returns the strategy's last poll, Ket's replicas with their cluster state and, for up to 5 running but unclustered replicas (or `replica_id`), the newest 50 `dnsQueryLogs` and `networkFlowLogs` rows (**[verify the filter semantics]**; a token that cannot read them sets `logs_error`).
- **Seams not built here**: the dashboard for all of the above (autoscale rules, the Scale view for other services, the RailQL source in the SQL editor and insights, the Sign in with Railway button and the `?railway=` outcome, the cluster panel) is #575's.

## 17. Ops

All are in the Op registry (REST, MCP, the agent's tools, scripts through the Op bridge), R-3. Instance-level Ops are under `/api/v1/admin/railway`; install-level Ops under `/api/v1/orgs/:org_id/integrations/:id/railway`.

| Op | Permission | What |
|---|---|---|
| `railway.status` | `instance:admin` | §4: detection, adaptations, strategy, peers, connection, preflight |
| `railway.token_check` | `instance:admin` (`integrations:admin` for other installs) | §5.2 step 3; `rest` and MCP, the token is never echoed |
| `railway.connect` | `instance:admin` | §5.2 step 5; `rest`-only (carries a token) |
| `railway_services.list`, `railway_services.track`, `railway_services.untrack`, `railway_services.update` | `monitors:read` / `monitors:write` | §6.1 |
| `railway_metrics.backfill`, `railway_metrics.streams` | `monitors:write` / `monitors:read` | §7.4; stream intervals, watermarks, throttling |
| `railway_replicas.list` | `monitors:read` | replicas with status, region, node, roles and cluster state (§12.2, §15) |
| `railway_edge.http_log` | `analytics:read` | one HTTP log by edge or Ket request id (§10.2); masked without `pii:read` |
| `railway_edge.list`, `railway_edge.list_instance`, `railway_edge.http_log_instance` | `analytics:read` / `instance:admin` | **Added (#568).** stored edge HTTP logs of an env (or Ket's env-less ones), filters `edge_only`, `status`, `status_class`, `edge_region`, `replica_id`, `deployment_id`, `service_id` (§11.2); one env-less log |
| `railway_edge.settings.get`, `railway_edge.settings.update` | `analytics:read` / `instance:admin` | edge sync mode per install (§10.2) |
| `railway_scale.get`, `railway_scale.preview`, `railway_scale.apply`, `railway_scale.rollback`, `railway_scale.changes` | `instance:admin` (`integrations:admin` for other services, §16 idea 8) | §14 |
| `railway_roles.get`, `railway_roles.update` | `instance:admin` | §13 region roles and the primary region |
| `railway_settings.check`, `railway_settings.apply_recommended` | `instance:admin` | §16 idea 5 |
| `railway_limits.update` | `instance:admin` | §16 idea 6 |
| `railway_autoscale.list/get/create/update/delete`, `railway_autoscale.evaluate` | `instance:admin` | §16 idea 7; `evaluate` is a dry run on the last hour |
| `railway_deployments.list` | `monitors:read` | deployments of tracked services with statuses and events |
| `railway_usage.get` | `monitors:read` | §16 idea 2 |
| `railway_events.register` **[added #573]** | `integrations:admin` | §16 idea 1: the `notificationRuleCreate` registration |
| `railway_tracing.preset` **[added #573]** | `integrations:write` | §16 idea 4: the "Railway tracing" `otlp` install |
| `railway_cluster.diagnose` | `instance:admin` | §16 idea 13 |
| `railway_oauth.get`, `railway_oauth.update`, `railway_oauth.start`, `railway_oauth.complete` **[added #574]** | `instance:admin` | §16 idea 12: the OAuth app (secret write-only) and the flow; `update`, `start` and `complete` are `rest`-only |
| `integrations.*` (existing) | existing | the `railway` kind's install, health, credentials, inbound endpoint, `integrations.query` for RailQL |
| `request_traces.get` (extended) | existing | the `edge` field (§11.1) |
| `alert_rules.metrics` (extended) | existing | §8.3 |

## 18. Scripts and hooks

### 18.1 `utils.railway`

Capability `railway: "read" | "admin"` (`read` is included in `capabilities("all")`, R-26; `admin` must be granted by name because it changes the deployment):

```ts nocheck planned script API (R-46): lands in packages/script-types/index.d.ts and the 03 §7 block with #565
interface RailwayReplica {
  id: string; service: string; region: string; deploymentId: string;
  status: "INITIALIZING" | "RUNNING" | "RESTARTING" | "CRASHED" | "EXITED" | "UNRESPONSIVE" | "STOPPED" | "REMOVING" | "REMOVED";
  node: string | null; clustered: boolean | null; monitor: string;
}
interface RailwayLayout { readonly [region: string]: number }
interface RailwayScaleChange { id: string; state: "pending" | "applying" | "waiting" | "done" | "failed" | "rolled_back"; before: RailwayLayout; after: RailwayLayout; error: string | null }
interface RailwayEdgeLog {
  requestId: string; ts: EpochMs; method: string; path: string; status: number; totalMs: number; upstreamMs: number;
  edgeRegion: string; replicaId: string; upstreamErrors: string | null; edgeOnly: boolean;
}
interface RailwayApi {
  status(): Promise<{ detected: boolean; connected: boolean; project: string | null; environment: string | null; service: string | null; region: string | null; strategy: string }>;
  replicas(q?: { service?: string }): Promise<ReadonlyArray<RailwayReplica>>;
  edgeLog(requestId: string): Promise<RailwayEdgeLog | null>;
  scale: {
    get(q?: { service?: string }): Promise<{ layout: RailwayLayout; max: number | null }>;
    preview(layout: RailwayLayout, q?: { service?: string }): Promise<{ ok: boolean; refusals: ReadonlyArray<string>; warnings: ReadonlyArray<string> }>;
    apply(layout: RailwayLayout, q?: { service?: string; reason?: string }): Promise<RailwayScaleChange>;
  };
}
interface Utils { railway: RailwayApi }
interface Capabilities { railway?: "read" | "admin" }
```

Metrics are read through `utils.metrics` (26 §15.2) with the Railway names and labels.

### 18.2 Hook families (roles per R-36; added to `HookCatalog`, `hooks.json`, `index.d.ts` and 03 §6.2 by #565)

| Family | Role | Keyed | Sync | What |
|---|---|---|---|---|
| **railway.deployChanged** | trigger | no | `.background` | a tracked service's deployment changed status (with the previous status, commit, author) |
| **railway.replicasChanged** | trigger | no | `.background` | a replica of a tracked service appeared, changed status or was retired; for Ket's service also when it joined or left the cluster |
| **railway.scaleApplied** | trigger | no | `.background` | a scale change finished (`done`, `failed`, `rolled_back`), manual or autoscale |

**As built (#565, Milestone I).** `utils.railway` is in `runtime/script-api` and `index.d.ts` as sketched; the capability `railway: "read" | "admin"` gates the reads and the scale apply, and `capabilities("all")` grants `read` only. `status()` and `replicas()` are bridge handlers of `Ket.Railway.Script` (the Railway Ops are `instance:admin`, which a script actor never holds), scoped to the invocation's env; `edgeLog()` calls `railway_edge.http_log` (#567) and answers null on `not_found`; `scale.get/preview/apply` answer `unavailable` until #571 swaps in its handlers (apply already needs `railway: "admin"`). The hook families are `HookCatalog` indexes 48–50 with ctx types `RailwayDeployContext`, `RailwayReplicaContext`, `RailwayScaleContext` and the global `railway`; `Ket.Railway.Hooks` fires `railway.deployChanged` from the instances stream (id or status changed since the last run; the first sight only records; `commit`, `author`, `message`, `branch` from the deployment's `meta`, now selected by `KetInstances`) and `railway.replicasChanged` from `Monitors.sync_replicas/5` (`appeared`, `status`, `retired`). Seams: `Hooks.replicas_changed/5` with `joined`/`left` for the cluster strategy (#569), `Hooks.scale_applied/4` for the scale path (#571), `Hooks.deploy_changed/4` for the inbound deploy webhook (#573).

## 19. Data model summary

**Analytics (ClickHouse, DuckDB and Doris; parity per 11 §4):**

| Table | Change | DSR |
|---|---|---|
| `krm_samples`, `krm_rollups`, `krm_series` | none (Railway series under Railway monitors) | exempt (`no_subject`), unchanged |
| `request_traces` | new columns `edge_kind`, `edge_request_id`, `edge_region`, `edge_queue_us`, `replica_id`, `replica_region`, `deployment_id` (§9.2) | unchanged (`subject_columns=user_id,distinct_id`) |
| `edge_http_logs` | new (§10.1) | `subject_columns=user_id` plus erasure by matched `request_id` |
| `otel_spans` | Railway edge and service spans (§10.3) | existing |
| `otel_logs` | `source = 'railway'` rows (§16 idea 3) | existing |

**App DB (Postgres, SQLite, Turso; adapter-neutral per 01 §5.3):**

| Table | Id | Notes |
|---|---|---|
| `krm_monitors` | `krm_` | new columns `platform`, `platform_ref`, `group_key`; state `retired` (§6.2) |
| `railway_scale_changes` | `rsc_` | §14.1, also autoscale actions |
| `railway_autoscale_rules` | (rows keyed by the install and a name) | §16 idea 7 |
| `integrations` | `int_` | kind `railway`; config holds tracked services, mapping, poll and edge settings; cursors in `cursor` |
| settings | | instance `railway.connection_id`, `railway.region_roles`, `railway.primary_region`, `railway.budget_share`, `railway.retired_keep`, `railway.oauth_client`, `railway.oauth_pending` (#574) |

**WAL:** new record kind `edge_http_log` (§10.1). **Object storage:** none.

## 20. Permissions

- No new permission resource. Instance-level Railway features (connect, scale, roles, recommended settings, limits, autoscale, cluster diagnosis) need `instance:admin`; tracked services and replica monitors use `monitors` (26 §23); metrics, traces and edge logs use `analytics:read` (masked without `pii:read`); other installs use `integrations`.
- The Railway token is integration credentials (vault, write-only, never returned, never given to a model); `secrets:reveal` does not reveal it either (re-enter to change).

## 21. Configuration (registered in 01 §10.4)

| Var | Default | Meaning |
|---|---|---|
| `KET_RAILWAY` | `auto` | `auto` detects Railway from `RAILWAY_*`; `off` disables detection and every adaptation of §4 |
| `KET_RAILWAY_TOKEN` | — | bootstrap token stored as the instance connection on first boot (§5.2); env or `KET_SECRETS_DIR` |
| `KET_RAILWAY_API_URL` | `https://backboard.railway.com/graphql/v2` | the GraphQL endpoint (tests point it at the fake) |
| `KET_DIST_PORT` | — (OTP default range); 9100 with the `railway` strategy | fixed Erlang distribution port (§12.3) |
| `KET_CLUSTER_STRATEGY` (extended) | `none`; `railway` when detected and allowed | adds the value `railway` (§12.1) |

## 22. Privacy and security

- The token never leaves the vault except in the `Ket.Railway.Client` request header; the client refuses any URL but `KET_RAILWAY_API_URL` (no redirects followed) and logs queries without variables that carry ids of end users (request ids are not personal data; IPs in HTTP logs are).
- `edge_http_logs.ip` follows the env's `ip_mode`, user agents are kept like `request_traces.user_agent`, and erasure covers both (§10.1). Edge-only rows have no subject and expire with the request trace TTL.
- The `railway` proxy preset trusts edge headers only from non-private peers (§9.1), so a service in the same project cannot forge request ids, client IPs or edge timing.
- The derived cluster cookie (§12.3) depends on `KET_SECRET_KEY_BASE`; rotating that secret changes the cookie, so all replicas must restart together (the doc says so; a rolling restart splits the cluster in two for the overlap).
- Scaling and settings writes are audited with the actor, the before and after values, and the Railway deployment id.

## 23. Limits (defaults; env or instance settings)

| Area | Limit |
|---|---|
| Connections | ≤ 10 `railway` installs per org; one instance connection |
| Tracked services | ≤ 50 per install; replica monitors: retired ones deleted after 30 days |
| Polling | streams ≥ 30 s; `sampleRateSeconds` 10..300 (default 30); background share of the token's hourly limit 50 % |
| Backfill | ≤ 30 days (Railway's metric retention), 6-hour chunks |
| Edge sync | ≤ 50 request ids per query; on-demand fetch once per trace (60 s negative cache); `all` mode ≤ 500 logs/s per install, then sampled |
| Edge spans | ≤ 64 per trace imported |
| Scale | ≤ the plan maximum and ≤ 64 cluster nodes; one change in flight per service; apply waits ≤ 10 min |
| Autoscale | cooldown ≥ 5 min, ≤ 20 rules per install |

## 24. Dashboard (08, `apps/web/DESIGN.md`)

- **Banner and connect dialog** (§5.2): token kinds with a recommendation, the check result as a capability list (can read metrics, HTTP logs, traces; can scale), service picker with env mapping, edge sync mode.
- **Instance settings → Railway:** connection state and token kind, budget use and throttling, tracked services (add, remove, intervals, backfill), cluster panel (strategy, peers, replicas with cluster state, troubleshooter), **Scale** (layout editor per region with steppers, preview with refusals and warnings, apply with progress through the deployment and cluster join, history with rollback), region roles and primary region, recommended settings with apply, limits, autoscale rules, usage and cost.
- **Nodes:** Railway service groups, replica rows with region badges, Ket-only fields on Ket's replicas (§15); "Railway service" board template.
- **Requests:** the Edge section, synthetic or real edge bars, replica and region filters, edge-only rows (§11).
- **Constraints:** no page descriptions or "coming later" copy (owner rule). Vitest with the mocked API; Playwright screenshot reviews light and dark at 1280 and 1024; `break-ui` worst-case data (long service names, 42 replicas in 4 regions, a cluster with half the replicas not joined).

**As built (#575, Milestone I).** Instance admin → **Railway** at `/admin/railway` with tabs Overview, Services, Cluster, Scale and Autoscale (`apps/web/src/components/railway/*`, helpers in `src/lib/railway.ts`). Decisions:

- **Where it shows.** The admin nav item appears only when `railway.status` says detected or a connection exists; off Railway the page says so in one line. Without a connection only the Overview tab shows (the others read Railway through the install). The banner sits on the env overview (`ViewPage` gained a `banner` slot) and on the Overview tab, for `instance:admin` only.
- **Connect order.** Token kinds → `railway.token_check` (capability list) → env for Ket's metrics and edge sync → `railway.connect` → service picker. The picker comes after connecting because `railway_services.list` needs the install; it tracks each picked service with `railway_services.track` and its env. The dialog stays mounted while the status refetch removes the banner. Edge sync, budget share and RailQL are edited later through `integrations.update` config. Sign in with Railway shows when an OAuth app is registered; its callback (`/?railway=connected` or `/?railway_error=`) is forwarded from `/` to `/admin/railway`, which toasts the outcome.
- **Scale.** The editor lists every Railway region (in-use first) with steppers clamped to 0..64 and the plan maximum; Apply stays disabled until a preview of the same layout has no refusals and its warnings are accepted (`accept_warnings`). An in-flight change polls `railway_scale.get` every 3 s and shows send → replicas running → joined the cluster (no join step for other services). History rows that finished `done` offer a rollback. Other services appear in the service picker only when tracked with `allow_writes`.
- **Region roles** are edited per region as a role picker (empty = all) and saved as a `region_roles` patch with the primary region; the node table shows which replicas need a restart.
- **Invalidation.** `SHOWN_IN` links the Railway resources so a change on one tab refreshes the status, streams, replicas and settings of the others.
- **Tests.** Vitest covers the connect dialog (check, capability list, connect, picker; a refused token) and the Scale flow (preview, warnings, apply, progress, refusal, rollback); screenshots in area `railway` at 1280, 1024 and 768, light and dark, with `break-ui` data (long names, 42 replicas in 4 regions with half not clustered, throttled budget, an in-flight change over config as code).
- **Seams not built here.** The "Railway service" board template and `utils.railway` (#565), the Requests Edge section and filters (#566–#568) and the Railway template (#578, Later) are untouched; the Nodes Railway rows are #572's.

## 25. Test plan (fakes and fixtures only)

- **Fake Railway API.** `Ket.Test.FakeRailway` (Bandit) serves `POST /graphql/v2` from fixtures in `server/test/fixtures/railway/`, checks both auth headers per token kind, returns the rate-limit headers, 429 with `Retry-After`, "Not Authorized" errors per token kind, and records calls. The `httpLogs`, `environmentLogs` and `deploymentLogs` subscriptions are served over a WebSocket fake when the transport is confirmed.
- **Schema guard.** Ket builds its queries with a small query builder (`Ket.Railway.GQL`, data in, text out), and a test validates every query Ket can send against a checked-in trimmed introspection snapshot (`server/priv/railway/schema.json`, dated); the health check compares a hash of the live introspection's used fields with the snapshot and marks the install `degraded` on drift (§26).
- **Detection:** env fixtures (new and legacy environments, GitHub and image deploys, tracing on and off), boot adaptations, `KET_RAILWAY=off`.
- **Connect:** token check per kind (project token for this and for another environment, workspace, account, revoked), probes, bootstrap from `KET_RAILWAY_TOKEN`, rotation.
- **Metrics:** mapping goldens per measurement and unit; per-replica grouping and the `DEPLOYMENT_ID` fallback; environment-wide query and the per-service fallback; overlap replacement; service sums; monitor lifecycle (first sight, state mapping, retired, deleted after keep, self-monitor adoption by replica id and by the fallback); backfill into rollups through the late-data path on ClickHouse and DuckDB with Doris goldens; budget stretching and 429 pause.
- **Edge:** header parsing and trust (edge peer vs private peer, forged headers ignored), `edge_queue_us` with skew; `request_traces` columns on the three backends; on-demand fetch, negative cache, edge sync in each mode with OR batching, edge-only rows; edge span import into `otel_spans` and the waterfall tree with a real edge parent; DSR erasure across `edge_http_logs`; ch-row-policy and analytics-dialect green.
- **Cluster:** `Ket.Cluster.Railway` with an injected resolver (A only, AAAA only, partial answers, flapping) and heartbeat fallback; three `:peer` nodes on loopback forming and healing a cluster through the strategy (IPv6 cases under an `:ipv6` tag, skipped where the runner lacks IPv6); `ket railway node-name` address picking from fixtures; cookie derivation agreement and difference across environments; drain on SIGTERM flushes the WAL.
- **Regions and scale:** role placement at boot from the setting; preview, apply, wait, done and failed, rollback; every refusal and warning of §14.2; config-as-code detection; autoscale rules on fixture metrics with cooldown and bounds (dry run and apply).
- **Other ideas:** webhook inbound with the secret header (missing or wrong → 401), deploy annotations and hooks; usage series; log import paging; recommended settings diff and apply; RailQL passthrough; doctor checks.
- **Scripts and Ops:** `utils.railway` with capability refusals (`admin` not in `"all"`), hook families firing from their call sites, plan-types and hooks-dts green after the types land, the parity check covering every new Op.
- **Dashboard:** Vitest with the mocked API for the connect dialog, Railway settings, Scale and the edge section; Playwright screenshot reviews.

## 26. Risks

- **Preview APIs** (tracing, RailQL, HTTP metrics, per-replica metrics) may change or disappear. Mitigation: each is an optional stream with its own `unavailable` state, the schema snapshot and drift check, and fixtures per shape; the core (instances, `metrics`, `httpLogs`) is stable public API.
- **No API versioning.** The public GraphQL API has no version pin. Mitigation: the schema guard (§25) and the field-hash health check; a failed field degrades one stream, not the connection.
- **Rate limits** on Free and Hobby plans. Mitigation: the budget (§7.3), environment-wide queries, and clear throttling in the UI.
- **Private DNS behaviour** (one record per replica, timing at start) is forum-sourced **[verify]**. Mitigation: heartbeat fallback (§12.2) and the troubleshooter.
- **Replicas without volumes** put the WAL on ephemeral disk. Mitigation: drain on SIGTERM, short batcher flushes, the §14.2 warning; the docs say a hard kill can lose acked events not yet flushed.
- **Config as code** can overwrite scale changes on the next deploy. Mitigation: detection and refusal by default (§14.2).
- **Cross-region cluster latency** for `jobs` and `query` roles. Mitigation: region roles and the primary-region warning (§13).

## 27. Docs (markdown, R-4)

- `docs/guides/self-hosting/railway.md`: deploying Ket on Railway (services, variables, Postgres and ClickHouse services, ports, the healthcheck), the connect flow and token kinds, tracked services and metrics, edge data on request traces and Railway tracing, clustering (how it works, the troubleshooter, the cookie), multi-region and region roles, scaling and autoscaling, recommended settings, limits and rate budgets, what the preview APIs mean.
- `docs/guides/requests.md` (13) gains the Edge section; `docs/guides/krm/` gains "Platform monitors (Railway)"; `docs/guides/alerts.md` gains the Railway metrics; script reference pages for `utils.railway` and the hook families (generated with #121).

**As built (#576, Milestone I).** `docs/guides/self-hosting/railway.md` (linked from the self-hosting and guides indexes); the requests guide is `docs/guides/request-analysis.md`, which gained "Edge on Railway"; `docs/guides/krm/platform-monitors.md` is the first page of `docs/guides/krm/` (the rest of that directory and its index are #561's, not in this run; it links the page from there); `docs/guides/alerts.md` gained "Railway metrics" (and a heading for the event-rule paragraphs that followed). The script reference page is the generated `docs/reference/scripts/railway.md`: the three Railway sections of `index.d.ts` now share the slug `railway` (section titles before the colon), and the two `RailwayHooksApi` declarations became one interface, so the page has one heading per type. The hook rows are the generated `docs/reference/hooks.md`; the REST and MCP pages of the Railway Ops come from `mix ket.docs.gen`.

**Merge reconciliation (#576, the docs row's base merges #565, #568, #571, #573–#575).** Where two rows built the same thing, one stays: `railway.deployChanged` fires only from `Ket.Railway.Deploys` (#573: webhook, and the instances stream as fallback), its ctx carrying both #573's `deployment` object and #565's flat fields (`service`, `deploymentId`, `status`, `previous`, `previousDeploymentId`, `commit`, `author`, `message`, `branch`); `Hooks.deploy_changed/4` is gone. `railway.scaleApplied` fires from `Scale` when a change finishes (`source` `autoscale` for a `railway_autoscale:` actor). `utils.railway.scale.*` run on #571's `Scale` (`Ket.Railway.Script`). The alert metric `railway.cost` is #565's (`Ket.AlertRules.Railway`, KRM series by `service`) and reads #573's per-project cursor estimate when filtered or grouped by `connection` or `project`, instead of two catalog entries with one key. The shipped "Railway deploy failed" rule is #565's `railway.deploy` threshold; #573's event rule of the same name is no longer seeded (the event metric `railway.deploy_failed` stays in the catalog).

## 28. Railway template (owner addition, 2026-12-05; roadmap Later #578)

The owner added a one-click Railway template for Ket and its dependencies, built later (row #578 in `## Later`, not in Milestone I) but designed here so the I rows leave room for it. It has to be good: the owner plans to earn from Railway's template kickbacks on the usage of everyone who deploys it. Everything else in this plan works without the template; the template makes it one click.

### 28.1 The kickback program (facts as of 2026-12-05)

- **Rate.** The docs say templates earn **15 %** of the usage cost of the template's services, plus a **10 % support bonus (25 % total)** for creators who answer questions in their Template Queue; with no questions asked, the full 25 % is paid ([kickbacks](https://docs.railway.com/templates/kickbacks), [blog 2025-12-05](https://blog.railway.com/p/1M-paid-to-developers-who-built-railway-templates)). The marketing page still says a flat 25 % with "no limits, no minimum payout threshold" ([open source kickback](https://railway.com/open-source-kickback)) **[verify which rate applies when #578 is built]**. History: 25 % in credits from 2023-04-07 ([changelog](https://railway.com/changelog/2023-04-07-templates-kickback)), cash from 2024-06-07 ([changelog](https://railway.com/changelog/2024-06-07-cash-template-payouts)), a 50 % promotion for the first $1M of payouts from 2025-03-07 ([blog](https://blog.railway.com/p/1M-open-source-kickbacks)), then 15 % + 10 %.
- **Base.** "Proportional resource usage cost of your template services" ([kickbacks](https://docs.railway.com/templates/kickbacks)): every service the template creates counts, so a template that ships Ket with its databases earns on the databases too. Whether usage covered by a plan's included credit counts, and whether Buckets count (free during their preview), is **[verify]**.
- **Eligibility.** Published templates only (private and unpublished ones earn nothing), following the Fair Use Policy and Terms, and original work (copies of other marketplace templates can be removed); by publishing, the creator states the template is tested and will be maintained, which includes answering deployers' questions ([publish and share](https://docs.railway.com/templates/publish-and-share)). No response-time rule is published; the Metrics tab shows "Support Health" (share of questions answered) and bonus eligibility ([metrics](https://docs.railway.com/templates/metrics)).
- **Partner program.** Open-source or open-core software owners can become technology partners: verified badge, featured placement, listed as maintainer, and commission on **all** templates using their technology, including ones others made ([partners](https://docs.railway.com/templates/partners)) **[verify the commission rate and whether it reduces third-party creators' shares]**. Ket is AGPL-3.0, so the owner can apply.
- **Payout.** Railway credits by default; cash through Stripe Connect in $100–$10,000 withdrawals, not available in Brazil, China or Russia ([kickbacks](https://docs.railway.com/templates/kickbacks)).
- **Referrals** are a separate program: 15 % of a referred user's invoices for 12 months ([affiliate program](https://railway.com/affiliate-program)); a template link cannot also carry a referral code according to a forum moderator ([forum](https://station.railway.com/billing/template-kickback-referral-e3076abd)) **[verify]**.
- **Ranking signals** visible in the API: deployment count, active projects, a health score from recent successful and failed deploys ([changelog 2024-02-02](https://railway.com/changelog/2024-02-02-template-health)) and the verified flag; the ranking formula is not published **[verify]**. Live template limits grow with workspace age and with other workspaces deploying the creator's templates ([publish and share](https://docs.railway.com/templates/publish-and-share)).

What follows from this: earnings grow with deploys that **succeed and stay running**, so the design spends its effort on a first deploy that cannot fail, a setup that needs no logs or shell, updates that do not break running installs, an answered Template Queue, and a listing that sells honestly.

### 28.2 Two templates

| Template | Services | For |
|---|---|---|
| **Ket** (main) | Ket, Postgres, ClickHouse, Bucket | production; scales to replicas and regions with no changes (§14); the most usage and so the most kickback |
| **Ket Lite** | Ket alone with DuckDB, SQLite on a volume | trying Ket, small sites; cheapest; single node (DuckDB and SQLite refuse replicas, 11) |

- Ket Lite has an in-app **"Move to Postgres and ClickHouse"** action (with the Railway connection): it creates the two services and a Bucket in the same project with the main template's settings (`templateDeployV2` of the main template into the existing project **[verify that a deploy into an existing project can pick services]**, else `serviceCreate` + variables), runs `ket migrate` (11 §10: SQLite → Postgres, DuckDB → ClickHouse, objects to the Bucket) under the write freeze, switches Ket's variables and removes the volume after verification. The migrated stack keeps earning under the Lite template's services that remain and the new services' template **[verify how Railway attributes usage of services added later]**.
- Both templates are published from the owner's workspace with the official name "Ket"; the main one is the one the README button and the docs link.

### 28.3 Services of the main template

| Service | Source | Storage | Networking | Deploy settings |
|---|---|---|---|---|
| **Ket** | image `ghcr.io/<org>/ket:1` (major tag), image auto-updates within major 1 (§28.7) | **no volume**: state lives in Postgres, ClickHouse and the Bucket; the WAL and caches are on ephemeral disk, drained on SIGTERM (§12.4) | public domain on port 8080; private `ket.railway.internal` | `preDeployCommand` `ket schema migrate` (migrations once per deploy, before the new replicas take traffic; `KET_AUTO_MIGRATE=false`) **[verify the command name against 11 §9]**; healthcheck `/_health/ready` on the public port (§4), timeout 300 s; `restartPolicyType` `ALWAYS`; `numReplicas` 1; draining 30 s; overlap 20 s |
| **Postgres** | Railway's official Postgres service as in its own template (`ghcr.io/railwayapp-templates/postgres-ssl:18`, its variables, `RAILWAY_DEPLOYMENT_DRAINING_SECONDS=60`) | volume at `/var/lib/postgresql/data` | private only (no TCP proxy) | Railway's defaults; the user may later convert it with Railway's Postgres HA (`haTemplateCode: postgres-ha`, [high availability](https://docs.railway.com/templates/high-availability)) |
| **ClickHouse** | image `ghcr.io/<org>/ket-clickhouse:25.8` built by Ket's release workflow: the official `clickhouse/clickhouse-server` at the version Ket is tested with (25.8.33.6 today) plus `config.d/railway.xml` (listen on `::` and `0.0.0.0` for IPv6-only private networks, memory ratio and cache sizes for small containers, logs to stdout, TTLs on `system.*_log` tables) and `users.d` turning on access management for the `ket` user (Ket creates per-env users and row policies, 01 §6) | volume at `/var/lib/clickhouse` | private only | healthcheck `/ping` on 8123; draining 60 s; image auto-updates patch-only within the tested minor |
| **Bucket** | Railway Bucket `ket-objects` ([buckets in templates](https://railway.com/changelog/2025-11-07-notifications)) | object storage (crash attachments, symbol files, exports, replay, backups staging) | Railway wires its S3 credentials as variables | Buckets are Priority Boarding on Hobby and Pro, not on Free **[verify availability when #578 is built]**; when they are not available, the template gives Ket a volume at `/var/lib/ket` instead and the Scale preflight (§14.2) offers "Prepare for replicas": create a Bucket through `bucketCreate` **[schema]** and move objects |

Ket Lite: one Ket service from the same image with a volume at `/var/lib/ket`, `KET_ANALYTICS_DB=duckdb`, `KET_APP_DB_URL=file:/var/lib/ket/app.db`, `KET_STORAGE_URL=file:///var/lib/ket/objects`, `KET_AUTO_MIGRATE=true`, same healthcheck and settings, `numReplicas` 1.

### 28.4 Variables and generated secrets (Ket service, main template)

Every variable carries a description shown to the deployer (Railway's best practices, [best practices](https://docs.railway.com/templates/best-practices)); secrets are generated once at deploy by `${{secret(len, alphabet)}}` ([create](https://docs.railway.com/templates/create)); service references use `${{<Service>.<VAR>}}` ([reference variables](https://docs.railway.com/variables/reference)). Nothing is required from the deployer: the template is one click.

| Variable | Value | Notes |
|---|---|---|
| `KET_PUBLIC_URL` | `https://${{RAILWAY_PUBLIC_DOMAIN}}` | updated by Ket's prompt when a custom domain is added (§28.5) |
| `KET_SECRET_KEY_BASE` | `${{secret(64)}}` | cookies, token HMAC, the derived cluster cookie (§12.3) |
| `KET_ENCRYPTION_KEYS` | `k1:${{secret(64, "0123456789abcdef")}}` | vault keyring; #578 makes `Ket.Vault` accept a 64-hex-character key next to base64 (`secret()` cannot emit canonical base64 of exactly 32 bytes) |
| `KET_SETUP_TOKEN` | `${{secret(32)}}` | the one-time setup token (§28.5); new variable |
| `KET_APP_DB_URL` | `${{Postgres.DATABASE_URL}}` | private network |
| `KET_ANALYTICS_DB` | `clickhouse` | |
| `KET_CH_URL` | `http://${{ClickHouse.RAILWAY_PRIVATE_DOMAIN}}:8123/ket` | |
| `KET_CH_USER` / `KET_CH_PASSWORD` | `${{ClickHouse.CLICKHOUSE_USER}}` / `${{ClickHouse.CLICKHOUSE_PASSWORD}}` | ClickHouse service: `CLICKHOUSE_USER=ket`, `CLICKHOUSE_PASSWORD=${{secret(32, "a-zA-Z0-9")}}`, `CLICKHOUSE_DB=ket` |
| `KET_STORAGE_URL` | `s3://${{Bucket.BUCKET}}?endpoint=${{Bucket.ENDPOINT}}&region=${{Bucket.REGION}}&path_style=1` with the access key variables Ket's S3 client reads | the Bucket's variable names and Ket's credential variables are **[verify]** |
| `KET_AUTO_MIGRATE` | `false` | migrations run in `preDeployCommand` |
| `KET_RAILWAY_TEMPLATE` | `ket@<template revision>` | marks the install as deployed from the template and its revision (§28.7); new variable |
| `RAILWAY_DEPLOYMENT_DRAINING_SECONDS` | `30` | §12.4 |
| `KET_RAILWAY_TOKEN` | empty, optional | "Paste a Railway project token to turn on metrics, request edge data and scaling right away; you can also do it later in Ket" |
| `KET_SMTP_URL` | empty, optional | "SMTP for invitations and alert emails; optional" |

No `KET_ERLANG_COOKIE`, `KET_CLUSTER_STRATEGY` or `KET_HTTP_PORT`: Railway detection derives them (§4, §12).

### 28.5 First-run setup

1. **Deploy.** One click; Postgres, ClickHouse and the Bucket start; Ket's pre-deploy step waits up to 3 minutes for both databases (retry with backoff, a clear log line per wait), runs migrations and exits; the Ket replica starts and passes its healthcheck. A failed migration fails the deploy without anything half-running.
2. **Open the domain.** Until an admin exists, every dashboard path shows "Finish setting up Ket": one field for the setup token, with the sentence "It is the `KET_SETUP_TOKEN` variable of the Ket service on Railway" and a link to that service's Variables tab (built from `RAILWAY_PROJECT_ID`, `RAILWAY_SERVICE_ID` and `RAILWAY_ENVIRONMENT_ID` **[verify the URL]**). No logs, no shell. A token from `KET_SETUP_TOKEN` is valid until setup completes (not 24 h as a logged token is, 08 §6) and never afterwards; the wizard suggests deleting the variable at the end.
3. **The `/setup` wizard** (08) gains, on Railway: "Your stack" (Postgres, ClickHouse and object storage checks with versions), **Connect Railway** (§5.2, prefilled; skipped when `KET_RAILWAY_TOKEN` was given), optional SMTP test, the first org, project and env, and **Load demo data** (the dev seed as a release command, `ket demo seed`, so a new user sees full charts, nodes and traces at once).
4. **Custom domain.** When requests arrive on a host other than `KET_PUBLIC_URL`'s, the Railway page offers "Use `<host>` as Ket's public URL", which writes the variable through `variableUpsert` **[schema]** and redeploys (with the connection), or shows the value to set by hand.

### 28.6 Replicas

The main template ships one replica. Because Ket has no volume and objects are in the Bucket, scaling from Ket (§14) passes every preflight on day one: replicas cluster by themselves (§12), regions get their roles (§13). Postgres stays one service (Railway's HA conversion is the user's choice, linked from the Scale view); ClickHouse stays one node, and the docs point to `KET_CH_CLUSTER` with Railway's ClickHouse cluster template for large installs ([clickhouse-cluster](https://railway.com/deploy/clickhouse-cluster)). Ket Lite cannot scale; its Scale view shows the "Move to Postgres and ClickHouse" action instead.

### 28.7 Updates

- **Ket image.** Docker-image templates do not get Railway's template update notifications (only GitHub-sourced services do, [updates](https://docs.railway.com/templates/updates)); image auto-updates do work for GHCR images by semver or same-tag digest, with maintenance windows ([image auto-updates](https://docs.railway.com/deployments/image-auto-updates)). The template presets auto-updates of minor and patch versions within major 1, in a weekly maintenance window **[verify the `source.autoUpdates` shape]**; migrations within a major are expand-only (01 §5), so an update never breaks the previous replica during the overlap. Major versions are manual: Ket shows "Ket 2 is available" with the release notes and, with the connection, an **Upgrade** button that checks for a recent backup (13), then changes the image tag through the API.
- **ClickHouse image.** Patch-only auto-updates; a Ket release that is tested with a newer ClickHouse minor declares it, and Ket offers the bump the same way.
- **Postgres** follows Railway's own image and upgrade guides.
- **Template drift.** Each Ket release carries the template's expected configuration (`server/priv/railway/template/ket.json`, generated from the published template). `railway_template.check` compares the live services with it (missing or renamed variables, healthcheck, drain and overlap seconds, image tags) and `railway_template.apply` fixes the chosen items through `variableUpsert` and `serviceInstanceUpdate` with a diff and an audit row. `KET_RAILWAY_TEMPLATE` tells Ket which revision the install started from, so a release can migrate old revisions' settings. Without a connection, the check runs on the variables Ket sees and lists the manual steps.
- **The template itself** is kept in the repo: `deploy/railway/ket/` and `deploy/railway/ket-lite/` (each: `template.json` in Railway's serialized template config shape, `README.md` overview, icons and images under `deploy/railway/assets/`). A manual workflow `railway-template.yml` (R-25, owner token as a secret) validates the config against the schema snapshot of §25, updates the template (edits stage as a reviewable diff with history and revert in Railway's editor, [changelog 2026-08-14](https://railway.com/changelog/2026-08-14-access-groups); the mutation used to update a published template is **[verify]**), publishes it (`templatePublish` **[schema]**), and runs a smoke deploy: `templateDeployV2` into a scratch project, wait for the healthcheck and the setup page, then delete the project. Run weekly by the owner, it catches a broken stack before deployers do, which also protects the health score.

### 28.8 Listing quality

- **Name and category:** "Ket" and "Ket Lite"; category Analytics ([categories](https://docs.railway.com/cli/templates)); short description: "Self-hosted product analytics, feature flags, AI gateway and observability in one app, on Postgres and ClickHouse."
- **Overview** follows Railway's outline exactly ([best practices](https://docs.railway.com/templates/best-practices)): H1 "Deploy and Host Ket with Railway" with about 50 words; "About Hosting Ket"; "Common Use Cases"; "Dependencies for Ket Hosting"; "Deployment Dependencies" (links to Ket's docs and source); "Implementation Details" (the four services, what each variable does, first run, scaling and regions, updates); "Why Deploy Ket on Railway?". Ket adds a short "What it costs" section with an honest estimate per size and a FAQ built from the Template Queue's questions.
- **Images:** a 1:1 transparent icon (SVG and 512 px PNG) for the template and the Ket service; official Postgres and ClickHouse icons on their services; the listing image a 16:9 dashboard screenshot; overview screenshots of the insights home, the Nodes page with replicas in two regions, and a request waterfall with the edge bar. All are produced by the existing Playwright screenshot pipeline from `ket demo seed` data, light and dark, so they never go stale.
- **Best-practice checklist** (from the guide): private networking between services, a description on every variable, generated secrets, readiness healthchecks, volumes at the right mount paths, authentication on ClickHouse, a dry repo, an honest workspace name.
- **Live demo:** a project deployed from the template, seeded with `ket demo seed`, with a read-only `viewer` login shown on the listing and a nightly reset job; linked as the template's demo project (`demoProjectId`, [publish and share](https://docs.railway.com/templates/publish-and-share)).
- **Deploy button** in the repo README, the docs and Ket's website: `[![Deploy on Railway](https://railway.com/button.svg)](https://railway.com/deploy/ket?utm_medium=integration&utm_source=button&utm_campaign=ket)`.
- **Support:** the Template Queue is answered within two working days (an owner target, not a Railway rule) to keep the 10 % bonus; the Railway page in Ket links "Discuss this template"; repeated questions become FAQ entries and, where possible, fixes in the template or a `railway_template.check` item.
- **Verified:** the owner applies to the partner program for Ket (§28.1); verified templates get a badge and featured placement.
- **No telemetry.** Ket sends nothing home to count template installs; earnings and deploy counts are read in Railway's template Metrics tab only.

### 28.9 Ops and tests

- Ops `railway_template.check` and `railway_template.apply` (`instance:admin`), `railway_template.migrate_lite` (the Lite → full move, `instance:admin`), and `ket demo seed` as a release command with its Op `instance.seed_demo` (`instance:admin`, refused when the instance has data outside a demo org).
- Tests (fakes and fixtures only): `template.json` of both templates validated against the schema snapshot; the setup gate with `KET_SETUP_TOKEN` (valid until setup, refused after, constant-time compare); hex keys in `KET_ENCRYPTION_KEYS`; the pre-deploy wait and migration against unavailable then available databases; template drift check and apply against `Ket.Test.FakeRailway`; the Lite → full move against the fake plus the #200/#201 migrate fixtures; the public healthcheck path; overview lint (Railway's headings present, every variable described). The smoke deploy is the manual workflow above, never CI.

## 29. Open defaults

The owner should confirm these defaults (this plan implements them until told otherwise):

1. The connect flow recommends a **project token** for Ket's environment; workspace and account tokens are accepted with a note on their wider reach; OAuth is offered only when an OAuth app is configured.
2. Ket's own service is always tracked; other services are opt-in per service, each mapped to a Ket env (default the self-monitor env).
3. Polling: instances and metrics every 60 s with 30 s samples, volumes 5 min, HTTP metrics 5 min, usage hourly; background API use ≤ 50 % of the token's hourly limit; 7 days of backfill on connect.
4. Replica monitors are retired when their instance is removed and deleted 30 days later; their series stay under the service's labels until their retention.
5. Edge sync defaults to `kept` plus edge-only 5xx (`errors`); `all` is opt-in; edge spans are imported when Railway tracing is on.
6. Over Railway's WireGuard network, Erlang distribution runs plain TCP by default (TLS stays available); the cookie is derived from `KET_SECRET_KEY_BASE` when `KET_ERLANG_COOKIE` is unset; the distribution port is 9100.
7. Multi-region replicas run all roles everywhere by default; the primary region is the first connected replica's region; the "edge roles outside the primary region" preset is offered, not applied.
8. The automatic cluster strategy is `railway` only when the backends allow several nodes; otherwise `none` with a warning.
9. Scaling refuses layouts fixed in config as code unless "apply anyway" is ticked, refuses volumes with replicas and single-node backends, and never scales Ket's own service to zero.
10. Scale, settings, limits and autoscale need `instance:admin`; writes to services other than Ket's are off per service until `allow_writes` is set.
11. The `railway` proxy preset is on when Railway is detected and trusts edge headers from non-private peers only.
12. Ket's own traces go to Railway's OTLP receiver when Railway tracing is on and `KET_TELEMETRY_OTLP_ENDPOINT` is unset.
13. Added beyond the ruling (features default yes): deploy events with annotations and hooks, usage and cost, Railway log import (off per service), Ket telemetry to Railway, recommended settings, vertical limits, Ket-driven horizontal autoscaling (off), scaling other services (writes off), volume watch, edge-only errors, RailQL as a data source (off), Sign in with Railway, `ket doctor` and the cluster troubleshooter, Railway Ops for the agent. Not included in Milestone I: the Railway template and deploy button (§28, Later #578); not included: other platforms.
14. All rows #563–#577 are v1 rows of Milestone I and join the release gate (#128 depends on them), as the other I tracks do.
15. The Railway template (§28) is two templates, **Ket** (Ket, Postgres, ClickHouse, Bucket) and **Ket Lite** (Ket with DuckDB and SQLite on a volume), published under the owner's workspace; the main one is the README button.
16. The main template's Ket service has no volume (state in Postgres, ClickHouse and the Bucket) so it can scale on day one; unflushed WAL on a killed replica is the accepted risk. Without Buckets, Ket gets a volume and "Prepare for replicas" later.
17. The template runs migrations in `preDeployCommand` with `KET_AUTO_MIGRATE=false`; Ket images auto-update within the major version in a weekly window; ClickHouse auto-updates patch versions only; major upgrades are a button in Ket.
18. First run uses `KET_SETUP_TOKEN` from the template's variables (valid until setup completes), and the setup wizard offers Railway connect and demo data.
19. The owner keeps a live demo (seeded, read-only login, nightly reset), applies to Railway's partner program, and answers the Template Queue within two working days; Ket sends no install telemetry.
