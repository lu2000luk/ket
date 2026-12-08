# 29 — QuestDB analytics backend

Status: Later plan · 2026-12-08. Owner ruling R-48 (10-decisions Part 2). Roadmap **Later** (09, #591–#599); none of these rows is in a milestone or the v1 release gate. This file is binding for QuestDB as the fourth value of `KET_ANALYTICS_DB`, next to ClickHouse, DuckDB and Doris. It extends 11 (the `Ket.Analytics` seam, the dialect behaviour, the parity rules, `ket migrate`, the setup CLI) and changes none of its decisions for the other three backends; where this file disagrees with 11 about QuestDB, this file wins.

Why a new file: 11 was written for three backends that all have row deletes, a SQL-level fold or a UDAF, nested types, and either database users or a parser Ket can use for editor isolation. QuestDB's open-source edition has none of these, so its parity story needs its own capability values, fallbacks and an honest list of gaps. It is also the first backend that is a time-series database first, which fits the OTel, request-trace and KRM tables better than the event tables.

QuestDB facts below come from questdb.com/docs, github.com/questdb/questdb and Docker Hub as read on 2026-12-08 (§3 names the page of each fact). **[verify]** marks a fact not confirmed on a primary source page (taken from a search summary, or inferred from a page not mentioning it); the build row confirms it against the pinned release, records the result in the issue and only then lands.

## 1. Goals and non-goals

Goals

- **G1 Fourth backend.** `KET_ANALYTICS_DB=questdb` runs Ket on a QuestDB server (open-source edition, Apache 2.0) through the same `Ket.Analytics` seam, with no context outside `lib/ket/analytics/**` naming QuestDB.
- **G2 Parity where QuestDB can reach it.** Every ingest writer, insight kind, rollup, retention TTL, DSR path, cohort, store, export and the SQL editor work and return the same results as ClickHouse on the shared suite (R-25 "full parity"). Where QuestDB cannot compute something in SQL, Ket finishes it in Elixir or keeps a helper row in the app DB, so the result is still the same. What stays different is listed in §4 and tested as a known gap, never hidden.
- **G3 Time-series first.** OTel metrics, request traces and KRM samples use QuestDB's native `SAMPLE BY`, `LATEST ON` and `ASOF JOIN`, so the tables QuestDB is built for run at least as well as on ClickHouse.
- **G4 Moves in and out.** `ket migrate` moves an install between QuestDB and each other analytics kind; `ket-setup`, compose and Helm offer QuestDB like Doris.
- **G5 Every feature is an Op** (R-3): backend status, capability flags and the new maintenance actions are Ops, so REST, MCP, scripts and the dashboard see the same thing.

Non-goals

- No QuestDB Enterprise requirement. Enterprise features (replication, RBAC, TLS, tiered storage, `BACKUP DATABASE`) are used only when present and detected (§17); nothing in parity depends on them.
- No embedded QuestDB: its embedded mode is a Java library inside a JVM (§3.5), which the BEAM cannot host, so QuestDB is always a server. The single-file binary keeps DuckDB as its embedded backend.
- No cluster mode on the open-source edition (one server; an Enterprise read replica only as a read URL, §15).
- No hybrid "time-series tables on QuestDB, the rest on ClickHouse" in these rows (§18 idea 9, not included).
- No new analytics features for the other backends, except where a QuestDB fallback is cheaper as shared code (the Elixir funnel fold, §10.2).
- No benchmarks run by agents (owner rule); `bench-load --backend questdb` is a harness switch only.

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| `Ket.Analytics` seam, backend behaviour, `Capabilities`, `Schema`, `Rollups`, `Janitor`, `Freeze` | 11 §3, #191; `server/lib/ket/analytics/*.ex` | the QuestDB backend implements the same behaviour; new capability values (§5.3) |
| Dialect behaviour (`Ket.Analytics.Dialect`, ~80 callbacks, optional `rewrite/1`) | 11 §3.4; `dialect.ex`, `dialect/{ch,duckdb,doris}.ex` | `Dialect.QuestDB` maps every callback (§6.3) |
| ClickHouse-SQL compat rewriters | `Ket.Analytics.DuckDB.Compat` (#194), `Ket.Analytics.Doris.Compat` (#197) | QuestDB takes the Doris path: a statement-time rewrite of the compilers' ClickHouse SQL (§6.4) |
| Doris literal inliner (fuzz-tested) | `Dialect.Doris.render/2`, #196 | the REST fallback path inlines literals the same way (§5.2) |
| DuckDB layouts: exploded uniq rollups, `__seed` columns, sentinel values | 11 §7.3, `Ket.Analytics.DuckDB.Layout` | QuestDB rollups are exploded the same way (§9) |
| Elixir funnel-fold oracle (test-only) | `test/support/funnels_oracle.ex`, #192 | promoted to production as the client fold (§10.2) |
| Shared suite `Ket.AnalyticsCase`, `parity/2`, goldens per dialect, `mix ket.golden.update` | 11 §8, #192 | `questdb` is the fourth parameter and golden folder (§16) |
| Write freeze, `ket migrate` engine, keyset reads, verification | 11 §10, #200 | the `questdb` kind on both sides (§13) |
| `ket-setup`, `bill.toml`, compose dev deps, Helm chart | 11 §12, #203, #204; `deploy/` | managed and existing QuestDB (§14) |
| Postgrex | `Ket.Repo.PG` (app DB) | the SQL client over QuestDB's PG wire (§5.2) |
| OTel tables, request traces, KRM tables | 12 §6.2 #235, 13 #258, 26 §12 #552 | the time-series query paths (§10.6–§10.8) |
| Fakes `Ket.Test.FakeMySQL`, `FakeStreamLoad` | 11 §8 | pattern for `Ket.Test.FakeQuestDB` (§16) |

## 3. QuestDB facts

### 3.1 Version and license ([releases](https://github.com/questdb/questdb/releases), [10.0.0](https://github.com/questdb/questdb/releases/tag/10.0.0), [10.2.0](https://github.com/questdb/questdb/releases/tag/10.2.0), [Docker Hub tags](https://hub.docker.com/r/questdb/questdb/tags), [repository](https://github.com/questdb/questdb), [Enterprise](https://questdb.com/enterprise/))

- Latest stable: **10.2.0** (GitHub "Latest", 2026-11-10); Docker tag `questdb/questdb:10.2.0` exists (pushed 2026-11-10, same digest as `latest`; a `10.2.0-rhel` variant too). Earlier: 10.1.0 (2026-10-22), 10.0.1, 10.0.0 (2026-08-06), 9.4.3 (2026-06-15). The pin is **10.2.0**; it is also the floor (§15), because `DEDUP SKIP KEYS` (§3.3) arrived in it.
- Open-source edition: **Apache-2.0**. It has the built-in `admin` user and one read-only PG-wire user (off by default).
- Enterprise only: RBAC (column level), TLS on every protocol, users/groups/service accounts and SSO, replication with read replicas and failover, tiered storage (Parquet/Iceberg on S3, Azure Blob, GCS) and storage policies (`TO PARQUET`, `TO REMOTE`, `DROP LOCAL`, `DROP REMOTE`), `BACKUP DATABASE` with incremental backups and point-in-time recovery. On Enterprise a non-zero table TTL is rejected in favour of storage policies ([TTL](https://questdb.com/docs/concepts/ttl/), [storage policy](https://questdb.com/docs/concepts/storage-policy.md)), and ILP over HTTP is off by default ([ingestion config](https://questdb.com/docs/configuration/ingestion/)).
- 10.0.0 (2026-08) added **QWP**, a binary columnar protocol over WebSocket on port 9000 for ingest (`/write/v4` [verify]) and queries (`/read/v1` [verify]); QuestDB now recommends it for new clients and calls ILP and PG wire compatibility protocols ([wire protocols](https://questdb.com/docs/connect/wire-protocols/overview/)). Official clients: Java, C/C++, Rust, Python (full QWP), Go, .NET (beta), Node, Ruby, browser JS ([clients](https://questdb.com/docs/connect/overview/)). **No Elixir or Erlang client** ([hex.pm search](https://hex.pm/packages?search=questdb)).

### 3.2 Ingest and query interfaces ([ILP overview](https://questdb.com/docs/ingestion/ilp/overview/), [ILP compatibility](https://questdb.com/docs/connect/compatibility/ilp/overview.md), [ingestion config](https://questdb.com/docs/configuration/ingestion/), [PG wire](https://questdb.com/docs/connect/compatibility/pgwire/overview.md), [PG config](https://questdb.com/docs/configuration/postgres-wire-protocol/), [REST](https://questdb.com/docs/reference/api/rest/), [min HTTP server](https://questdb.com/docs/configuration/http-min-server/))

- Ports: 9000 HTTP (QWP, ILP over HTTP, REST, Web Console), 8812 PG wire (default login `admin`/`quest`), 9009 ILP over TCP (`line.tcp.enabled`), 9003 minimal HTTP (`/status` health, `/metrics` Prometheus when `metrics.enabled=true`, which defaults to false; the `sys.metrics` table is on by default, [metrics](https://questdb.com/docs/operations/logging-metrics.md)).
- **ILP over HTTP** (`POST /write` [verify path], `/ping` → 204): a request is one transaction only when it holds rows of a single table; across tables it is not atomic. Errors come back to the client; auto-creating a column commits implicitly even if the request fails. `ipv4` columns cannot be auto-created over ILP. **ILP over TCP** has no transactions and no error reporting, so Ket never uses it.
- **PG wire:** `INSERT` with bind parameters, batches and the extended protocol work; not supported: `COPY FROM STDIN`, SSL (open source), `DELETE`; the page also lists `HAVING`, `OFFSET`, `DISTINCT ON` and `ON CONFLICT` as missing [verify `HAVING`].
- **REST:** `/exec` is deprecated and renamed `/api/v1/sql/execute` (GET only, runs DDL, `INSERT`, `UPDATE`, no bind parameters); `/api/v1/sql/validate` compiles without running; `/imp` imports CSV (multipart); `/exp` exports CSV, or Parquet with `fmt=parquet`.

### 3.3 SQL ([SAMPLE BY](https://questdb.com/docs/query/sql/sample-by.md), [JOIN](https://questdb.com/docs/query/sql/join.md), [window functions](https://questdb.com/docs/reference/function/window/), [aggregates](https://questdb.com/docs/reference/function/aggregation/), [UPDATE](https://questdb.com/docs/reference/sql/update/), [modifying data](https://questdb.com/docs/operations/modifying-data.md), [materialized views](https://questdb.com/docs/concepts/materialized-views/), [TTL](https://questdb.com/docs/concepts/ttl/), [CREATE TABLE](https://questdb.com/docs/query/sql/create-table.md), [deduplication](https://questdb.com/docs/concepts/deduplication/), [JSON](https://questdb.com/docs/reference/function/json/), [UNNEST](https://questdb.com/docs/query/sql/unnest.md), [pattern matching](https://questdb.com/docs/query/functions/pattern-matching.md), [docs index](https://questdb.com/docs/llms.txt))

- `SAMPLE BY` (units `n` … `y`, needs a designated timestamp) with `FILL(NONE|NULL|PREV|PREV(col)|LINEAR|constant)`, `ALIGN TO CALENDAR` (default) with `TIME ZONE` and `WITH OFFSET`, `FROM`/`TO` bounds; `SUBSAMPLE` (10.1.0); `GROUPING SETS`, `ROLLUP`, `CUBE` (10.2.0); `LATEST ON … PARTITION BY`; CTEs (`WITH`), `UNION`/`EXCEPT`/`INTERSECT`, `PIVOT`, `DECLARE`, and `CREATE VIEW` (9.3.0).
- Joins: INNER, LEFT, RIGHT, FULL (9.1.0), CROSS, LATERAL (9.3.5), `ASOF` and `LT` with `TOLERANCE`, `SPLICE`, `HORIZON`, `WINDOW JOIN` (beta).
- Window functions: `row_number`, `rank`, `dense_rank`, `percent_rank`, `cume_dist`, `ntile`, `nth_value`, `first_value`, `last_value`, `lag`, `lead`, `avg`, `sum`, `count`, `min`, `max`, stddev/variance/covar/corr, `percentile_cont`, `percentile_disc`; `ROWS` and `RANGE` frames, named `WINDOW`.
- Aggregates: `count_distinct` (exact); `approx_count_distinct(x, precision)` (HyperLogLog, **IPv4, INT and LONG only**, no mergeable state); `approx_percentile(v, p | p[], precision)` (HdrHistogram, **non-negative input only**), `approx_median`; exact `percentile_cont`/`percentile_disc` (all values in memory); `mode`, `string_agg`, `array_agg` (`DOUBLE[]`), `first`, `last`, `arg_min`, `arg_max`.
- **No `DELETE`.** Rows leave through `ALTER TABLE … DROP PARTITION`, `TRUNCATE`, TTL, or copy-filter-rename. `UPDATE` exists but cannot change the designated timestamp, **cannot use `FROM` or a join on WAL tables**, and is rejected on Parquet partitions.
- Materialized views: GA since 8.3.1; refresh `IMMEDIATE` (default, on base commits), `MANUAL`, `EVERY <interval>`, `PERIOD (LENGTH … TIME ZONE … DELAY …)`, optional `DEFERRED`; joins only in aggregating views (`WITH BASE`; changes to joined tables do not refresh); their own TTL; passthrough views and row-level `EXPIRE ROWS WHEN` / `KEEP LATEST` / `KEEP N HIGHEST` (10.2.0); Live Views (beta, 10.0.0) for window-function results.
- TTL (8.2.2): `CREATE TABLE … PARTITION BY DAY TTL 7 DAYS`, `ALTER TABLE t SET TTL …`; whole partitions only, a multiple of the partition size.
- `PARTITION BY NONE|HOUR|DAY|WEEK|MONTH|YEAR`, fixed at creation (`NONE` is the SQL default and is non-WAL).
- Dedup: `DEDUP UPSERT KEYS(…)` (last write wins) or `DEDUP SKIP KEYS(…)` (first write wins, 10.2.0; older servers silently treat SKIP as UPSERT); WAL only; the designated timestamp must be a key.
- JSON: `json_extract(doc, path)::type` on `VARCHAR` with a static JSONPath subset (`$`, `.field`, `[n]`); `UNNEST` over `DOUBLE[]` and over JSON arrays in `VARCHAR` (`UNNEST(v COLUMNS(…))`, 9.3.5).
- Regex: `~`, `!~`, `regexp_replace`, `LIKE`/`ILIKE` on the **Java** regex engine; no `regexp_extract` found [verify].
- Not found in the docs, so taken as absent [verify]: map, struct or nested column types; lambdas or array folds over non-double values; anything like ClickHouse `windowFunnel`, `retention` or `arrayJoin` on strings.
- 10.0.0 added opt-in per-query memory caps [verify syntax]; 10.1.0 made INT arithmetic wrap at 32 bits and rejects malformed intervals like `'1min'`.

### 3.4 Types ([data types](https://questdb.com/docs/reference/sql/datatypes/))

`boolean`, `byte`, `short`, `char`, `int`, `long`, `float`, `double`, `date` (ms), `timestamp` (µs), `timestamp_ns` (9.1.0), `symbol` (32-bit dictionary index), `varchar` (UTF-8, recommended), `string` (UTF-16, legacy), `uuid`, `ipv4`, `long256` (equality only), `binary`, `geohash(n)`, `decimal(p, s)` (native since 9.2.0), `DOUBLE[]` up to 32 dimensions (the only array element type). `interval` exists in expressions only.

### 3.5 Ops ([WAL](https://questdb.com/docs/concepts/write-ahead-log/), [checkpoint](https://questdb.com/docs/query/sql/checkpoint.md), [backup](https://questdb.com/docs/operations/backup.md), [Parquet](https://questdb.com/docs/concepts/parquet.md), [capacity planning](https://questdb.com/docs/getting-started/capacity-planning.md), [quick start](https://questdb.com/docs/getting-started/quick-start.md), [embedded](https://questdb.com/docs/connect/java-embedded.md))

- WAL is the default for partitioned tables (`cairo.wal.enabled.default=true`); dedup needs WAL; `ALTER TABLE … SET TYPE WAL` needs a restart. Default commit mode is `nosync`; 10.2.0 adds an opt-in `cairo.commit.mode=adaptive` that survives power loss.
- Backups (open source): `CHECKPOINT CREATE`, copy the files with an external tool, `CHECKPOINT RELEASE`; restore by an empty `_restore` file; same major version on restore; checkpoints are not supported on Windows hosts. `SNAPSHOT PREPARE/COMPLETE` is deprecated.
- Parquet: `read_parquet()`, `COPY … TO … WITH FORMAT PARQUET` (async, server-side files), `/exp?fmt=parquet`, `ALTER TABLE … CONVERT PARTITION TO PARQUET|NATIVE` in every edition (never the active partition), table-level `FORMAT PARQUET` (9.4.3).
- Sizing: at least 8 GB RAM for basic workloads (32 GB advanced), `ulimit -n` and `vm.max_map_count` at 1 048 576, no NFS.
- Distribution: Docker image `questdb/questdb`, Linux tarball with bundled JRE, Windows exe (service), Homebrew (Apple Silicon only since 10.1.0), a "no JVM" download; built on GraalVM CE since 9.2.0. Embedded = a JAR inside a JVM (`CairoEngine`), so server only for Ket.

## 4. Parity position (read this first)

The owner rule is "CH/DuckDB/Doris full parity" (R-25). QuestDB is held to the same rule; the table says how each area gets there. "SQL" means QuestDB computes it; "Ket" means QuestDB returns compact rows and Elixir finishes the result (§6.5); "app DB" means a helper row in Ket's app database (Postgres, SQLite or Turso, adapter-neutral per 01 §5.3); "gap" means the result is the same but a limit differs, listed in `Ket.Analytics.Capabilities` and in the shared suite.

| Area | Path on QuestDB | Same results as ClickHouse? | Gap |
|---|---|---|---|
| Ingest, replay exactly once | ILP over HTTP + `DEDUP SKIP KEYS` + insert-token table (§8) | yes | none |
| Trends, stickiness, lifecycle, web, revenue, groups, experiments, release health, time heatmap, AI and script observability | SQL through the compat rewrite (§6.4) | yes | JSON properties are parsed per row (`json_extract`), slower than ClickHouse JSON sub-columns (§18 idea 3 closes most of it) |
| Funnels (ordered, strict, unordered, exclusions), correlation, cohort two-step rule, experiment funnel metrics | SQL selects `(user, ts, step mask)` rows; the fold runs in Ket (§10.2) | yes (the oracle all four backends are tested against) | a funnel whose step rows exceed `KET_QUESTDB_CLIENT_ROWS` (default 20 000 000) fails with `query_too_large` and a sampling hint where ClickHouse would finish |
| Retention | SQL (conditional aggregates per user) | yes | none |
| Paths | SQL window functions (`lead`, `row_number`) for transitions; long sequences and cleaning rules in Ket (§10.4) | yes | the same row cap |
| Cohorts, actors, static lists | SQL; lists through `UNNEST` of a JSON array literal or a temp table (§10.5) | yes | none |
| Rollups (`event_hourly`, `web_hourly`, …) | materialized views with exploded uniq keys (§9) | yes | more rollup rows (one per bucket and distinct user) |
| Non-time aggregates (`users`, `user_devices`, …) | daily views merged at read time; versioned rows read latest-per-key (§9.3) | yes | reads cost more than ClickHouse's merged states |
| DSR erase | `UPDATE` tombstones the subject's rows and blanks every non-key column at once; a partition rewrite drops the husks in the purge window (§11.1) | yes (erased rows invisible at once) | rows are physically gone after the weekly rewrite (inside C-P24's 7-day p95), not after a ClickHouse mutation |
| DSR pseudonymize, squash, unmerge | chunked `UPDATE … SET c = CASE …` (no `UPDATE … FROM` on WAL tables, §11.3) | yes | more statements than one `UPDATE … FROM`; Ket waits for WAL apply |
| Retention TTLs | table `TTL` for fixed TTLs; per-row TTLs by whole-partition drops and Janitor tombstones (§11.2) | yes | more write work than ClickHouse TTL merges |
| Physical purge | partition rewrite (§11.1) | yes | O(partition) per affected partition |
| Exports | `/exp` streams (CSV or `fmt=parquet`) read and uploaded by Ket (Export.Local) | yes | no server-side push to S3/Azure (as Doris non-S3 sinks) |
| SQL editor, raw `questdb` dialect | per-env views plus Ket's table-reference check (§12) | yes | isolation is Ket's check, not a database boundary (as DuckDB, accepted under R-1) |
| `EXPLAIN ESTIMATE` | `EXPLAIN` gives a plan without row estimates | n/a | the estimate badge says "no estimate on QuestDB" (hidden by capability) |
| Per-query memory limit | 10.0 per-query memory caps [verify] | yes if confirmed | else server-wide only, like DuckDB |
| `max_rows_to_read` | none | n/a | as DuckDB: covered by `max_range_days` and the timeout; its tests stay ClickHouse-only |
| Cluster | one server; Enterprise replica as read URL | n/a | `cluster: false` |
| `IPv6`, `UInt64` above 2^63, `Map` and `Array(String)` columns | text and signed `LONG` (§6.2) | yes | slower filters on them |

**Unsupported, with a clear error and disabled UI:** nothing user-facing. Row estimates answer `unsupported_feature` (501) naming QuestDB and the dashboard hides the badge by capability (`estimate: false`), not by backend name; cluster options are refused at boot. If the pinned release lacks a function §6.3 relies on (each marked [verify]), the build row moves that construct to the Ket fallback of §6.5 rather than to "unsupported".

**What the parity tests do about the gaps** (§16): the shared suite runs every insight, store and editor test on QuestDB with result parity against ClickHouse; the row cap has its own test that pins `query_too_large` on QuestDB and success elsewhere; the purge test checks that erased rows are invisible at once and husks are gone after the rewrite job; the estimate and `max_rows_to_read` tests exclude QuestDB with the reason in the tag.

## 5. Backend design

### 5.1 Modules

```
lib/ket/analytics/questdb.ex              @behaviour Ket.Analytics.Backend (registered as :questdb in @backends)
lib/ket/analytics/questdb/pg.ex           Postgrex pools (:write, :read, :batch) over PG wire
lib/ket/analytics/questdb/http.ex         Finch: /write (ILP), /exp (streams), /api/v1/sql/execute, /status
lib/ket/analytics/questdb/ilp.ex          ILP line encoder (iodata), column typing from the layout
lib/ket/analytics/questdb/layout.ex       per Schema table: designated timestamp, partition, dedup keys, symbols, TTL, extra columns
lib/ket/analytics/questdb/migrator.ex     priv/questdb/migrations runner (statement by statement, idempotent)
lib/ket/analytics/questdb/compat.ex       ClickHouse SQL → QuestDB SQL rewrite (Dialect.rewrite/1)
lib/ket/analytics/questdb/client_fold.ex  funnels, window funnels and long paths over streamed rows (§10.2)
lib/ket/analytics/questdb/rollups.ex      materialized view DDL from Ket.Analytics.Rollups specs, refreshes
lib/ket/analytics/questdb/tombstone.ex    DSR and Janitor deletes as UPDATE tombstones; partition rewrite (§11)
lib/ket/analytics/questdb/editor.ex       per-env views and the table-reference check (§12)
lib/ket/analytics/questdb/wal.ex          WAL apply waits, suspended-table detection (§17)
lib/ket/analytics/dialect/questdb.ex      Ket.Analytics.Dialect implementation
lib/ket/query/funnels/fold.ex             the funnel fold (the oracle, promoted from test/support)
priv/questdb/migrations/NNNN_name.sql     same versions and names as priv/ch/migrations
priv/questdb/sql_views/env.sql            editor view templates
```

### 5.2 Transport

- **Batches:** ILP over HTTP on port 9000, one request per batch and table (§8). Simple text, transactional per table, errors returned with the failing line, and no client library needed (Finch).
- **SQL:** PG wire on port 8812 through **Postgrex** (already locked for `Ket.Repo.PG`), extended protocol with bind parameters, for DDL, `INSERT … SELECT`, `UPDATE`, reads and the editor; `Dialect.render/2` turns `{name:Type}` into `$n`. **[verify first, at #591 start]** Postgrex's connection bootstrap (its `pg_type` query) against QuestDB's partial `pg_catalog`. Fallback if it fails: `/api/v1/sql/execute` with literals inlined by the Doris inliner, long id lists loaded into temp tables over ILP (§10.5) so statements stay under the server's request-line limit [verify `http.request.header.buffer.size` default], and reads paged.
- **Streams:** `GET /exp?query=…` (CSV, or `fmt=parquet`) for exports, `ket migrate` source reads and the client fold's rows; consumed as a Finch stream, never buffered whole.
- **Health:** `/status` on 9003 and `SELECT 1`.
- QWP (binary WebSocket, §3.1) is not used in these rows: no Elixir client exists, and ILP/PG wire stay supported as compatibility protocols. §18 idea 8 plans a Ket QWP client once QuestDB documents an ILP sunset or a budget needs it.
- Pools: Postgrex `:write` 4, `:read` 16, `:batch` 4; Finch pool for `/write` and `/exp`. `KET_QUESTDB_PG_URL` and `KET_QUESTDB_URL` (§15).

### 5.3 Capabilities

New flag values are added to `Ket.Analytics.Capabilities` (types, the dashboard's capability list); the other backends keep theirs.

| Flag | ClickHouse | DuckDB | Doris | QuestDB | Used by |
|---|---|---|---|---|---|
| `name` | `:clickhouse` | `:duckdb` | `:doris` | `:questdb` | health, settings |
| `cluster` | yes | no | yes | no | boot preflight, migrate |
| `native_ttl` | yes | no | `:partial` | `:partial` (table `TTL` drops whole partitions; per-row TTLs → Janitor) | Retention.Stores, Janitor |
| `insert_dedup` | `:token` | `:token_table` | `:label` | `:dedup_keys` (new: `DEDUP SKIP KEYS` + token table) | Batcher, migrate |
| `rollups` | `:mv` | `:writer` | `:writer` | `:mv` (QuestDB materialized views, `IMMEDIATE` refresh) | Rollups, Batcher |
| `uniq_state` | `:sketch` | `:exploded` | `:hll` | `:exploded` | `Dialect.merge/2`, migrate reseed |
| `delete_predicate` | `:any` | `:any` | `:key_only` | `:tombstone` (new: `UPDATE` sets `ket_del` and blanks columns) | DSR, Retention |
| `update` | `:mutation` | `:sync` | `:sync` | `:case_chunks` (new: no `UPDATE … FROM`; WAL-applied, Ket waits) | Squash, Unmerge, DSR |
| `physical_purge` | `:mask` | `:rewrite` | `:compaction` | `:rewrite` (partition rewrite) | PhysicalPurge |
| `fold` | `:native` | `:native` | `:udaf` | `:client` (new: Elixir fold over streamed rows) | Funnels, Cohorts |
| `canon` | `:udf` | `:macro` | `:join` | `:join` | Filter, user-counting compilers |
| `editor_isolation` | `:db_users` | `:parse_tree` | `:db_users` | `:view_check` (new: env views + Ket's reference check) | Insights.SQL |
| `server_export` | `[:s3, :azure, :url, :file]` | `[:file]` | `[:s3]` | `[]` (Ket streams `/exp` and uploads) | Pipelines.Export |
| `sample` | `:sample_clause` | `:hash_predicate` | `:hash_predicate` | `:hash_column` (new: `ket_sh` written at ingest, §6.1) | Sampling, Funnels, Correlation |
| `async_query` | yes | no | yes | yes (`CANCEL QUERY` on the id from `query_activity()` [verify both names]) | Insights.Async |
| `body_input` | yes | no | no | no | Cohorts |
| `estimate` | yes | yes | yes | no (new flag, default true) | SQL editor badge, `estimate/2` |
| `client_rows` | nil | nil | nil | `KET_QUESTDB_CLIENT_ROWS` (new: row cap of the client fallbacks) | Funnels, Paths |

## 6. Feature mapping

### 6.1 Table layouts

`Ket.Analytics.QuestDB.Layout` maps each `Ket.Analytics.Schema` table to a stored form. Every table is a partitioned WAL table with a designated timestamp, because dedup, TTL and materialized views all need one.

| ClickHouse form (11 §4.1) | QuestDB form | Designated timestamp | Dedup | Notes |
|---|---|---|---|---|
| `MergeTree` (`ingest_warnings`, `heatmap_points`, `script_invocations`, `script_logs`, `object_refs`, `policy_assignments`, `ai_semantic_cache`, `ai_eval_results`, `otel_spans`, `otel_logs`, `otel_metrics`, `krm_samples`) | `:append` | the row's time column | `SKIP KEYS(ts, ket_rid)`; `ket_rid` (LONG) = 64-bit hash of (batch token, row index) set by the writer | a replay is skipped row by row |
| `ReplacingMergeTree` with a unique id (`events`, `ai_requests`, `ai_bodies`, `consent_records`, `request_traces`, `edge_http_logs`, `otel_traces`) | `:unique` | `ts` | `SKIP KEYS(ts, env_id, <id>)` | first write wins, so a replay never overwrites a tombstone |
| `ReplacingMergeTree(version[, is_deleted])` and tables re-written by key with a new `ts` (`user_properties`, `group_properties`, `cohort_members`, `user_id_overrides`, `user_kv_changes`, `revenue_events`, `user_behavior_vectors`, `ai_satisfaction_estimates`, `feedback_texts`, `release_sessions`, `crash_occurrences`, `feedback`) | `:versioned` | `ket_vts` = the version as a timestamp (milliseconds on every such table [verify per table]), else the write time | `SKIP KEYS(ket_vts, env_id, <CH key>)` | reads take the latest row per key (§9.3); `is_deleted` kept |
| `AggregatingMergeTree`/`SummingMergeTree` MV targets with a time bucket (`event_hourly`, `web_hourly`, `sessions`, `ai_spend_daily`, `ai_spend_15m`, `release_health_daily`, `flag_eval_counts`, `user_event_counts`) | `:view` | the bucket | — | `CREATE MATERIALIZED VIEW … SAMPLE BY` (§9.1) |
| `AggregatingMergeTree` without time (`users`, `user_devices`, `user_platforms`, `group_activity`, `flag_exposures`) | `:daily_view` | day | — | daily view merged across days at read (§9.3) |

Extra columns only QuestDB has (listed in the layout; left out of describe, DSR exports and the migrate checksum, like DuckDB's `__k` columns): `ket_rid` (`:append`), `ket_vts` (`:versioned`), `ket_del` (BOOLEAN tombstone on every table with subject columns, §11.1) and `ket_sh` (INT 0–9 999, the sampling hash of `distinct_id`, on `events` and every table Ket samples, computed by the encoder).

Partitions: `DAY` for `events`, `otel_*`, `request_traces`, `edge_http_logs`, `krm_samples`, `script_logs`, `script_invocations`, `ai_requests`, `ai_bodies`, `heatmap_points`; `MONTH` for the rest (`HOUR` adds files without helping Ket's ranges). `env_id`, `event` and the ClickHouse `LowCardinality(String)` columns become `SYMBOL` with `CAPACITY` from the layout; `env_id` gets a symbol index on the `DAY` tables only if the build row shows a gain (9.4.0 posting indexes).

### 6.2 Types

| ClickHouse | QuestDB | Notes |
|---|---|---|
| `UUID` | `uuid` | |
| `DateTime64(3, 'UTC')`, `DateTime` | `timestamp` (µs, UTC) | the writer keeps ms precision; `timestamp_ns` not used |
| `Date`, `Date32` | `date` | |
| `String` (text) | `varchar` | |
| `String` holding bytes (`ai_bodies.request/response`, `crash_occurrences.payload`) | `binary` [verify ILP and Postgrex round-trip], else `varchar` hex | the readers select `hex(…)` already |
| `LowCardinality(String)`, `Enum8` | `symbol` | enum names stored; ordered comparisons use the layout's rank map |
| `JSON`, `Map(K, V)`, `Array(String)`, `Tuple` | `varchar` holding JSON text | canonical encoding (sorted keys; duplicate keys removed first-wins, as today) |
| `Array(Float64)` (behavior vectors) | `DOUBLE[]` | vector maths in Ket where array functions are missing (§6.5) |
| `IPv6` | `varchar` canonical text | QuestDB has `ipv4` only |
| `IPv4` | `ipv4` | pre-created, never auto-created over ILP |
| `UInt8`, `Int8`, `Int16`, `UInt16`, `Int32` | `byte`/`short`/`int`, unsigned widened one size | integer NULL is the type's minimum value [verify]; Ket never stores those minima; counts are cast to `long` (10.1 wraps `int` arithmetic at 32 bits) |
| `UInt32`, `Int64`, `UInt64` | `long` (`UInt64` two's complement, hashes only) | |
| `Float32`, `Float64` | `float`, `double` | |
| `Decimal(p, s)` | `decimal(p, s)` | money exact |
| `Bool` | `boolean` | |
| `AggregateFunction(…)` | none | views hold finalized values with exploded keys (§9) |

### 6.3 Dialect callbacks

"rewrite" means `Compat` produces the QuestDB text from the ClickHouse text the compilers write; "Ket" means the §6.5 fallback.

| Callback | QuestDB | Notes |
|---|---|---|
| `param/2`, `render/2`, `lit/1`, `quote_ident/1` | `{name:Type}` → `$n` bind parameters (Postgrex); inlined literals on the REST fallback; identifiers in double quotes | inliner fuzz test extended with QuestDB escapes |
| `final/1` | `:unique`/`:append`: the table filtered `NOT ket_del`; `:versioned`: the latest-per-key read (§9.3) | |
| `sample/2` | `(SELECT * FROM t WHERE ket_sh < <fraction × 10 000>) t` | deterministic per user like ClickHouse |
| `canon/2` | `coalesce(m.to_user_id, e.user_id)` with a `LEFT JOIN user_overrides_map m` added once per scope (Doris `:join`) | `user_overrides_map` is a view (`CREATE VIEW`, 9.3.0) over the latest `user_id_overrides` rows |
| `time_bucket/2`, `floor_hour/1`, `start_of_day/1`, `period_index/2` | `timestamp_floor('1h', ts)`, `'1d'`, `'1M'`, `'1w'` [verify Monday start; else shift by the ISO offset], `date_trunc` | |
| `to_tz/2`, `tz_offset/2`, `shift_local/4`, `local_date/1` | `to_timezone(ts, tz)`, `to_utc(ts, tz)`, `dateadd(unit, n, ts)` on the local wall clock | "convert, step, convert back" as on Doris |
| `date_diff/3`, `date_add_days/2`, `add_days/2` | `datediff(unit, a, b)` [verify argument order], `dateadd('d', n, x)` | |
| `from_unix_ms/1`, `from_unix_s/1`, `to_unix_ms/1`, `time_ms/1`, `to_datetime/1`, `now64/0` | casts on the µs epoch (`cast(x * 1000 AS timestamp)`, `cast(ts AS long) / 1000`), `now()` | |
| `arg_max/3`, `arg_min/3` | `arg_max(v, k)`, `arg_min(v, k)`; `-If` as `arg_max(CASE WHEN c THEN v END, CASE WHEN c THEN k END)` [verify null skipping] | |
| `uniq/3` | `count_distinct(x)` for `:exact` and `:approx` (exact, like DuckDB; `approx_count_distinct` takes only numbers); `-If` filters inside a `CASE` | never less exact than ClickHouse |
| `merge/2` | over exploded view rows: `:uniq` → `count_distinct(col)` plus the seed table (§9.1), `:arg_max`/`:arg_min` → `arg_max`/`arg_min` on the bucket, `:sum`/`:count` → `sum(c)` | |
| `quantiles/4` | `:exact` → `percentile_cont(x, q)` per q; `:approx` → `approx_percentile(x, [qs])` when the input cannot be negative (durations, sizes, costs: the layout marks them), else `percentile_cont` | |
| `count_if/1`, `sum_if/2` | `sum(CASE WHEN c THEN 1 ELSE 0 END)`, `sum(CASE WHEN c THEN x END)` | |
| `group_list/1` | `string_agg` into a JSON array text, or `array_agg` for doubles | |
| `array_join/2`, `unnest/1` | `UNNEST(col COLUMNS(v VARCHAR))` over JSON-text arrays, `LATERAL` where per-row [verify the JSON `COLUMNS` form on nested paths] | |
| `list_map/2`, `list_filter/2`, `list_sort/1`, `list_slice/3`, `list_has/2`, `list_concat/2`, `fold/3`, `funnel_states/1`, `inline_alias/2` | no lambdas over text: `list_has` → a text match on the canonical encoding; the rest belong to the funnel fold and path sequences, which take the client path (§10.2, §10.4) | |
| `window_funnel/3` | client fold (two-step cohort rule) | |
| `retention/1` | `max(c0)`, `max(c0) AND max(c1)`, … as columns per user | exact |
| `lag/3` | `lag(x, n, default) OVER (…)` | |
| `limit_by/2` | `row_number() OVER (PARTITION BY k ORDER BY …)` subquery with `rn <= n` | |
| `fill/6` | `SAMPLE BY <step> FROM a TO b FILL(<default>) ALIGN TO CALENDAR TIME ZONE <tz>` when the body buckets one table's designated timestamp; else a `LEFT JOIN` against a grid from `long_sequence(n)` | |
| `regex_match/2`, `regex_extract/3`, `regex_replace_all/3` | `x ~ re`; `CASE WHEN x ~ re THEN regexp_replace(x, '^.*?(' \|\| re \|\| ').*$', '$1') END`; `regexp_replace(x, re, by)` | Java regex: Ket validates user patterns as RE2 first (no backreferences or lookaround), keeps the 256-byte cap; goldens on Ket's own patterns |
| `hash64/1` | `ket_sh` for sampling; elsewhere `md5(x)` [verify] for sort keys only | values differ per backend; nothing persisted depends on them |
| `uuid_v7_time/1` | the row's `ts` where the id is the row's own id (the Ket sites [verify at build]); else Ket | |
| `json_string/1`, `json_text/2`, `json_keys/1`, `json_array_field/3`, `json_row/1` | `json_extract(col, '$.a.b')::varchar` (typed `::double` etc.); keys with dots or brackets cannot be written in the static path subset, so those properties are read in Ket [verify quoting]; `json_keys` and typed-property discovery read a sample into Ket; `json_row` builds text with `concat` | dotted keys stay a Ket-side rule (`%2E`) |
| `if_/3`, `multi_if/1`, `if_null/2` | `CASE`, `coalesce` | |
| `histogram/1` | `GROUP BY x` with `count()`, assembled in Ket | |
| `explain_estimate/1` | refused (`estimate: false`) | |
| `ttl_expired/1` | the Schema TTL with QuestDB time functions | Janitor |
| `str/1`, `lower/1`, `to_float/1`, `position/2`, `in_list/2`, `lookup/3`, `star_except/1`, `tuple_gt/2` | `cast(x AS varchar)`, `lower`, `cast(x AS double)`, `strpos` [verify], `x IN (…)`, `CASE` chain, explicit column list from the layout, expanded `OR` chain | |
| `rewrite/1` | `Ket.Analytics.QuestDB.Compat.rewrite/1` | §6.4 |

### 6.4 The compat rewrite

As on Doris (#197), compilers keep writing ClickHouse SQL; `Compat.rewrite/1` turns it into QuestDB SQL when a statement runs, with literals and comments masked. Beyond the function map of §6.3 it handles: `FINAL` and the `NOT ket_del` filter on every Ket table reference; `HAVING` → an outer `WHERE` over a derived table (QuestDB has no `HAVING` [verify]); `LIMIT n OFFSET m` → `LIMIT m, m + n`; `LIMIT n BY`; scalar `WITH … AS name` (inlined); derived-table aliases; `ANY` join strictness (a `row_number` subquery); `WITH FILL`; `count()` results cast to `long`. A statement that still names an unmapped ClickHouse function is refused with `capability_missing` (501) before it is sent (`Compat.unsupported/1`), so a gap is loud. Statements on the client path (§6.5) are chosen by the compiler from `capabilities().fold`, not by the rewriter.

### 6.5 Fallbacks

| Fallback | Where | How |
|---|---|---|
| **Ket (Elixir) post-processing** | the funnel fold (every funnel kind, exclusions, correlation reach, cohort two-step rule, experiment funnel metrics); path sequences beyond the window-function form; typed-property and JSON-key discovery; properties whose keys the static JSONPath cannot address; behavior-vector maths without array functions; `uuid_v7_time` off-row | QuestDB streams compact rows through `/exp` (§10.2); Ket folds per user in `Task.async_stream` over user ranges; `client_rows` bounds the scan; a Rust NIF under R-17 replaces the Elixir loop only if a budget misses |
| **App DB helpers** | `questdb_rewrites` (partition rewrite journal, crash-safe purge, §11.1); `questdb_erasures` (erased subject keys on `:versioned` tables during the WAL replay horizon, §8.3) | Ecto tables in the one migration set (01 §5.3); rows keyed by table and partition or by env and subject hash, so no new id prefix |
| **Unsupported, clear error, disabled UI** | row estimates; cluster options | `unsupported_feature` (501) naming QuestDB; the dashboard hides the control by capability |

## 7. Migrations, DDL and goldens

- `priv/questdb/migrations/NNNN_name.sql` carries every ClickHouse version and name (37 today, 0001 … 0262). No QuestDB install predates the backend, so a table's first version creates it at its final shape and ALTER-only versions up to the build are `-- ket:noop <reason>`; later versions mirror ClickHouse (`ALTER TABLE t ADD COLUMN IF NOT EXISTS c T` [verify `IF NOT EXISTS`; else the migrator checks `table_columns('t')`]). Headers (`ket:sql_exposed`, `ket:dsr`) are copied, so `ch-row-policy` and the parity test read them.
- Template vars: `{prefix}` (table-name prefix, §15: QuestDB has one database per server, so tests and side-by-side installs use prefixes), `{partition}` and `{ttl}` per table from the layout.
- DDL shape (`events`):

```sql
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {prefix}events (
  env_id SYMBOL CAPACITY 4096 CACHE,
  ts TIMESTAMP,
  event SYMBOL CAPACITY 65536 CACHE,
  uuid UUID,
  distinct_id VARCHAR,
  user_id UUID,
  -- … every ClickHouse column in order, types per §6.2 …
  properties VARCHAR,
  ket_sh INT,
  ket_del BOOLEAN
) TIMESTAMP(ts) PARTITION BY DAY WAL
DEDUP SKIP KEYS(ts, env_id, uuid);
```

- Materialized views are created by the migrator from `Ket.Analytics.Rollups` specs (`Ket.Analytics.QuestDB.Rollups.ddl/1`), not written by hand, and each has a DDL golden, so the rollup specs stay the one source.
- TTL mapping: fixed TTLs of server-clocked tables (`ingest_warnings` 30 d, `script_invocations` 30 d, `script_logs` 7 d, `ai_eval_results` 90 d, `policy_assignments` 180 d, `ket_insert_tokens` 7 d) become `TTL n DAYS` (day partitions; the TTL is a multiple of the partition by construction); views get their own `TTL` equal to the longest base retention; per-row TTLs (`retention_days` columns, the 0175 saturating TTLs, env retention) are the Janitor's (§11.2). On Enterprise, where a table TTL is rejected, fixed TTLs become Janitor partition drops too.
- Migrator: statements one by one (QuestDB DDL is not transactional), each idempotent; bookkeeping `{prefix}schema_migrations (applied_at TIMESTAMP, version LONG, server_version VARCHAR) TIMESTAMP(applied_at) PARTITION BY YEAR WAL DEDUP SKIP KEYS(applied_at, version)`; after DDL it waits until `wal_tables()` reports every Ket table applied and none suspended [verify columns]. `mix ket.analytics.migrate` and `Ket.Boot` dispatch as for the others.
- `analytics_migrations_parity_test.exs` gains `questdb`: every version exists, every table has the ClickHouse column names in order (layout extras appended last and excluded), headers equal.
- Goldens: `test/support/golden/questdb/` for every compiler case, the stores' statements and every DDL file, written by `mix ket.golden.update`.

## 8. Ingest

### 8.1 Batch path

`Ket.Analytics.QuestDB.insert/3` (the batcher calls it with `token:`):

1. If `{prefix}ket_insert_tokens` holds the token, return `:ok` (a replay).
2. Encode the rows as ILP lines (`Ket.Analytics.QuestDB.ILP`): symbols first (`env_id`, `event`, …), then fields with explicit types (`i` long, `t` timestamp µs, quoted strings for `varchar`, `uuid`, `ipv4` [verify ILP writes into pre-created `uuid`/`ipv4`/`decimal` columns from strings]), the designated timestamp last, plus `ket_rid`, `ket_sh` and `ket_del=f`. Types come from the layout; the managed server runs with `line.auto.create.new.tables=false` and `line.auto.create.new.columns=false` [verify names] so a typo cannot create a table or a column (an auto-created column would persist even when the request fails, §3.2).
3. `POST /write?precision=u` with the whole batch for one table: one transaction. A 400 names the failing line; nothing of the request is committed.
4. On 2xx: write the token row, return `:ok`.

A crash between 3 and 4 replays the batch; `DEDUP SKIP KEYS` skips every row already present, so the batch lands once. A rejected line maps to `%Ket.Analytics.Error{kind: :rejected}` and the batcher's bisection isolates it; the line number lets the backend split at the bad row (`:reject_index`) instead of halving.

### 8.2 Small writes

Identity overrides, cohort swaps, AI observe rows and script logs use the same ILP path with a content token (`Ket.Analytics.content_token/2`). `insert_select/3` is `INSERT INTO t (cols) SELECT …` over PG wire [verify on WAL tables], with `ket_rid` computed in SQL from the token and `row_number()`.

### 8.3 Exactly once and erasures

| Case | ClickHouse | QuestDB |
|---|---|---|
| replay of a committed batch | `insert_deduplication_token` | token table hit |
| crash after commit, before the token row | dedup window | `DEDUP SKIP KEYS` skips present rows |
| batch partly committed | impossible | impossible per table (one ILP/HTTP transaction per table per request) |
| replayed batch after a DSR erase | token blocks it | token blocks it; in the crash window above, `SKIP` keeps the tombstone on `:unique`/`:append` tables (keys are kept, §11.1); on `:versioned` tables, whose keys hold subject ids that the erase blanks, the encoder drops rows whose subject is in the app-DB ledger `questdb_erasures` (kept for the WAL's replay horizon) |

QuestDB requires the designated timestamp among the dedup keys, which is why every layout has one, and the floor is 10.2.0 because older servers treat `SKIP` as `UPSERT` silently (§3.3).

### 8.4 WAL apply lag and durability

A WAL commit becomes visible after the server's apply job (normally milliseconds). The batcher acknowledges on commit like the other backends; read-your-write paths (tests, migrate verification, DSR checks) call `Wal.await(table, txn)`, which polls `wal_tables()` until the writer reaches the sequencer txn [verify columns]. Ket's own WAL drops a batch once the backend commits, so a server in the default `nosync` commit mode could lose acknowledged rows on power loss: the managed container sets `cairo.commit.mode=adaptive` (10.2.0) and `ket doctor` warns when an existing server runs `nosync`.

## 9. Rollups

### 9.1 Time-bucketed views

Each ClickHouse MV into `event_hourly`, `web_hourly`, `sessions`, `ai_spend_daily`, `ai_spend_15m`, `release_health_daily`, `flag_eval_counts` and `user_event_counts` becomes a QuestDB materialized view with `IMMEDIATE` refresh:

```sql
CREATE MATERIALIZED VIEW IF NOT EXISTS {prefix}event_hourly AS (
  SELECT ts, env_id, event, user_id, count() AS count
  FROM {prefix}events WHERE NOT ket_del
  SAMPLE BY 1h
) PARTITION BY MONTH;
```

`uniq` aggregates are exploded (the uniq argument joins the key, as DuckDB, 11 §7.2), so reads are `count_distinct(user_id)` over buckets; `argMax`/`argMin` are `arg_max`/`arg_min` within a bucket; sums and counts are plain [verify the aggregate set a view accepts]. History seeded by `ket migrate` goes into a sibling `:append` table `<view>__seed` (a view holds no hand-written rows), which `merge/2` adds with `UNION ALL`.

Views refresh asynchronously after base commits, so a read can trail the newest commit by the refresh delay. Rollup reads take the view's buckets up to its last refresh point (`materialized_views()` [verify columns]) and the base table for the tail, as 11 §7.5 planned for Doris. An `UPDATE` of base rows (tombstones, squash) does not re-run an incremental refresh of old buckets [verify]; Ket calls `REFRESH MATERIALIZED VIEW v RANGE FROM a TO b` for the touched days [verify range refresh; else a `FULL` refresh of that view in the purge window].

### 9.2 Non-time aggregates and versioned reads

- `users`, `user_devices`, `user_platforms`, `group_activity`, `flag_exposures`: daily views keyed by day with `first`, `last`, `min`, `max`, `arg_max` and `sum` per key; reads merge across days (`min(first_seen)`, `max(last_seen)`, `arg_max(country, last_seen)`, sums). Reads cover the days kept; a monthly view over the daily view (views over views [verify]) bounds them on long-lived installs.
- `:versioned` tables read the latest row per key with `LATEST ON ket_vts PARTITION BY <key>` [verify the key column types `LATEST ON` accepts], else `row_number() OVER (PARTITION BY key ORDER BY ket_vts DESC) = 1`; then `is_deleted = 1` rows drop out. 10.2.0's passthrough views with `KEEP LATEST` [verify semantics] can hold that latest set materialized; the build row uses them where they match and records the choice. `user_overrides_map` is that read over `user_id_overrides`.

## 10. Query paths

### 10.1 Insights

Trends, stickiness, lifecycle, web, revenue, groups, experiments, release health, the time heatmap (`GROUPING SETS`, 10.2.0) and the AI and script observability readers compile as today and run through `Compat`. Series over the designated timestamp use `SAMPLE BY … FILL … ALIGN TO CALENDAR TIME ZONE` (`fill/6`), QuestDB's own replacement for the ClickHouse `WITH FILL` grid. Breakdowns over array-valued properties use `UNNEST` of the JSON text.

### 10.2 Funnels and the client fold

`Ket.Query.Funnels.Oracle` moves to `lib/ket/query/funnels/fold.ex` (same rule; the oracle test now tests production code). On `fold: :client` the funnel compiler emits:

```sql
SELECT <canon user> AS u, cast(ts AS long) / 1000 AS t, <step mask> AS m, <exclusion mask> AS x, <breakdown> AS b
FROM {prefix}events WHERE <date range> AND (<any step or exclusion matches>) AND NOT ket_del
ORDER BY u, t
```

`ClientFold` streams it from `/exp`, folds each user's rows with the oracle's rule (window, order mode, exclusions per level), and aggregates per breakdown and level into the struct the SQL path returns. Funnel correlation computes per-user reach the same way, writes the reached users into a temp table over ILP and runs the feature counts in SQL. The cohort two-step rule and experiment funnel metrics reuse the fold. Memory: one user's rows plus the aggregates; `client_rows` stops runaway scans with `query_too_large` and a sampling hint.

### 10.3 Retention

`retention/1` as conditional aggregates per user, then the period counts in SQL. No client path.

### 10.4 Paths

Transitions come from `lead(event) OVER (PARTITION BY session_id ORDER BY ts)` grouped in SQL; start/end filters and depths up to 5 are window frames (`nth_value`, `lead(event, k)`); deeper sequences and the path-cleaning rules (regex collapse) run in Ket over streamed `(user, ts, event)` rows under the row cap.

### 10.5 Cohorts

`cohort_members` (`:versioned`) is written with `insert_select/3`. Static id lists up to 10 000 go in as one JSON array parameter expanded by `UNNEST`; longer lists are loaded into a temp table over ILP and joined.

### 10.6 Request traces

`request_traces` is `:unique` with day partitions and key `(ts, env_id, request_id)`. A lookup by `req_` id derives its time window from the id (Ket request ids embed their time, 13 §12) and reads only those partitions; a lookup by W3C trace id without a time hint scans `KET_QUESTDB_TRACE_LOOKBACK_DAYS` (default 7) and says so in the response meta. Lists, filters and latency percentiles use `SAMPLE BY` and `approx_percentile` (durations are non-negative).

### 10.7 OTel

`otel_spans`, `otel_logs`, `otel_metrics` (`:append`) and `otel_traces` (`:unique`) use day partitions; attributes are JSON text. Metric queries map to `SAMPLE BY` (gauges `FILL(PREV)`, counters `last` per bucket and the difference for rate/increase); "current value per series" is `LATEST ON ts PARTITION BY series_hash` (`series_hash` is a `symbol` on QuestDB for this); the nearest metric sample to a span or log is an `ASOF JOIN` with `TOLERANCE` (§18 idea 5).

### 10.8 KRM

`krm_samples` (`:append`, day partitions, dedup on 26 §12's key `(ts, env_id, monitor_id, metric, series_hash)`) is the table QuestDB fits best: per-row TTL (`retention_h`) by the Janitor, `krm_rollups` (1 m, 1 h, 1 d) as views (`SAMPLE BY 1m` …, avg/min/max/last/sum), `krm_series` `:versioned`, latest values by `LATEST ON`, alert windows as `SAMPLE BY` over the rollup views. Grafana can read the same tables directly (§18 idea 1).

## 11. Stores

### 11.1 DSR erase and physical purge

QuestDB has no row `DELETE` (§3.3). Erasure has two steps:

1. **Tombstone and blank (immediate).** `delete/3` with a subject predicate runs, per table and month chunk, `UPDATE t SET ket_del = true, <every non-key column> = <its zero value> WHERE <predicate>` and waits for WAL apply. `ts`, `env_id` and the row's own id remain (not personal alone, and kept so `SKIP` dedup still blocks a replay); key columns that are subject ids (`user_id` in a `:versioned` key) are set to the zero UUID and covered by the erasure ledger (§8.3). Every read path filters `NOT ket_del`, and the touched view ranges are refreshed (§9.1). An `UPDATE` writes new column versions of the touched partitions [verify], and QuestDB's purge of old column versions removes the old values from disk.
2. **Partition rewrite (purge window, weekly).** For each partition holding tombstones, journaled in `questdb_rewrites (table, partition, state, started_at, rows_before, rows_after)`: `CREATE TABLE {prefix}t__rw AS (SELECT * FROM t WHERE <partition range> AND NOT ket_del)`, check the count, `ALTER TABLE t DROP PARTITION LIST '<p>'`, `INSERT INTO t SELECT * FROM t__rw`, check, drop `t__rw`, mark done. A crash resumes from the journal (the copy stays until the re-insert is checked). Readers of that partition see it empty between the drop and the re-insert (seconds to minutes), so the job runs in the purge window and only for partitions with tombstones. A Parquet partition (§18 idea 4) is converted back to native first, since `UPDATE` refuses Parquet partitions.

Pseudonymize (`mode=pseudonymize`) is an `UPDATE` of the subject columns only, no tombstone.

### 11.2 Retention

- Fixed TTLs: table `TTL` (§7).
- Per-row TTLs: the Janitor (hourly) drops whole partitions whose every row is expired (the partition's end plus the longest retention any env has for that table) with `ALTER TABLE … DROP PARTITION`, then tombstones expired rows of the remaining partitions; the weekly rewrite removes them. Rollup sweeps compare `last_seen`/`retention_days` as on DuckDB.

### 11.3 Squash, unmerge, pseudonymize

`UPDATE … FROM` is not allowed on WAL tables, so `Squash.Sync` takes a QuestDB branch keyed on `update: :case_chunks`: per month and per chunk of ≤ 1 000 pending overrides, `UPDATE events SET user_id = CASE user_id WHEN $1 THEN $2 … END WHERE ts IN '<month>' AND user_id IN (…)`, then `Wal.await/2` and the view range refresh. Unmerge writes its tombstone override row with `insert_select/3` and restores with the same chunked form. DSR pseudonymize uses the same chunks.

### 11.4 Exports and backups

- Exports: `copies_exports?/0` is true; `Ket.Pipelines.Export.Local` streams each window from `/exp` (CSV, JSON lines built from CSV, or `fmt=parquet`) and uploads it with the existing signers.
- Backups (R-31, 13): logical backups through `stream/2` like the other backends. Instance-scope native backup is documented, not run by Ket (Ket cannot copy files inside the QuestDB container): `CHECKPOINT CREATE`, a volume snapshot, `CHECKPOINT RELEASE`. On Enterprise, `BACKUP DATABASE` when detected. `backup/1` returns `{:ok, :none}`.

## 12. SQL editor and KetQL

- **KetQL** compiles to ClickHouse SQL and runs through `Compat`, like DuckDB and Doris.
- **Raw `questdb` dialect:** `dialect:` accepts `ketql` or `questdb` when QuestDB is active (another backend's raw name is refused, 11 §3.4).
- **Isolation (`:view_check`).** Per env, `Ket.Analytics.QuestDB.Editor` creates views `{prefix}ket_sql_<hex>__<name>` (QuestDB views, 9.3.0) with the ClickHouse editor view names and columns of `priv/ch/sql_views/env.sql`, each filtering `env_id = '<env>' AND NOT ket_del`; a template hash row in `{prefix}ket_editor_envs` triggers a rebuild on change. A Ket-side tokenizer for QuestDB SQL accepts one `SELECT` (with `WITH`, set operations, `SAMPLE BY`, `LATEST ON`, `PIVOT`, every join kind), refuses DDL, DML, `COPY`, `CHECKPOINT`, `CANCEL`, `SET`, `DECLARE` and every table function except `long_sequence` (so `tables()`, `table_columns`, `wal_tables`, `query_activity`, `read_parquet`, `sys.*` are refused), and resolves each table reference: the editor's view names are rewritten to the env's prefixed views, CTE names pass, anything else (a base table, another env's view, a quoted name that does not match exactly, a construct it cannot classify) is refused with `invalid_input` naming the token. The statement runs on the read pool as `admin` with the editor timeout. Isolation is Ket's check, accepted under R-1 like DuckDB's; `test/ket/insights/sql_questdb_test.exs` carries the DuckDB bypass cases QuestDB can express.
- The open-source read-only PG user (`pg.readonly.user`) is not used for the editor (one user cannot hold per-env rights); it is the Grafana user (§18 idea 1). With Enterprise RBAC detected the editor stays on `:view_check` (RBAC is column level, not row level).
- The dashboard editor gets a `questdb` Monaco mode (`SAMPLE BY`, `LATEST ON`, `ASOF JOIN`, `FILL`, `ALIGN TO CALENDAR`, `PIVOT`) and schema types from `describe/2`.

## 13. `ket migrate`

- Kinds: `clickhouse | duckdb | doris | questdb`. Prompt fields for `questdb`: HTTP URL (`http://127.0.0.1:9000`), PG port (`8812`), user (`admin`), password, table prefix (empty); the connection test reads `/status`, the server version (`SELECT build()` [verify]) and the capabilities.
- **QuestDB as target:** base tables copied through `insert/3` with tokens `migrate:<run>:<table>:<batch>` (exactly once by §8), views refreshed by QuestDB from the base rows (`REFRESH MATERIALIZED VIEW … FULL`), and older buckets reseeded into the `__seed` tables from the source's finalized values as 11 §10.4 does for DuckDB targets, so uniq, sum, count, min and max survive; `argMax`/`argMin` of buckets older than the base retention need `--accept-rollup-loss` unless the seed table carries them [decide at build: a seed row with `arg_*` value and key columns].
- **QuestDB as source:** keyset reads over each table's key through `/exp` with `NOT ket_del`; `:versioned` tables through the latest-per-key read; views as finalized values (reseed source).
- Checkpoints `ket_migrate_runs` in the target as today (on QuestDB an `:append` table read with `LATEST ON`).
- Verify: counts and the 1 000-key checksum (layout extras excluded).
- The finish lines print `KET_ANALYTICS_DB=questdb` and the `KET_QUESTDB_*` values.

## 14. Setup CLI, compose, Helm, binaries

- **`ket-setup`:** question 2 gains "QuestDB (time-series server)". Existing: HTTP URL, PG port, user, password, table prefix, connection test through `ket doctor --json`. Managed: image `questdb/questdb:10.2.0`, volume `<name>-questdb` at `/var/lib/questdb`, memory limit (default 50 % of Docker's memory; the CLI warns below 8 GB, QuestDB's stated floor for basic workloads), generated passwords for `admin` and the read-only user written to the secrets volume and passed as `QDB_PG_PASSWORD`, `QDB_PG_READONLY_USER_ENABLED` / `QDB_PG_READONLY_PASSWORD` and HTTP basic auth [verify the `QDB_*` env mapping of each property], plus `QDB_CAIRO_COMMIT_MODE=adaptive`, `QDB_METRICS_ENABLED=true`, `QDB_LINE_AUTO_CREATE_NEW_TABLES=false`; `--ulimit nofile=1048576:1048576`, and the Doris flow's `vm.max_map_count` check with QuestDB's value (1 048 576). Health check on `:9003/status`. `bill.toml` gains `analytics = "questdb"` and a `[questdb]` table without secrets.
- **Compose:** `deploy/compose/questdb.yml` (profile `questdb`) for installs; the dev deps file gains a `questdb` service on `127.0.0.1:19000` (HTTP) and `127.0.0.1:18812` (PG) behind the same profile (§16); `.env.example` lists the new vars.
- **Helm:** `analytics.backend: questdb` with a one-replica `StatefulSet` (PVC, the same settings) or `analytics.questdb.external`.
- **Single-file binaries:** QuestDB is not bundled (a JVM server); the first-run hint lists it as an external backend.

## 15. Configuration (registered in 01 §10.4)

| Var | Default | Meaning |
|---|---|---|
| `KET_QUESTDB_URL` | — | HTTP endpoint `http://user:pass@host:9000` (ILP writes, `/exp`, REST); required with `KET_ANALYTICS_DB=questdb` |
| `KET_QUESTDB_PG_URL` | `postgres://<KET_QUESTDB_URL userinfo>@<host>:8812/qdb` | PG wire endpoint for SQL |
| `KET_QUESTDB_READ_URL` | — | optional PG wire endpoint for reads (an Enterprise read replica) |
| `KET_QUESTDB_USER` / `KET_QUESTDB_PASSWORD` | — | replace the userinfo of both URLs |
| `KET_QUESTDB_PREFIX` | empty | table-name prefix of every Ket table |
| `KET_QUESTDB_CLIENT_ROWS` | `20000000` | row cap of the client fallbacks (§6.5) |
| `KET_QUESTDB_TRACE_LOOKBACK_DAYS` | `7` | days scanned by a trace-id lookup without a time hint (§10.6) |

Boot preflight: `questdb` needs `KET_QUESTDB_URL`; `KET_CH_CLUSTER` with it is refused; a set `KET_CH_URL` logs a warning (ignored); the server must answer `/status` and report version ≥ 10.2.0, else boot fails naming the found version.

## 16. Tests

**Decision: a live QuestDB container in CI and dev deps, plus a fake for transport faults.** Doris is tested with fakes only (R-25) because it needs an FE and a BE, several gigabytes and a host `vm.max_map_count` change. QuestDB is one container started in seconds, and a test database runs in a small heap (`JAVA_OPTS`; the 8 GB guidance is for production loads) [verify the idle footprint and whether a test-sized database needs the raised `vm.max_map_count` at build]. More important, §4's parity claims are about QuestDB's own semantics (sentinel NULLs, `SAMPLE BY` alignment, `arg_max` and `last` ordering, WAL visibility, `SKIP` dedup, view refresh), which goldens and a fake cannot prove. So QuestDB follows the ClickHouse and DuckDB precedent (real engine), not Doris's.

- **Dev deps:** `deploy/compose/dev-deps.yml` gains `questdb/questdb:10.2.0` behind the compose profile `questdb`, so `docker compose … up -d --wait` without the profile is unchanged; test config reads the dev deps host the CLAUDE.md way (default `127.0.0.1`).
- **Shared suite:** `Ket.AnalyticsCase` gets `:questdb` as the fourth parameter; each module uses its own table prefix (`t<hex>_`), migrated in `setup_all` and dropped after. `mix test --only backend:questdb` runs only QuestDB. Result parity against ClickHouse for every insight, cohort, experiment, revenue, group, observe reader, store and editor case; tests needing visibility call `Wal.await/2`.
- **Goldens:** `test/support/golden/questdb/` for compilers, stores and DDL; the rewriter's refusal pinned for each ClickHouse function Ket uses that QuestDB lacks.
- **Client fold:** the oracle test tests production code; `ClientFold` runs the 200 generated funnels (seed 192) through a real QuestDB and must equal the oracle; the row cap test pins `query_too_large`.
- **`Ket.Test.FakeQuestDB`** (Bandit): `/write` with line errors, 5xx, timeouts and slow bodies; `/exp` truncated streams; for the batcher's bisection and backoff and the migrator's idempotency after a mid-version failure.
- **Stores:** DSR erase (invisible at once, blanked columns, husks gone after the rewrite, rewrite resumed from each journal state after a simulated crash), a replayed batch blocked after an erase on `:unique` and `:versioned` tables, retention partition drops and tombstones, the chunked squash/unmerge round trip, exports through `/exp`.
- **Migrate:** CH→QuestDB, DuckDB→QuestDB, QuestDB→DuckDB and QuestDB→CH real; QuestDB↔Doris against the Doris fakes; resume and verify.
- **Editor:** bypass cases (base tables bare, quoted, in subqueries, CTEs, set operations, `ASOF JOIN`, `PIVOT`, table functions, `read_parquet`, `sys.*`, another env's views, two statements, DDL/DML/`DECLARE`) refused with no other env's marker in the error.
- **CI:** job `analytics-questdb` (QuestDB service container, `mix test --only backend:questdb`) runs when `server/lib/ket/analytics/**`, `server/lib/ket/query/**`, `server/priv/questdb/**` or the suite change, and in #599. `ch-row-policy` reads `priv/questdb/migrations` headers; the `analytics-dialect` lint is unchanged (QuestDB code lives under `lib/ket/analytics/**`).
- Agents build sparingly (memory rule): one compile and the targeted tests per row, the full matrix once in #599.

## 17. Ops

- **Health and doctor:** readiness names the backend `questdb`; `ket doctor` checks `/status`, the version floor, the commit mode (warns on `nosync`), `wal_tables()` for suspended tables and apply lag, the auto-create settings, and free disk from `sys.metrics` where it is reported [verify].
- **Suspended WAL tables:** a table whose WAL apply failed stops making new rows visible. `Ket.Analytics.QuestDB.Wal` checks every minute; a suspended table raises the ops alert `analytics.questdb.wal_suspended` (12 alert channels), and the Op `analytics.questdb.resume_wal` (permission `instance:admin`, REST + MCP, R-3) runs `ALTER TABLE t RESUME WAL` after the operator fixed the cause; Ket never resumes on its own.
- **Enterprise:** detected from the build string [verify]; then `KET_QUESTDB_READ_URL` may name a replica, `https://` and TLS PG URLs work, ILP over HTTP must be turned on (off by default there; doctor says so), fixed TTLs move to Janitor partition drops (§7), and tiered storage stays operator-managed.
- **Upgrades:** the image pin moves only with a plan change; `schema_migrations` records the server version; a restore needs the same major version (§3.5).

## 18. Other ideas (beyond the ruling)

Each is **included by default** (owner rule: features default yes) unless marked otherwise.

1. **Grafana straight on QuestDB.** The Grafana integration (21, 26) gains a QuestDB datasource mode: provisioning points Grafana's QuestDB plugin [verify the plugin id] at PG wire with the read-only user, and the generated KRM and OTel dashboards get QuestDB SQL panels. Included.
2. **QuestDB self-metrics in KRM.** Ket scrapes `:9003/metrics` (on in the managed container) into a platform monitor `questdb` (WAL apply lag, commits, memory, disk), next to Ket's own KRM data and alerts. Included.
3. **Typed property columns.** An env setting promotes up to 32 hot event properties (picked from discovery counts) to typed columns filled at ingest; the dialect reads them instead of `json_extract`. QuestDB only (ClickHouse has JSON sub-columns). Included.
4. **Parquet cold partitions.** Partitions older than N days (setting, off by default) are converted with `ALTER TABLE … CONVERT PARTITION TO PARQUET` to save disk; the purge converts back before tombstoning. Included (off).
5. **`ASOF JOIN` in KetQL.** KetQL gets `ASOF JOIN … ON … [TOLERANCE]`, compiled for ClickHouse, DuckDB and QuestDB and refused on Doris with `capability_missing` (new capability `asof_join`). The request detail's resource panel uses it (nearest KRM sample to a request). Included.
6. **Web Console link.** The instance analytics page links to the QuestDB Web Console when it is reachable from the admin's browser. Admin only. Included.
7. **QuestDB connector.** A `questdb` kind for `Ket.Connectors` (03 §12, customer databases) over PG wire with Postgrex, so scripts query a customer's QuestDB like a customer ClickHouse. Included.
8. **QWP client.** A Ket QWP client (ingest and query over WebSocket, from the public byte-level spec) replacing ILP and PG wire once QuestDB announces an ILP sunset or a budget needs columnar transfer. **Not included** now: no measured need, and the spec's canonical copy is in the Enterprise repository.
9. **Hybrid mode.** Time-series tables on QuestDB while events stay on ClickHouse. **Not included**: two active backends break 11's one-seam design (G3) and every cross-table join; needs its own ruling.
10. **ILP ingest endpoint.** Ket accepting InfluxDB line protocol for metrics from Telegraf and similar agents. **Not included**: a new ingest surface needs its own ruling.

## 19. Risks

- **No row deletes.** Tombstones and partition rewrites are more write work than ClickHouse mutations, and a rewrite briefly empties one partition. Mitigation: blanking makes erased data unreadable at once; the rewrite is weekly, journaled, resumable and limited to partitions with tombstones.
- **Client fallbacks scale with data.** Funnels and long paths stream rows into Ket. Mitigation: compact rows, the row cap with a clear error and a sampling hint, a NIF under R-17 only if a budget misses.
- **JSON as text.** Property filters parse JSON per row, and the static JSONPath subset cannot address every key. Mitigation: typed property columns (§18 idea 3), day partitions and the date range bound every scan, Ket-side reads for odd keys.
- **Asynchronous views and WAL apply.** Results can trail commits. Mitigation: tail reads, `Wal.await/2` where read-your-write matters, suspended-table alerts.
- **Protocol direction.** QuestDB now steers clients to QWP and calls ILP and PG wire compatibility protocols. Mitigation: both are documented and supported in 10.2.0; §18 idea 8 is the exit; the pin moves only with a plan change.
- **Version drift.** Materialized views, arrays, TTL, `SKIP` dedup, plain views and `UNNEST` are all recent, and 10.1.0 changed INT arithmetic. Mitigation: one pinned version and floor (10.2.0), every [verify] resolved against it.
- **Durability defaults.** `nosync` could lose acknowledged rows. Mitigation: `adaptive` commit mode in managed installs and a doctor warning.
- **Java regex.** Ket's RE2 patterns could behave differently. Mitigation: RE2 validation before sending, goldens, the query timeout.
- **Memory.** QuestDB asks for 8 GB for basic workloads, more than Ket's 4 vCPU / 8 GB reference node can give next to Ket. Mitigation: documented as a separate host for production; the setup CLI warns.

## 20. Docs (markdown, R-4)

- `docs/guides/self-hosting/analytics-backends.md` (#206) gains a QuestDB section: when to choose it (time-series heavy installs, OTel and KRM), the §4 parity table and its gaps, managed and existing setup, the server settings Ket needs (commit mode, auto-create off, metrics, ulimits), tombstones and the purge window, client fallbacks and the row cap, suspended WAL tables, Grafana on QuestDB.
- `docs/guides/self-hosting/migrate.md` gains the `questdb` kind; the SQL editor guide gains the `questdb` dialect and its isolation rule.

## 21. Open defaults

The owner should confirm these defaults (this plan implements them until told otherwise):

1. QuestDB open-source edition, pinned and floored at 10.2.0 (`DEDUP SKIP KEYS`); Enterprise features used only when detected, never required.
2. Transport: ILP over HTTP for batches, PG wire through Postgrex for SQL, `/exp` for streams; REST `/api/v1/sql/execute` only as the fallback if Postgrex cannot connect; no QWP yet.
3. Tests run against a live QuestDB container in CI and dev deps (compose profile `questdb`), not fakes only, because the parity claims depend on QuestDB's own semantics; a fake covers transport faults.
4. DSR erase is tombstone + blank immediately plus a weekly partition rewrite (inside C-P24's 7-day p95).
5. Funnels, window funnels and long paths fold in Ket from streamed rows, capped at 20 000 000 rows; above it the query fails with `query_too_large`.
6. Day partitions for high-volume tables, month for the rest; every table WAL with a designated timestamp and `SKIP` dedup keys; fixed TTLs as table `TTL`, per-row TTLs by the Janitor.
7. Rollups are QuestDB materialized views with exploded uniq keys and tail reads; non-time aggregates are daily views merged at read time.
8. The raw `questdb` editor dialect is isolated by per-env views plus Ket's reference check, like DuckDB's (R-1).
9. Row estimates are unsupported on QuestDB and hidden by capability.
10. Managed installs run `cairo.commit.mode=adaptive`, metrics on, ILP auto-create off, and warn below 8 GB of memory.
11. All rows #591–#599 are Later rows; none joins a milestone or the release gate.
12. Added beyond the ruling (features default yes): Grafana on QuestDB, QuestDB self-metrics in KRM, typed property columns, Parquet cold partitions (off), KetQL `ASOF JOIN`, Web Console link, a customer QuestDB connector. Not included: a QWP client, hybrid mode, an ILP ingest endpoint.
