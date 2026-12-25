<!-- ket: aliases=guides/self-hosting/migrate.md -->
# Moving data with `ket migrate`

`ket migrate <from> <to>` copies an install's data to another database of the same family:

| Family | Kinds |
|---|---|
| app DB | `sqlite`, `turso`, `postgres` |
| analytics | `clickhouse`, `duckdb`, `doris` |

The same kind on both sides is allowed (moving to another server). The command never writes to or deletes the
source; when it is done you switch the env and restart Ket yourself.

```text
ket migrate <from> <to> [--from-url URL] [--to-url URL] [--from-password-file F] [--to-password-file F]
                        [--tables a,b] [--batch-rows N] [--resume | --restart] [--yes] [--verify-only]
                        [--accept-rollup-loss] [--json]
```

Run it where the env of the server is: `docker compose run --rm --no-deps ket migrate clickhouse duckdb` with
compose, `docker run --rm -it --env-file ket.env -v ket-data:/var/lib/ket ghcr.io/<owner>/ket migrate clickhouse
duckdb` with the server's env file, or `./ket-server migrate …` with a [binary](binaries.md).

## Connection details

For each side the command takes, in this order:

1. `--from-url` / `--to-url`, then `--from-password-file` / `--to-password-file` (the file's content, one trailing
   newline stripped, replaces the URL's password; for Turso it becomes the auth token).
2. Without a URL, on a terminal: a prompt per field, prefilled from the environment when the side's kind is the
   configured one (passwords are hidden; an empty answer keeps the configured one).
3. Without a URL and without a terminal: the environment when the side's kind is the configured one, else the
   command exits 2 asking for the URL.

| Kind | URL form | Prompted fields (defaults) |
|---|---|---|
| `clickhouse` | `http(s)://user:pass@host:8123/database` | URL (`http://127.0.0.1:8123`), user (`default`), password, database (`ket`), cluster (empty) |
| `duckdb` | the absolute file path (`file:` prefix allowed) | file (`<KET_DATA_DIR>/analytics.duckdb`); a running Ket must not have it open |
| `doris` | `mysql://user:pass@fe:9030/database?http_port=8030&replication=3` | FE host, query port (`9030`), HTTP port (`8030`), user (`root`), password, database (`ket`), replication (`1`) |
| `sqlite` | `file:/path/app.db` | file path (`<KET_DATA_DIR>/app.db`) |
| `turso` | `libsql://…?authToken=…` (`libsql+replica://…&path=…` for an embedded replica) | URL, auth token, embedded replica path (empty: none) |
| `postgres` | `postgres://user:pass@host:5432/db?ssl=true` | URL or host (`127.0.0.1`), port (`5432`), database (`ket`), user, password, sslmode (`require`; `disable` only with `KET_ALLOW_INSECURE_DB=true`) |

Each side gets a connection test (version, and for analytics the rollup and dedup capabilities); on a terminal a
failed prompted side is asked again. Errors never echo a URL.

## Before the copy

- **Stop or freeze.** App DB: every node must be stopped. The command refuses while a node heartbeated in the last
  30 s or holds the migrate lock, on either side. Analytics: stop every node, or run `ket analytics freeze` on the
  running node and leave it running (below). With no heartbeat table to read and no freeze stored, it asks "Is every
  Ket node stopped?" (`--yes` answers it without a terminal).
- **Two different databases.** The sides must not be the same database (kind, host with loopback names folded,
  port, database; DuckDB and SQLite by absolute path).
- **Schema.** The source must be at this build's schema version (else run `ket schema up` first); the command
  migrates the target itself (a missing Postgres target database is created).
- **Empty target.** A target that holds Ket rows but no checkpoint of a run is refused. `--restart` empties the
  target's Ket tables after a typed confirmation (`restart` for analytics, the target kind for the app DB), or with
  `--yes`, which a run without a terminal needs.
- **Unchanged source on resume.** An app DB run refuses to resume when the source's row counts changed since it
  started (pass `--restart`).
- **Disk.** A DuckDB or SQLite target needs 1.5 × the source size free next to it.
- **Plan.** It prints the tables, source row counts, batch size and target state and asks `Proceed?`; `--yes`
  skips the question.

## The copy

- Tables are copied in batches in key order: 50 000 rows (analytics) or 2 000 rows (app DB) per batch, or
  `--batch-rows N`. `--tables a,b` limits the run to those tables.
- Each batch is checkpointed in a `ket_migrate_runs` table in the target. An interrupted run resumes where it
  stopped on the next run (the default; `--resume` says so explicitly). `--restart` starts over.
- Progress is one line per table (`events  12,400,000 / 31,050,112  40 %  182k rows/s  ETA 102s`); `--json`
  prints JSON progress objects on stdout instead, for scripts.
- App DB: tables in foreign-key order taken from the source's catalog; self-references and cycles are filled in a
  last pass; Postgres sequences are set past the copied ids.
- Analytics: ClickHouse sources are read `FINAL`, deleted rows are skipped. The source connection is read-only
  (ClickHouse `readonly = 2`, DuckDB opened read-only, Doris only `SELECT`s).

### Rollups

The target rebuilds every rollup from the copied base rows. Beyond that:

| From → to | Rollup history older than the base rows |
|---|---|
| ClickHouse → ClickHouse | copied exactly (the source's merged states) |
| ClickHouse or DuckDB → DuckDB | merged in from the source's finalized values |
| any other pair (to Doris, DuckDB or Doris → ClickHouse, Doris → DuckDB) | lost: the command refuses unless you pass `--accept-rollup-loss` |

The refusal comes before either side is touched.

## Verify and finish

After the copy every table is verified: row counts plus a checksum of up to 1 000 sampled rows (app DB tables
without a primary key are compared whole); rollups compare finalized key counts. `--verify-only` runs only this
step. A mismatch exits 3 and lists the tables; nothing is deleted on either side.

Then the command prints the env to switch:

- Analytics: `KET_ANALYTICS_DB=…` plus `KET_CH_URL`, `KET_DUCKDB_PATH` or `KET_DORIS_URL` / `KET_DORIS_HTTP_URL`
  (passwords not shown). A freeze stays stored across the restart: after restarting on the new backend run
  `ket analytics unfreeze`, and the WAL drains the events received meanwhile into the new backend.
- App DB: `KET_APP_DB_URL=file:…` for SQLite; for Postgres and Turso the URL holds a secret, so it says to store it
  with `ket secrets put KET_APP_DB_URL`. When a `bill.toml` is in the working directory it offers to rewrite its
  `[app_db]` table (`--yes` accepts). The analytics command does not edit `bill.toml`: change `[analytics]` by hand.

Exit codes: 0 done, 1 failed, 2 usage, 3 verification mismatch.

## Analytics write freeze

```sh
docker exec -it ket /opt/ket/bin/ket-entry analytics freeze     # or ./ket-server analytics freeze
docker exec -it ket /opt/ket/bin/ket-entry analytics status
docker exec -it ket /opt/ket/bin/ket-entry analytics unfreeze
```

The same is the `analytics.freeze`, `analytics.unfreeze` and `analytics.freeze_status` Ops (permission
`instance:admin`, REST and MCP). While frozen:

- the edge keeps accepting events into the WAL (the 503 gate at 80 % of `KET_WAL_MAX_BYTES` still applies) and the
  batchers stop flushing; `freeze` returns once this node's in-flight inserts finished;
- the `cohorts`, `compliance`, `exports`, `ch_maint` and `rollups` job queues pause;
- every other analytics write fails as during an outage, except script and AI observe logs, which keep up to 10 000
  rows per table and count the rest in `ket_analytics_frozen_dropped_total`.

The freeze is stored in the app DB, so it holds across restarts until `unfreeze`.

## Check by hand

- Saved SQL insights: after an analytics migration they may still use the old backend's dialect. Ket does not list them, so
  open them once.
- Rollup values: `ket migrate` compares how many keys they have, not the numbers.
