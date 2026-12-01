# `bill.toml` reference

`bill.toml` records every choice of an install made by [`ket-setup`](../guides/self-hosting/setup-cli.md), so
`ket-setup --bill bill.toml` can re-create or reconcile it without questions (plan 11 §12.4). It never holds a
secret: a secret is a reference `{ secret = "<FILE>", source = "generated" | "pasted" }` to the file of that name in
the install's secrets volume (`<name>-secrets`). `source` is a record of how it was made and decides what a re-run
may regenerate; it defaults to `pasted`.

The file is parsed strictly: an unknown table or key, a wrong type or an invalid value is an error naming the key
(a TOML syntax error names the line and column); exit 2. Keys marked *derived* are written for reading only: they must equal the value derived from `name`.
Supported TOML: tables, inline tables, strings, integers, booleans, arrays of strings and comments.

```toml
# Written by ket-setup 0.1.0 on 2026-11-25. No secrets: they live in the Docker volume ket-secrets.
schema = 1
name = "ket"

[image]
repo = "ghcr.io/<owner>/ket"
tag = "0.1.0"

[network]
name = "ket"

[ket]
container = "ket"
public_url = "http://localhost:8080"
public_port = 8080
admin_port = 9090
admin_bind = "127.0.0.1"
publish_db_ports = false
secrets_volume = "ket-secrets"
secret_key_base = { secret = "KET_SECRET_KEY_BASE", source = "generated" }
encryption_keys = { secret = "KET_ENCRYPTION_KEYS", source = "generated" }

[storage]
kind = "volume"                # volume | existing | bind
source = "ket-data"

[analytics]
kind = "clickhouse"            # clickhouse | duckdb | doris
managed = true                 # true: ket-setup runs it in containers
image = "clickhouse/clickhouse-server:25.8.33.6"
container = "ket-clickhouse"
volume = "ket-clickhouse"
memory = "4g"
password = { secret = "KET_CH_PASSWORD", source = "generated" }

[app_db]
kind = "sqlite"                # sqlite | turso | postgres

[env]                          # expert mode: only values changed from their defaults
KET_LOG_LEVEL = "debug"
```

## Top level

| Key | Required | Value |
|---|---|---|
| `schema` | yes | `1` |
| `name` | yes | the install name: lower-case letters, digits, `.`, `_`, `-`, up to 40, starting with a letter or digit; prefix of every container, volume and the network |

## `[image]` (required)

| Key | Value |
|---|---|
| `repo` | image repository, e.g. `ghcr.io/<owner>/ket` |
| `tag` | image tag; `ket-setup upgrade` rewrites this line, `--version X` overrides it for one run |

## `[network]`

| Key | Value |
|---|---|
| `name` | *derived*: `<name>` |

## `[ket]` (required)

| Key | Default | Value |
|---|---|---|
| `container` | | *derived*: `<name>` |
| `secrets_volume` | | *derived*: `<name>-secrets` |
| `public_port` | `8080` | host port of the public listener |
| `admin_port` | `9090` | host port of the admin listener (health, metrics) |
| `admin_bind` | `127.0.0.1` | `127.0.0.1` or `0.0.0.0` |
| `publish_db_ports` | `false` | publish the managed databases' ports on `127.0.0.1` |
| `public_url` | `http://localhost:<public_port>` | `KET_PUBLIC_URL`, an `http://` or `https://` URL |
| `secret_key_base` | required | secret ref, file `KET_SECRET_KEY_BASE` |
| `encryption_keys` | required | secret ref, file `KET_ENCRYPTION_KEYS` |

## `[storage]`

| Key | Default | Value |
|---|---|---|
| `kind` | `volume` | `volume` (a new volume), `existing` (a volume that must exist), `bind` (a host directory) |
| `source` | | `volume`: *derived* `<name>-data`; `existing`: the volume name; `bind`: an absolute host path without `,` |

It is mounted at `/var/lib/ket` (`KET_DATA_DIR`): the SQLite app DB, the DuckDB file, the WAL and objects live here.

## `[analytics]` (required)

| Key | Applies to | Default | Value |
|---|---|---|---|
| `kind` | all | required | `clickhouse`, `duckdb` or `doris` |
| `managed` | clickhouse, doris | `true` | `true`: ket-setup runs the database in containers; `false`: an existing server |
| `image` | managed clickhouse | `clickhouse/clickhouse-server:25.8.33.6` | the ClickHouse image |
| `container`, `volume` | managed clickhouse | | *derived*: `<name>-clickhouse` |
| `memory` | managed clickhouse | `4g` | container memory limit, like `4g` or `512m` |
| `url` | existing clickhouse | required | `http(s)://host:port` |
| `user` | existing clickhouse, existing doris | `default` / `root` | database user |
| `database` | existing clickhouse, doris | `ket` | database name |
| `cluster` | existing clickhouse | `""` | `KET_CH_CLUSTER` |
| `fe_image`, `be_image` | managed doris | `apache/doris:fe-4.1.5`, `apache/doris:be-4.1.5` | the Doris images |
| `subnet` | managed doris | `172.28.0.0/24` | the network's /24; FE at `.10`, BE at `.11` |
| `host` | existing doris | required | FE host name or IPv4 address |
| `query_port`, `http_port` | existing doris | `9030`, `8030` | FE ports |
| `replication` | doris | `1` | `KET_DORIS_REPLICATION`, 1 to 9 |
| `password` | clickhouse, doris | required when managed | secret ref, file `KET_CH_PASSWORD` or `KET_DORIS_PASSWORD` |

DuckDB takes no other key: it lives in the data volume.

## `[app_db]`

| Key | Applies to | Default | Value |
|---|---|---|---|
| `kind` | all | `sqlite` | `sqlite`, `turso` or `postgres` |
| `managed` | turso, postgres | `true` | `true`: ket-setup runs it in a container |
| `image` | managed postgres / turso | `postgres:17.12` / `ghcr.io/tursodatabase/libsql-server:v0.24.33` | the image |
| `container`, `volume` | managed postgres / turso | | *derived*: `<name>-postgres` / `<name>-libsql` |
| `password` | managed postgres | required | secret ref, file `postgres-password` |
| `jwt_key` | managed turso | required | secret ref, file `libsql-jwt-key.pem` |
| `url` | turso, postgres | required | secret ref, file `KET_APP_DB_URL` (the URL carries credentials) |

SQLite takes no other key: it is `app.db` in the data volume.

## `[env]`

Expert-mode settings that differ from their defaults: `KET_* = "value"`, or a secret ref for a setting that carries
credentials (`KET_SMTP_URL = { secret = "KET_SMTP_URL", source = "pasted" }`; the file name must be the key). Every
key must be a `KET_*` name.

## Secret files

| File | Used by |
|---|---|
| `KET_SECRET_KEY_BASE`, `KET_ENCRYPTION_KEYS` | Ket |
| `KET_CH_PASSWORD`, `KET_DORIS_PASSWORD` | Ket and the managed ClickHouse (`CLICKHOUSE_PASSWORD_FILE`) / the Doris bootstrap |
| `KET_APP_DB_URL` | Ket (Turso and Postgres) |
| `postgres-password` | the managed Postgres (`POSTGRES_PASSWORD_FILE`) |
| `libsql-jwt-key.pem` | the managed libsql-server (`SQLD_AUTH_JWT_KEY_FILE`) |
| any `[env]` secret | Ket |

Ket reads the volume through `KET_SECRETS_DIR=/run/ket-secrets`, mounted read-only. To write or replace a secret,
run `ket secrets put <NAME>` in a one-off container that mounts the volume writable (example in
[the `ket` command](../guides/self-hosting/cli.md)), then recreate the Ket container.

## Who else edits it

`ket migrate` between app DB kinds offers to rewrite the `[app_db]` table when a `bill.toml` is in its working
directory: for Postgres and Turso targets `kind`, `managed = false` and the `url` secret ref. For a SQLite target it
writes only `kind = "sqlite"` (ket-setup's SQLite is always `/var/lib/ket/app.db` in the data volume; it warns when
the migrated file is elsewhere). An analytics `ket migrate` does not touch the file: edit `[analytics]` yourself.
