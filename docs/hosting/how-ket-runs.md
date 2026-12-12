# How Ket runs

Ket is one server. The same code ships as the Docker image `ghcr.io/<owner>/ket`, as
[single-file binaries](binaries.md) and through [`ket-setup`](setup-cli.md), which builds a Docker install for you.
This page explains what a running install is made of, so the other hosting pages make sense.

```text
            https://ket.example.com  (one hostname, KET_PUBLIC_URL)
                        │
              your reverse proxy / CDN (TLS)
                        │
   ┌──────────── Ket node ─────────────────────────┐
   │ :8080 public listener  →  edge · ai · api     │
   │ :9090 admin listener   →  health · metrics    │
   │ roles: edge api query ai scripts jobs state   │
   └───────┬──────────────┬──────────────┬─────────┘
           │              │              │
      app database   analytics DB   data directory
      SQLite/Turso/  ClickHouse/    /var/lib/ket: WAL,
      Postgres       DuckDB/Doris   objects, GeoIP, …
```

## One release, many roles

Every node runs the same release and starts the roles named in `KET_ROLES`. The default is every role, so one
container is a complete install. A cluster gives different nodes different roles.

| Role | Does | Needs from the host |
|---|---|---|
| `edge` | ingest, flags, config, OpenFeature, OTLP | a durable disk for the write-ahead log (`KET_WAL_DIR`), the GeoIP files |
| `api` | the dashboard, REST, MCP, `/docs` | a writable object storage directory |
| `query` | analytics queries | the analytics database |
| `ai` | the AI gateway | optional Valkey for a shared response cache (`KET_VALKEY_URL`) |
| `scripts` | hooks, jobs and journey steps in workerd | CPU and memory for workerd processes; cgroups for [hard limits](script-limits.md) |
| `jobs` | background work on Oban: rollups, symbolication, exports, backups | the same object storage directory as `api` |
| `state` | per-user state on a hash ring | nothing; started with `edge` or `scripts` |

What each role does inside is in [Architecture](../get-started/architecture.md).

## Two listeners

| Listener | Port | Serves | Expose it? |
|---|---|---|---|
| public | `KET_HTTP_PORT` (8080) | SDKs, ingest, flags, the AI gateway, the dashboard, REST, MCP, `/docs`, git over HTTP | yes, behind TLS |
| admin | `KET_ADMIN_PORT` (9090) | `/_health/live`, `/_health/ready`, `/metrics`, `/_admin/*` | no: it has no authentication |

The public listener routes by path prefix, so one hostname carries everything. There is no second domain for the
API, the dashboard or the docs. Put a reverse proxy or CDN in front for TLS and tell Ket which proxies to trust:
[Running behind a reverse proxy or CDN](reverse-proxy.md).

`KET_PUBLIC_URL` must be the address users type. Links, OAuth callbacks and SDK snippets are built from it.

An optional third listener, `KET_OTLP_GRPC_PORT`, takes OTLP over gRPC on edge nodes. It is off unless you set it.

## Where data lives

| Store | Holds | Choices | Set with |
|---|---|---|---|
| App database | accounts, settings, scripts, jobs, audit log | SQLite file (default), Turso, Postgres | `KET_APP_DB_URL` |
| Analytics database | events, users, sessions, traces, logs | ClickHouse (default), DuckDB, Apache Doris | `KET_ANALYTICS_DB` and its URL |
| Object storage | crash files, source maps, exports, script bundles, backups | a local directory | `KET_STORAGE_URL` |
| Data directory | the files below | one directory or volume | `KET_DATA_DIR` |

The data directory (`/var/lib/ket` in the image) holds by default:

| Path | What |
|---|---|
| `app.db` | the app database, when `KET_APP_DB_URL` is unset or points here |
| `analytics.duckdb` | the analytics database with DuckDB |
| `wal/` | the edge write-ahead log: events answered `200` but not yet in the analytics database |
| `objects/` | object storage (`KET_STORAGE_URL=file:///var/lib/ket/objects`) |
| `geoip/` | the GeoIP files, refreshed in place |
| `symcache/` | the crash symbolizer's cache |
| `backups/` | backup staging (`KET_BACKUP_STAGING_DIR`) |

Keep the data directory on durable storage. The WAL is not replicated: losing it loses events that were already
acknowledged. Choosing the analytics database is covered in [Choosing an analytics backend](analytics-backends.md);
moving between databases in [Moving data with `ket migrate`](migrate.md).

## Two secrets hold everything together

- `KET_SECRET_KEY_BASE` (64 bytes or more) signs sessions, tokens and download links. ClickHouse SQL editor
  passwords are derived from it. Changing it signs everyone out and breaks old links.
- `KET_ENCRYPTION_KEYS` (a keyring) encrypts script secrets and connector credentials. Without it, secrets cannot be
  stored. Without the key that wrapped them, stored secrets cannot be read.

Keep both outside your backups and next to them at the same time. [Configuration](configuration.md#secrets) shows
how to keep them in files instead of environment variables.

## What happens at boot

1. Ket reads its configuration from `KET_*` variables (and secret files). An invalid value stops the boot with one
   line naming the variable.
2. With `KET_AUTO_MIGRATE=true` (the default) it applies the app database and analytics migrations, under a lock so
   only one node migrates at a time.
3. It loads the settings stored in the instance, then starts the roles.
4. `/_health/ready` answers `200` once every check of its roles passes. [Operating Ket](operations.md) lists the
   checks.

On `SIGTERM` the node drains: readiness answers `503`, new ingest is refused for `KET_DRAIN_DELAY_MS`, then
listeners close, batchers flush and the WAL commits. See [Kubernetes and rolling upgrades](kubernetes.md).

## One node or a cluster

One node with every role is the simplest install and handles a lot: start there.

Several nodes find each other with `KET_CLUSTER_STRATEGY` (`gossip`, `k8s_dns`, `epmd` or `railway`) and share one
`KET_ERLANG_COOKIE`. They also need databases every node can reach:

- DuckDB runs inside exactly one node. Use ClickHouse or Doris for a cluster.
- A SQLite file lives on one node's disk. Use Turso or Postgres for a cluster.
- Exports are written by a `jobs` node and downloaded through an `api` node, so both mount the same object storage
  directory.

Nodes of one cluster may be at most one minor version apart during an upgrade: see [Upgrading Ket](upgrades.md).

## Ways to run it

| Way | One node | Cluster | Page |
|---|---|---|---|
| Docker Compose from the repository | yes | no | [Running the Docker image](docker.md) |
| `docker run` with your own databases | yes | yes, by hand | [Running the Docker image](docker.md#without-compose) |
| `ket-setup` (asks questions, writes `bill.toml`) | yes | no | [Installing with `ket-setup`](setup-cli.md) |
| Single-file binary, no Docker | yes | no | [Single-file binaries](binaries.md) |
| Helm chart | small (`all`) | yes | [Kubernetes and rolling upgrades](kubernetes.md) |
| Railway | yes | yes | [Running Ket on Railway](railway.md) |

The docs site is an optional second service next to any of these: [The docs site and `/docs`](docs.md).
