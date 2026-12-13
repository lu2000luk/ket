<!-- ket: aliases=guides/self-hosting/analytics-backends.md -->
# Choosing an analytics backend

Ket keeps events, insights data and logs in an analytics database, chosen with `KET_ANALYTICS_DB` (plan 11). The app
DB (accounts, settings, scripts) is separate: SQLite file, Turso or Postgres (`KET_APP_DB_URL`).

| | ClickHouse (default) | DuckDB | Apache Doris |
|---|---|---|---|
| `KET_ANALYTICS_DB` | `clickhouse` | `duckdb` | `doris` |
| Runs | its own server (one node or a cluster) | inside the Ket node, one file | its own FE + BE servers |
| Nodes of Ket | any number, any roles | exactly one node with every role | any number, any roles |
| Containers for a full install | Ket + ClickHouse | Ket only | Ket + Doris FE + Doris BE |
| Tested against | the real server (CI and dev deps) | the real engine (in-process) | fakes only (see below) |
| SQL editor | yes (per-env users, row policies) | yes (Ket checks each statement, see below) | yes (per-env users, row policies) |
| Pick it when | production; the reference for every result | trying Ket, small single-server installs, tests | you already run Doris |

Switching later is possible with [`ket migrate`](migrate.md).

## ClickHouse

The default. Set `KET_CH_URL` (`http://user:pass@host:8123/ket`), optionally `KET_CH_USER` / `KET_CH_PASSWORD`
(replace the URL's credentials) and `KET_CH_CLUSTER` for a cluster. The image's default is
`KET_CH_URL=http://clickhouse:8123/ket`, the compose file's ClickHouse service. Ket creates the database and runs its
migrations at boot.

## DuckDB: the whole system in one container

DuckDB runs inside the Ket node (the `duckdbex` NIF, DuckDB 2.0.1, with `json`, `icu` and `parquet` linked in; it
never downloads extensions). With the SQLite app DB (the default under `KET_DATA_DIR`) and local object storage, one
container and one volume hold everything:

```sh
docker volume create ket-data
docker run -d --name ket --restart unless-stopped \
  -p 8080:8080 -p 127.0.0.1:9090:9090 \
  -v ket-data:/var/lib/ket \
  -e KET_ANALYTICS_DB=duckdb -e KET_CH_URL= \
  -e KET_SECRET_KEY_BASE="$(openssl rand -base64 48)" \
  ghcr.io/<owner>/ket
docker exec -it ket /opt/ket/bin/ket-entry admin create you@example.com
```

`-e KET_CH_URL=` clears the image's ClickHouse default; left set, it is ignored with a warning at boot. Keep the
secret key base: sessions and signed tokens use it (or store it with `ket secrets put`, see [the `ket`
command](cli.md)). [`ket-setup`](setup-cli.md) builds the same install when you pick DuckDB.

| Var | Default | Meaning |
|---|---|---|
| `KET_DUCKDB_PATH` | `<KET_DATA_DIR>/analytics.duckdb` | the database file; absolute, its directory writable, not on a tmpfs (boot refuses otherwise) |
| `KET_DUCKDB_MEMORY_LIMIT` | half the container's memory limit (or of RAM) | DuckDB `memory_limit`, e.g. `4GB` |
| `KET_DUCKDB_THREADS` | schedulers online | DuckDB `threads` |
| `KET_DUCKDB_BACKUPS` | `2` | daily copies of the checkpointed file kept in `backups/` next to it; `0` = none |

Limits:

- One node owns the file. Boot refuses `duckdb` with `KET_CH_CLUSTER` set or `KET_ROLES` other than `all`, and the
  node refuses to start while connected to other nodes. A second process cannot open the file while Ket runs.
- One writer: ingest batches, rollups, retention deletes and identity squash share it. Long deletes run in slices of
  100 000 rows, and the WAL buffers ingest meanwhile.
- A query that hits its timeout returns `timeout` on time, but DuckDB has no interrupt: the statement finishes in
  the background. Reads run 4 at a time; more wait their turn within their timeout.
- The SQL editor has no database users on DuckDB: each env gets a schema of views, and Ket checks every statement on
  DuckDB's parse tree (one `SELECT` over that env's views; no other schema, file, settings or table-reading
  function). The isolation is Ket's check, not a database boundary.
- Restore a backup: stop Ket, replace the file with a copy from `backups/`, start Ket.

## Apache Doris

Doris is reached over the MySQL protocol (queries, DDL) and HTTP Stream Load (ingest).

| Var | Default | Meaning |
|---|---|---|
| `KET_DORIS_URL` | required | `mysql://user:pass@fe-host:9030/ket` |
| `KET_DORIS_READ_URL` | none | a second FE for reads |
| `KET_DORIS_HTTP_URL` | `http://<KET_DORIS_URL host>:8030` | FE HTTP endpoint for Stream Load |
| `KET_DORIS_USER` / `KET_DORIS_PASSWORD` | none | replace the credentials of the URLs (no URL escaping needed) |
| `KET_DORIS_REPLICATION` | `1` | `replication_num` of every Ket table; use 3 on a production cluster |
| `KET_DORIS_UDF_URL` | `<KET_PUBLIC_URL>/_ket/doris/ket-udf.jar` | where the BEs fetch the `ket_funnel` UDAF jar |

Setup:

1. Run Doris 2.1 or newer (Ket needs labeled explicit transactions with `INSERT … SELECT`). `ket-setup` runs
   `apache/doris` FE and BE 4.1.5 for you; the host needs `vm.max_map_count` of 2000000 or more.
2. Give Ket a user that can create a database and tables. Ket creates the database (`CREATE DATABASE IF NOT
   EXISTS`) and its tables at boot.
3. Make the BE addresses reachable from Ket: Stream Load goes to the FE, which redirects (307) to a BE.
4. `ket doctor` checks the connection, the Doris version and the clock skew.

Ket's tables are distributed by a hash of their most distinct key column (`BUCKETS AUTO`). Time-limited tables
(ingest warnings, script logs and invocations, AI eval results, policy assignments) use dynamic day partitions;
other retention runs in Ket's hourly Janitor.

Funnels run through the `ket_funnel` UDAF: the image builds its jar and Ket serves it at `/_ket/doris/ket-udf.jar`;
at boot Ket registers the function (again when the jar's md5 changes). A build without the jar registers nothing,
and funnel insights are then refused with `capability_missing` naming `ket_funnel`, like a ClickHouse function with
no Doris equivalent. The SQL editor runs as a per-env Doris user with row policies. Physical purge is left to
Doris's own compaction.

### Tested by fakes

Doris is never run in Ket's CI or tests. The Doris backend is proven with golden SQL per migration and query, a fake
MySQL-protocol server and a fake Stream Load endpoint (redirects, labels, rejected rows, timeouts). They check the
protocol and the SQL Ket sends, not how a real Doris executes it: several points (aggregate state column syntax,
`hll_hash(NULL)`, string to `VARIANT` parsing on Stream Load, long `VARCHAR` key columns, physical purge) are
marked unverified in plan 11 §7.5. Treat Doris as tested by fakes until you have run it against your own cluster,
and report what fails.
