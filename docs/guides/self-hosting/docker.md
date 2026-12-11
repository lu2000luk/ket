# Running the Docker image

The [quick start](../../../README.md#quick-start) uses Compose, which runs Ket (every role, with the app database in a libSQL file) next to ClickHouse. This page covers the details of the compose stack and how to run the image without Compose.

## The compose stack

```sh
cd deploy/compose
cp .env.example .env
```

Compose refuses to start until these two are set in `.env`:

- `KET_SECRET_KEY_BASE`: 64 bytes or more, for example `openssl rand -base64 64 | tr -d '\n'`.
- `KET_CH_PASSWORD`: any characters, but values that start with `change-me` are rejected.

Optional settings:

- `KET_PUBLIC_URL` (default `http://localhost:8080`)
- `KET_HTTP_HOST_PORT` (default `8080`)
- `KET_ADMIN_HOST_PORT` (default `9090`)

```sh
docker compose up --build -d --wait     # build ket:local and wait for the health checks
curl http://127.0.0.1:9090/_health/live
curl http://127.0.0.1:9090/_health/ready   # 200 once the server and ClickHouse are up
docker compose down                     # stop and keep the data
docker compose down -v                  # stop and delete all data (the ket-data and ch-data volumes)
```

- The public listener is published on 8080.
- The admin port is published only to loopback (`127.0.0.1:9090`).
- Migrations run on boot (`KET_AUTO_MIGRATE=true`).

### The docs site

The `docs` profile adds the docs site (the `ket-docs` image) next to Ket. Put both lines in `.env`:

```sh
COMPOSE_PROFILES=docs
KET_DOCS_UPSTREAM=http://ket-docs:3000
```

Ket then streams `/docs/` to the `ket-docs` container, which has no published port and runs with a read-only root
filesystem. Without them Ket serves the raw bundled markdown at `/docs/`. Optional: `DOCS_EDIT_URL` (edit links,
`https://github.com/<owner>/ket/edit/{ref}/{path}`), `DOCS_PUBLIC=true` (AI services may fetch the pages),
`DOCS_VERSIONS_URL` (a public docs site with every version; the version select links to it) and `DOCS_MEMORY`
(default `256m`).

## Without Compose

The image exposes 8080 (public) and 9090 (admin and health) and keeps its data in the volume `/var/lib/ket`. Its defaults:

- `KET_PUBLIC_URL=http://localhost:8080`
- `KET_DATA_DIR=/var/lib/ket`, which holds the app database (`file:/var/lib/ket/app.db`), the WAL and objects
- `KET_CH_URL=http://clickhouse:8123/ket`

Only the secret and the ClickHouse credentials are required:

```sh
docker run -d -p 8080:8080 -p 127.0.0.1:9090:9090 -v ket-data:/var/lib/ket \
  -e KET_SECRET_KEY_BASE="$(openssl rand -base64 64 | tr -d '\n')" \
  -e KET_CH_URL=http://<clickhouse-host>:8123/ket -e KET_CH_USER=ket -e KET_CH_PASSWORD=<password> ket:local
```

The docs site image runs on its own the same way (port 3000, health at `/docs/_health`):

```sh
docker run -d --read-only --tmpfs /tmp -e DOCS_PUBLIC_URL=https://ket.example.com ghcr.io/<owner>/ket-docs:<tag>
```

To run without ClickHouse, see [analytics backends](analytics-backends.md) (DuckDB runs the whole system in one container).

## Running `ket` commands

The image runs any `ket` command. Its entrypoint `bin/ket-entry` hands release commands to `bin/ket` and the rest to `Ket.CLI`:

```sh
docker run --rm -it -v ket-data:/var/lib/ket ket:local doctor
docker run --rm -it -v ket-data:/var/lib/ket ket:local schema status
docker run --rm -it -v ket-data:/var/lib/ket ket:local admin create you@example.com
```

In a running container, use `docker exec -it ket /opt/ket/bin/ket-entry <command>`, for example `remote` or `analytics freeze`. With Compose, use `docker compose exec ket /opt/ket/bin/ket-entry <command>`.

All commands are listed in [the `ket` command](cli.md).

## Secrets in files

Secrets can live in files instead of environment variables. Mount a directory at `KET_SECRETS_DIR` and fill it with `ket secrets put KET_SECRET_KEY_BASE`, which reads the value from stdin.

## Script resource limits

By default the image runs scripts without memory and CPU limits. To turn them on, see [script resource limits](script-limits.md).
