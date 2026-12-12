<!-- ket: aliases=guides/connectors.md -->
# Connecting app databases

Connectors let scripts (`utils.app.db("main")`) and the app API (`connectors.query`) read, and if you allow it
write, your own databases. Kinds: `postgres` (also Supabase, Neon, AlloyDB, PgBouncer), `mysql` (also MariaDB,
PlanetScale, TiDB), `redis` (also Valkey), `mongodb`, `sqlite` (Turso / libSQL over HTTP, or a local file),
`clickhouse` (your own ClickHouse) and `http` (a base URL with secret headers). Design:
`docs/plan/03-scripting-runtime.md` §12.

## Set one up

1. `connectors.create` with a project-level `name` and `kind`. The name is the same in every environment.
2. `connectors.configure` per environment (staging points at the staging DB):

   ```json
   {"env_id": "env_...", "id": "main",
    "url": "postgres://ket_reader:secret@db.internal:5432/app?sslmode=require"}
   ```

   or `settings` (`host`, `port`, `database`, `tls: {mode, ca_pem}`; Postgres also `search_path`) plus
   `credentials` (`username`, `password`). Credentials are write-only: the API shows the username and a
   fingerprint, never the secret. Leaving `credentials` out keeps the stored ones.

   | Kind | URL | Settings beyond host / port / database / tls | Credentials |
   |---|---|---|---|
   | mysql | `mysql://` or `mariadb://` (`?ssl-mode=REQUIRED`) | `flavor`: `mysql` or `mariadb` | `username`, `password` |
   | mongodb | `mongodb://host:27017/db?authSource=admin&tls=true` | `auth_source` (one server: no `mongodb+srv`, no replica-set discovery) | `username`, `password` (SCRAM) |
   | sqlite | `libsql://db-org.turso.io?authToken=...`, `https://...`, `file:/path` | `url` or `path` | `auth_token` |
   | clickhouse | `clickhouse://` (HTTP 8123), `clickhouses://` or `https://` (8443) | | `username` (default `default`), `password` |
   | http | `https://user:pass@api.internal/v1` | `base_url`, `headers` (non-secret), `health_path` | `headers` (secret), `bearer_token`, or `username` + `password` |
3. `connectors.test` connects once and records `ok` or `failing` with the error.

## Keep it safe

- Use a dedicated database user with read-only grants, scoped to the tables scripts need. Ket enforces read-only
  too (`mode: read_only`, the default): Postgres sessions start with `default_transaction_read_only = on` and every
  read runs in a `READ ONLY` transaction that is rolled back; Redis only gets allowlisted read commands.
- Writes need `mode: read_write` in that environment **and** a write grant (`connectors:write` /
  `appdb:<name>:write` for scripts, `access: "write"` with `connectors:write` for the API). Keep production
  `read_only` and a staging write grant cannot touch production data.
- Redis never receives `EVAL*`, `FUNCTION`, `CONFIG`, `FLUSH*`, `KEYS`, `MONITOR`, `SUBSCRIBE`, `CLIENT`, `DEBUG`
  or `MODULE`; `SCAN` takes `COUNT` up to 1000.
- MySQL: `read_only` sessions start with `SET SESSION TRANSACTION READ ONLY`, every read runs in `START TRANSACTION
  READ ONLY` and is rolled back; the statement timeout is `max_execution_time` (MariaDB: `max_statement_time`).
- MongoDB: reads are `find`, `findOne`, `countDocuments`, `estimatedDocumentCount`, `distinct` and `aggregate`
  without `$out` / `$merge`, with `maxTimeMS`; everything that writes needs write access. Filters take extended
  JSON (`{"$oid": "..."}`, `{"$date": "..."}`); ObjectIds come back as hex strings.
- SQLite: a local file reads with `PRAGMA query_only = ON`. Over HTTP (Turso) Ket can only check that a read is
  one `SELECT` / `WITH` / `EXPLAIN` / `VALUES` statement: give `read_only` connectors a **read-only Turso token**.
  Local files need `KET_CONNECTORS_ALLOW_LOCAL_FILES=true` and a file mounted into the container; a missing file
  is an error (it is never created).
- ClickHouse: reads carry `readonly=1`, every query `max_execution_time`. Use `{name:Type}` placeholders with an
  object of params, or `{$0:Type}` with a list.
- HTTP: read access sends `GET` and `HEAD` only. Paths stay under the base URL (no `..`, `//`, absolute URLs);
  redirects are not followed; secret headers override the caller's.
- Network: the host is resolved and the pinned address is used. Private networks are allowed (OD-29), because
  your databases usually live next to Ket; turn `private_network` off for a connector that must only reach public
  hosts. Loopback, link-local and cloud metadata addresses are always refused. A database on Ket's own host needs
  `config :ket, Ket.Connectors, allow_hosts: ["host"]`.
- TLS: `verify_full` by default for public addresses, plain TCP for private ones; set `tls.mode` (`disable`,
  `require`, `verify_full`) and `tls.ca_pem` for a private CA.
- Models: MCP and the agent can run `connectors.query` only after a human enables
  `connector_settings.model_queries` for the project (OD-70); they always read, at most 200 rows. Every
  `connectors.query` call is audited (without the query or values).

## Limits

| | Default | Range |
|---|---|---|
| `pool_size` (connections per node) | 3 | 1–10 |
| `max_concurrency` (calls in flight per node before `rate_limited` / `connector_busy`) | 20 | 1–1000 |
| `statement_timeout_ms` | 2000 | 10–60 000 |
| `max_rows` per query | 1000 | 1–10 000 |
| reply size | 4 MiB | rows past it are cut, `truncated: true` |
| `cacheTtlMs` (reads only, per node) | off | ≤ 5 min |

Five connection failures in a row open a 30 s circuit on that node (`unavailable`, `circuit_open`), mark the
config `failing` and send the webhook event `connector.failing`; the first success sends `connector.recovered`.
Event-triggered hooks multiply database load by your event rate: prefer `cacheTtlMs`, a `when` prefilter and a
small `max_concurrency`.
