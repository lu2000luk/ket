<!-- ket: aliases=architecture.md -->
# Architecture

Ket is one Elixir release. Every node runs the same image and starts the roles you give it (`KET_ROLES`, default `all`), so a single container runs everything and a cluster spreads the roles across nodes.

<p align="center">
  <img src="../../assets/architecture.svg" alt="Clients reach one hostname; Ket routes by path to the edge, AI and API roles; hooks run in workerd; data lands in the analytics backend, the app database and object storage." width="100%">
</p>

## Routing

Every node serves one public listener (`KET_HTTP_PORT`, default 8080) behind one hostname (`KET_PUBLIC_URL`). The first step matches the path prefix:

| Path | Goes to |
|---|---|
| `/i/`, `/f/`, `/c/`, `/ofrep/` | the **edge** role: ingest, flags, config and OpenFeature |
| `/ai/` | the **ai** role: the AI gateway |
| `/<org>/<project>.git/` | git over HTTP for the project's script repository |
| everything else | the **api** role: the dashboard, REST and MCP |

The admin port (`9090`) serves health checks and metrics, and should stay private.

## Roles

- **edge** authenticates public keys, decodes batches, enriches events (geo, user agent, clock skew) and appends them to a write-ahead log. It answers the client, then batches the rows into the analytics backend.
- **ai** routes each AI request to a provider, runs its hooks within a deadline, streams the answer and logs it.
- **api** serves the Op registry. Each feature is one Op, exposed through REST, MCP and the dashboard agent alike.
- **scripts** runs your hooks, jobs and journey steps in self-hosted workerd. Workers have no direct network access and reach Ket through a bridge.
- **query** runs analytics queries.
- **jobs** runs background work on Oban: rollups, crash symbolication, exports, messaging and retention.

Nodes form a cluster, share config through in-memory snapshots, and spread per-user state over a hash ring.

## Storage

| Store | Holds | Options |
|---|---|---|
| Analytics backend | events, users, sessions, traces, logs | ClickHouse, DuckDB, Apache Doris |
| App database | configuration, scripts, jobs, audit log | SQLite (libSQL), Turso, Postgres |
| Object storage | crash files, source maps, exports, script bundles | local disk or S3-compatible |

`ket migrate` moves data between app databases and between analytics backends. See [analytics backends](../hosting/analytics-backends.md) and [moving data](../hosting/migrate.md).

## More detail

[How Ket runs](../hosting/how-ket-runs.md) covers roles, listeners and clusters, and [Development](../development.md) the
source code.
