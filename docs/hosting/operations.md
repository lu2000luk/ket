<!-- ket: aliases=guides/operations.md -->
# Operating Ket

Notes for the person running an install. Every setting is an env var: [Environment variables](../reference/env-vars.md)
lists them with their defaults, and [Configuration](configuration.md) explains how env vars, secret files and stored
settings combine.

## Health, metrics and role restarts (admin port 9090)

The admin port has no authentication. Compose binds it to `127.0.0.1` only; in Kubernetes keep it off the
Ingress.

| Request | Answer |
|---|---|
| `GET /_health/live` | `200 {"status":"live"}`. `503 {"status":"failed","roles":[...]}` once a role gave up for good (below): restart the node. |
| `GET /_health/ready` | `200`/`503` with `checks` (`ok` or `down` per check) and `details` for down checks that have a reason. |
| `GET /metrics` | Prometheus text (Peep). Metric names start with `ket_`. |
| `GET /_admin/config` | The boot config with secrets and URL credentials redacted (01 §10.4). Loopback only, like the restart command. |
| `POST /_admin/roles/<role>/restart` | Restarts that role's subtree now. Accepted from loopback only: `docker compose exec ket bash -c 'exec 3<>/dev/tcp/127.0.0.1/9090; printf "POST /_admin/roles/edge/restart HTTP/1.0\r\n\r\n" >&3; cat <&3'`. |

Readiness checks depend on the node's roles (`KET_ROLES`):

| Check | Node | Down when |
|---|---|---|
| `draining` | every | the node got SIGTERM and is shutting down (`KET_DRAIN_DELAY_MS`, [rolling upgrades](kubernetes.md)) |
| `migrations`, `roles` | every | boot migrations pending; a role subtree is not running |
| `app_db`, `keys` | with an app DB | `SELECT 1` fails; the key snapshot is missing or stale |
| `clickhouse` | `api`, `query`, `jobs` | the ClickHouse read pool does not answer. Edge-only nodes skip it: the WAL buffers ingest while ClickHouse is away. |
| `wal` | `edge` | the WAL is not running or sheds load (80 % of `KET_WAL_MAX_BYTES`, low disk, a stalled fsync) |
| `batchers` | `edge` | one table's batcher had work for 120 s without a completed insert while ClickHouse answers `SELECT 1` (ClickHouse down does not count: the WAL buffers it); `details.batchers` names the tables (`{"events":"stuck"}`) |
| `jobs` | `jobs` | this node's Oban is not running (queue backlogs show in the `ket.oban.queue.depth` metric, not here) |
| `state` | `state` | this node is not (yet) a member of the `state` group |
| `workerd` | `scripts` | no ready workerd process |

A role that crashes past its restart limit stops alone (the rest of the node keeps serving). The role keeper
restarts it after 5 s, 30 s, 2 min, then every 10 min. After 5 restarts that did not hold, it gives up: the role is
`failed`, `/_health/live` answers 503, and the node stops with exit status 1, so the container restart policy
(compose `restart: unless-stopped`) or Kubernetes starts a fresh one. Set `KET_STOP_ON_ROLE_FAILURE=false` to keep
the node running instead (liveness still fails; restart it yourself or with the admin restart command above). A role that stays up for 10 min has its count reset. The node log has a
`role <name> is down` line for each attempt.

## Monitoring Ket itself

**Metrics.** Every node serves Prometheus text at `:9090/metrics`. Labels are bounded (`route`, `status_class`,
`op`, `queue`, `table`, `pool`, ...); never env ids, users, keys or event names (per-env numbers are in the dashboard).
The main families:

| Family | What |
|---|---|
| `ket_http_requests_total{route,status_class}`, `ket_http_request_duration_ms{route}` | both listeners; `route` is `ingest`, `flags`, `computed`, `otlp`, `ai`, `api`, `mcp`, `ui`, `git`, `admin`, `ket`, `other` |
| `ket_ingest_request_duration_ms`, `ket_api_request_duration_ms` | `/i/` and `/api/` request time |
| `ket_ingest_wal_bytes`, `ket_ingest_wal_max_bytes`, `ket_ch_insert_errors_total`, `ket_ingest_batcher_*` | edge WAL and ClickHouse batchers |
| `ket_op_calls_total{op,ok}`, `ket_op_duration_ms{op}` | every Op call (REST, MCP, scripts, dashboard) |
| `ket_ai_requests_total{status,api_type}`, `ket_ai_proxy_overhead_ms`, `ket_ai_request_duration_ms` | AI proxy |
| `ket_scripts_*`, `ket_bridge_call_duration_ms` | scripts runtime |
| `ket_oban_queue_depth`, `ket_oban_job_latency_ms`, `ket_oban_job_duration_ms`, `ket_oban_job_failures_total` | background jobs |
| `ket_repo_{pg,lite}_query_duration_ms`, `ket_repo_{pg,lite}_queue_duration_ms` | app DB queries and pool wait |
| `ket_vm_*`, `ket_node_disk_free_ratio{volume}`, `ket_build_info{version,otp}` | BEAM, free space of the WAL and data volumes, version |

The same numbers, summed per family, come from the `admin.telemetry` Op (`GET /api/v1/orgs/<org>/admin/telemetry`).

**Dashboards and alerts.** `deploy/grafana/ket-*.json` are Grafana dashboards (Overview, Ingest, Query, Flags, AI
proxy, Scripts, Jobs, BEAM, ClickHouse, App DB) with a data source and a node picker; import them in Grafana or let
provisioning load them. `deploy/prometheus/ket-rules.yaml` holds the alert rules (`KetIngestP99High`,
`KetWalFilling`, `KetClickHouseInsertFailing`, `KetFlagEvalP99High`, `KetObanBacklog`, `KetWorkerdRestarts`,
`KetNodeDown`, `KetDiskLow`, `KetBackupStale`, `KetCertExpiry`, and more); `KetCertExpiry` needs a blackbox exporter
probing your public URL as job `ket-blackbox`. With compose, the overlay runs both:

```sh
cd deploy/compose
echo GRAFANA_ADMIN_PASSWORD=change-me >> .env
docker compose -f docker-compose.yml -f monitoring.yml up -d
```

Grafana is then on `http://localhost:3000` and Prometheus on `http://localhost:9091` (loopback only). The overlay
also turns on ClickHouse's own `/metrics` (`:9363`) for the ClickHouse dashboard. The App DB dashboard's Postgres
panel reads a `postgres_exporter` scraped as job `postgres`. The dashboards are generated: edit
`deploy/grafana/generate.mjs` and run `node deploy/grafana/generate.mjs`.

**Traces.** Set `KET_TELEMETRY_OTLP_ENDPOINT` to an OTLP/HTTP base URL (`http://otel-collector:4318`; Ket posts to
`/v1/traces`) and Ket exports its own spans: HTTP requests (Bandit), app DB queries inside a traced request (Ecto) and
background jobs (Oban), with the `traceparent` carried into scripts. The standard `OTEL_EXPORTER_OTLP_HEADERS`,
`OTEL_EXPORTER_OTLP_COMPRESSION` and `OTEL_SERVICE_NAME` vars apply on top. Sampling is parent-based: an incoming
sampled `traceparent` is followed; new traces are sampled at `KET_TELEMETRY_SAMPLE_RATIO` (default 1 %), AI proxy
requests at `KET_TELEMETRY_AI_SAMPLE_RATIO` (0.1 %); ingest, flag and computed edge requests and admin-port probes are
never traced per request. To keep every failed request, set the ratio to `1` and let a collector tail-sample:
`deploy/otel/collector.yaml` keeps errors, slow traces and 1 % of the rest. Customer telemetry (the OTLP receiver and
per-env export) is separate: see [OpenTelemetry](../guides/opentelemetry.md).

## Instance settings (`/admin/settings`)

These boot settings can also be stored in the instance (app DB) from the dashboard or `instance_settings.update`:
`KET_WORKERD_PROCS`, `KET_WORKERD_MEMORY_MAX`, `KET_WEBHOOKS_ALLOW_PRIVATE_NETWORK`,
`KET_EXPORTS_ALLOW_PRIVATE_NETWORK`, `KET_SYMBOLIZER_THREADS`, `KET_WAL_MAX_BYTES`, `KET_FORWARD_MAX_LAG_S`,
`KET_FORWARD_MAX_LAG_BYTES`, `KET_FORWARD_PENDING_BYTES`, `KET_FORWARD_STATS_DAYS`, `KET_SCRIPTS_WAL_HOOK_MAX_BYTES`,
`KET_SCRIPTS_WAL_HOOK_MAX_LAG_S`, `KET_SCRIPTS_SANDBOX_PROCS`, `KET_SCRIPTS_MAX_INFLIGHT`, `KET_SCRIPTS_ALLOW_HTTP`,
`KET_PUBLIC_URL`, `KET_PLUGINS_ENABLED`, `KET_MCP_PUBLIC_DOCS`, `KET_MCP_PROFILE`, `KET_TRUSTED_PROXIES`,
`KET_CLIENT_IP_HEADERS`, `KET_GEO_HEADERS`, `KET_GEO_SOURCE`, `KET_GEO_CUSTOM_HEADERS`,
`KET_PROXY_RANGES_AUTO_UPDATE`, `KET_INGEST_TRUSTED_PROXIES`, `KET_INGEST_REGION_HEADER`, `KET_INGEST_REGION_SUBDIVISION_HEADER`, `KET_INGEST_SYNC_HOOK_MAX_MS`,
`KET_INGEST_SKEW_THRESHOLD_MS`, `KET_ESM_URL`, `KET_CRASH_SPOOL_RETENTION_S`, `KET_CRASH_SPOOL_MAX_BYTES`,
`KET_CONNECTORS_ALLOW_LOCAL_FILES`. A set env var wins (the dashboard shows it read-only), then the stored value,
then the default. Stored values are validated like the env var and loaded at boot right after the migrations. A change
applies on every node at once; the worker, WAL, symbolizer and plugin settings are read when their process starts and
are marked "applies after restart".

Two env-only gates (default false; `scripts/dev-win` and `mix` in dev turn the first on):

- `KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS`: the Elixir plugins section can upload, edit, rename and delete the
  `.ex`/`.exs` files under `KET_PLUGINS_DIR` (`plugin_files.*`, 1 MiB per file, paths confined to the directory).
  The loader loads compiled apps only: build the plugin, then Reload.
- `KET_ALLOW_DASHBOARD_RESTART` (unset: the value of the first): the dashboard shows "Restart instance"
  (`instance.restart`). Each node reboots its BEAM in place (`:init.restart/0`): the container keeps running and the
  env and stored settings are read again.

## Edge WAL corruption

The WAL is `KET_WAL_DIR/<20-digit segment>.seg` files plus `KET_WAL_DIR/checkpoints/<consumer>.ckpt`. Each record
is `u32 length | u32 crc32c | payload`. It is not replicated: keep `KET_WAL_DIR` on durable storage.

At start the WAL scans the segments its consumers have not passed yet:

- A bad record with no valid record after it (a torn write from a crash or power loss), or a bad tail of the last
  segment no longer than one group commit plus one record, is cut off automatically. Those bytes were never
  acknowledged. The `[:ket, :ingest, :wal, :recover]` telemetry event carries the truncated byte count.
- A bad record with valid records after it means acknowledged data is damaged. The WAL refuses to start, logs
  `ket wal: <path> is corrupt at offset <N> and acknowledged records follow in the next <M> bytes; refusing to
  start`, and emits `ket_ingest_wal_corrupt_total`. The edge role stays down (readiness `roles: down`), the keeper
  retries it, and after 5 tries liveness fails.

To recover:

1. Stop the node, or at least keep it stopped: `docker compose stop ket`.
2. Copy the named segment aside so nothing is lost for good: `cp <path> /somewhere/safe/`.
3. Truncate the segment at the logged offset. This drops the damaged record and every record after it in that
   segment: `truncate -s <N> <path>`.
4. Start the node. The batchers resume from their checkpoints. Records in later segments are kept.
5. If you need the dropped records, the copy from step 2 holds them; the bytes after the damaged record are
   ordinary records you can read with the format above.

At run time a batcher that meets a damaged record in a sealed segment skips the rest of that segment and goes on.
It writes an `ingest_warnings` row with code `wal_corrupt` and counts `ket_ingest_batcher_dropped_rows_total` with
`reason="wal_corrupt"`. A damaged record in the open segment is read again later.

## Trusted proxies (`KET_TRUSTED_PROXIES`)

A comma list of IPs, CIDRs and presets (`cloudflare`, `fastly`, `cloudfront`, `vercel`, `akamai`, `private`).
Ket reads forwarding headers (`X-Forwarded-For`, `Forwarded`, and each CDN's own client IP and geo headers) only
when the TCP peer is in that list, on every path of the public listener. The client address feeds rate limits,
API-key IP allowlists, sessions, audit entries, GeoIP enrichment and the consent region. Behind a load balancer
without this setting every client shares the load balancer's address. `KET_INGEST_TRUSTED_PROXIES` is the
deprecated older name. Setup per proxy, the header rules and `GET /_ket/whoami`: [reverse-proxy.md](reverse-proxy.md).

## GeoIP files

`KET_GEOIP_DB` (city) and `KET_GEOIP_ASN_DB` (ASN, for the datacenter bot signal) are mmdb files. The image
bundles DB-IP Lite in `/var/lib/ket/geoip`; a MaxMind GeoLite2/GeoIP2 file is accepted. Edge nodes load the files
into memory and check every 30 s whether they changed, so replacing a file needs no restart. A missing file is not
an error (lookups return nothing until it appears); a path that exists but is not a readable file stops the boot.

With `KET_GEOIP_AUTO_UPDATE=true` and the default paths, the monthly refresh job writes the new files on a `jobs`
node. On a single node (compose) that is the same `ket-data` volume, nothing to do. With edge nodes on other
hosts, share one directory: mount the same volume (NFS, a ReadWriteMany PVC) at `/var/lib/ket/geoip` on the
`jobs` node and every edge node, or set `KET_GEOIP_AUTO_UPDATE=false` and ship the files to each edge node
yourself (for MaxMind files, `geoipupdate` into that directory). Write a new file under a temporary name and
rename it into place, so an edge never loads half a file.

## ClickHouse access for the SQL editor

The SQL editor runs every query as a per-environment ClickHouse user (`ket_sql_<env hex>`) that can only
`SELECT` from its own view database, whose views run as a definer (`ket_sqld_<env hex>`) with a row policy per
table. Ket creates these objects itself, lazily, as the `KET_CH_USER` user. That user needs:

- **Access management**: `CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1` in the compose file, or `access_management` set
  to 1 in its user config. Without it `CREATE USER`, `CREATE ROW POLICY`, `CREATE SETTINGS PROFILE`, `GRANT` and
  `CREATE VIEW ... DEFINER` fail and the editor answers an error.
- `CREATE DATABASE`, `CREATE VIEW` and `DROP` on `ket_sql_*`, and `SELECT ... WITH GRANT OPTION` on the Ket
  database's tables (it grants `SELECT` on them to the definers). An admin-level user has all of these.

The server's `access_control_improvements` must keep the values in `deploy/compose/ch-s3/access.xml` (the compose
file mounts it into `config.d/`):

```xml
<select_from_system_db_requires_grant>true</select_from_system_db_requires_grant>
<select_from_information_schema_requires_grant>true</select_from_information_schema_requires_grant>
<users_without_row_policies_can_read_rows>true</users_without_row_policies_can_read_rows>
<settings_constraints_replace_previous>true</settings_constraints_replace_previous>
```

The first two keep editor users out of `system.*` (`query_log`, `processes`, ...). The third lets Ket's own users,
which carry no row policy, read every row. The last makes the `ket_sql` settings profile's `MAX`/`CONST`
constraints (60 s, 100k result rows, 2 GB memory, `readonly = 2`, 8 concurrent queries per user) the only ones
that apply. These are the 25.8 image defaults; pin them anyway so a changed base config cannot flip them. On an
external or managed ClickHouse, apply the same settings and grants. An env user's password is derived from
`KET_SECRET_KEY_BASE`; after rotating that key, restart every node at once (the first editor query after boot
re-sets the password, so nodes on the old key would fail their logins).

## Object storage and ad-hoc exports (`KET_STORAGE_URL`)

`KET_STORAGE_URL` is `file:///<absolute dir>` (default `file:///var/lib/ket/objects`); it is the only backend so far. Ad-hoc exports (`exports.create`) are written there by a `jobs` node and downloaded from an `api` node through `GET /api/v1/objects/<token>`, so on a multi-node install mount the same volume on both (on compose it is inside the `/var/lib/ket` volume). Boot fails when the directory is not writable on an `api` or `jobs` node. Download links are HMAC-signed with `KET_SECRET_KEY_BASE` and expire after 24 h; rotating the secret invalidates every link (`exports.download` mints a new one). Files are deleted 7 days after the export.

SQL exports run as the per-environment ClickHouse user `ket_sqlx_<env>` with the settings profile `ket_sql_export` (created next to `ket_sql`, see the previous section): 10 million rows, 30 minutes, 10 GiB of result. The Ket ClickHouse user needs the same access-management grants it already needs for the SQL editor.

Batch exports to `http` destinations are POSTed by ClickHouse itself (`url()`), and every destination host is checked by the egress guard first; set `KET_EXPORTS_ALLOW_PRIVATE_NETWORK=true` for a destination inside your network.

## Encryption keys for secrets (`KET_ENCRYPTION_KEYS`, `KET_KMS_URI`)

Script secrets are stored encrypted with a per-record data key, wrapped by a key-encryption key (01 §13).

- **Keyring** (default): `KET_ENCRYPTION_KEYS=k1:<base64 of 32 bytes>[,k0:…]`. The first entry wraps new data
  keys; every listed kid can still unwrap. Generate one with `echo "k2:$(openssl rand -base64 32)"`.
- **KMS** (optional): `KET_KMS_URI` = `awskms://<key ARN>`, `gcpkms://projects/<p>/locations/<l>/keyRings/<r>/cryptoKeys/<k>`
  or `vault://<host>[:port]/<mount>/keys/<name>` (Vault transit). Credentials come from the provider's usual env vars
  (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` / `AWS_SESSION_TOKEN`; `GOOGLE_APPLICATION_CREDENTIALS` or the
  metadata server; `VAULT_TOKEN`). New data keys are wrapped by the KMS; keep the keyring set until nothing uses it.

Rotating the keyring (or moving to a KMS):

1. Prepend the new key (`KET_ENCRYPTION_KEYS=k2:…,k1:…`) or set `KET_KMS_URI`, and restart every node.
2. Call `POST /api/v1/orgs/<org>/vault/rewrap` (Op `vault.rewrap`; it also runs daily at 04:41 UTC for secrets and
   04:43 UTC for connector credentials). It re-wraps the data keys only; payloads are untouched. It also encrypts
   connector credentials stored before the vault existed (`unsealed` in `vault.status`).
3. Check `GET /api/v1/orgs/<org>/vault` (Op `vault.status`) until `rewrap_pending` is 0 and the old kid wraps no
   values, then drop the old key and restart.

`unreadable` above 0 means a key was removed while values still used it: put it back. Store the keys outside the
backup set; a database backup is useless without them. Ket's own `.ketbak` backups with keyring encryption are
wrapped by the key that was active when they were written: keep an old key listed until those backups have expired
([Backups and restore](backups.md#lost-keys)).
