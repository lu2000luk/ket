<!-- ket: aliases=guides/self-hosting/docker.md -->
# Running the Docker image

Docker is the main way to run Ket. The repository's compose file runs Ket (every role, the app database in a
SQLite file) next to ClickHouse on one machine. The image also runs on its own with your databases.

```sh
cd deploy/compose
cp .env.example .env                  # then set KET_SECRET_KEY_BASE and KET_CH_PASSWORD
docker compose up --build -d --wait
```

The [Quickstart](../get-started/quickstart.md) walks through it, account included.

## The compose stack

### Settings

Compose refuses to start until two values are set in `.env`:

| Variable | Value |
|---|---|
| `KET_SECRET_KEY_BASE` | 64 bytes or more: `openssl rand -base64 64 \| tr -d '\n'` |
| `KET_CH_PASSWORD` | any characters; values that start with `change-me` are rejected |

Optional:

| Variable | Default | Meaning |
|---|---|---|
| `KET_PUBLIC_URL` | `http://localhost:8080` | the address users type |
| `KET_HTTP_HOST_PORT` | `8080` | host port of the public listener |
| `KET_ADMIN_HOST_PORT` | `9090` | host port of the admin listener (bound to `127.0.0.1`) |
| `KET_STORAGE_URL` | `file:///var/lib/ket/objects` | object storage |
| `KET_WORKERD_MODE`, `KET_SYMBOLIZER_MODE` | `nocgroup` | see [Script resource limits](script-limits.md) |

Every other `KET_*` line of `.env` reaches the container too. `.env.example` lists them all with their defaults;
[Configuration](configuration.md) explains how they combine.

### What you get

| Service | Image | Ports | Volume |
|---|---|---|---|
| `ket` | `ket:local`, built from `deploy/docker/Dockerfile` | `8080` public, `127.0.0.1:9090` admin | `ket-data` at `/var/lib/ket` |
| `clickhouse` | `clickhouse/clickhouse-server:25.8.33.6` | none | `ch-data` |
| `ket-docs` (profile `docs`) | `ket-docs:local`, built from `deploy/docker/docs.Dockerfile` | none | none |

- Ket runs every role (`KET_ROLES=all`) with the app database at `file:/var/lib/ket/app.db`.
- Migrations run on boot (`KET_AUTO_MIGRATE=true`).
- Both services restart unless stopped. Ket's health check asks `/_health/ready`; Ket starts after ClickHouse is
  healthy.
- On stop Ket gets 30 seconds to drain and flush.
- The `ket-data` volume holds the app database, the ingest WAL, objects and the GeoIP files. Keep it on durable
  storage: the WAL is not replicated.

### Everyday commands

```sh
docker compose up --build -d --wait       # build ket:local and wait for the health checks
curl http://127.0.0.1:9090/_health/live
curl http://127.0.0.1:9090/_health/ready  # 200 once the server and ClickHouse are up
docker compose logs -f ket                # follow the server log
docker compose down                       # stop and keep the data
docker compose down -v                    # stop and delete all data (the ket-data and ch-data volumes)
```

### The docs site

The `docs` profile adds the rendered docs site at `/docs`. Put both lines in `.env`:

```sh
COMPOSE_PROFILES=docs
KET_DOCS_UPSTREAM=http://ket-docs:3000
```

Without them Ket serves the raw bundled markdown at `/docs/`. Options and details:
[The docs site and `/docs`](docs.md#with-docker-compose).

### Monitoring

`monitoring.yml` adds Prometheus and Grafana with Ket's dashboards and alert rules:

```sh
docker compose -f docker-compose.yml -f monitoring.yml up -d
```

See [Operating Ket](operations.md#monitoring-ket-itself).

## Without Compose

The image exposes 8080 (public) and 9090 (admin and health) and keeps its data in the volume `/var/lib/ket`. It
runs as the non-root user `ket`. Its defaults:

| Variable | Default |
|---|---|
| `KET_PUBLIC_URL` | `http://localhost:8080` |
| `KET_DATA_DIR` | `/var/lib/ket`: the app database (`file:/var/lib/ket/app.db`), the WAL and objects |
| `KET_CH_URL` | `http://clickhouse:8123/ket` |

Only the secret and the ClickHouse credentials are required:

```sh
docker run -d --name ket -p 8080:8080 -p 127.0.0.1:9090:9090 -v ket-data:/var/lib/ket \
  -e KET_SECRET_KEY_BASE="$(openssl rand -base64 64 | tr -d '\n')" \
  -e KET_CH_URL=http://<clickhouse-host>:8123/ket -e KET_CH_USER=ket -e KET_CH_PASSWORD=<password> \
  ghcr.io/<owner>/ket:<tag>
```

Save the generated secret: a new one on the next `docker run` signs everyone out and breaks signed links. Better,
keep it in a file (below).

No ClickHouse? `-e KET_ANALYTICS_DB=duckdb` runs the whole system in this one container:
[Choosing an analytics backend](analytics-backends.md).

Publish the admin port only to loopback, or not at all: it has no authentication.

## Running `ket` commands

The image runs any `ket` command. Its entrypoint `bin/ket-entry` hands release commands to `bin/ket` and the rest
to `Ket.CLI`:

```sh
docker run --rm -it -v ket-data:/var/lib/ket ghcr.io/<owner>/ket doctor
docker run --rm -it -v ket-data:/var/lib/ket ghcr.io/<owner>/ket schema status
docker run --rm -it -v ket-data:/var/lib/ket ghcr.io/<owner>/ket admin create you@example.com --project app
```

A one-off container needs the same env as the server: pass the server's `--env-file`. With compose use
`docker compose run --rm --no-deps ket <command>` instead, which also gets the compose file's `environment:` block
and network. In a running container:

```sh
docker exec -it ket /opt/ket/bin/ket-entry analytics status
docker compose exec ket /opt/ket/bin/ket-entry remote
```

All commands are in [The `ket` command](cli.md).

## Secrets in files

Secrets can live in files instead of environment variables, so they never show in `docker inspect`. Mount a
directory at `KET_SECRETS_DIR` and fill it with `ket secrets put <NAME>`, which reads the value from stdin:

```sh
docker volume create ket-secrets
head -c 48 /dev/urandom | base64 | docker run --rm -i -e KET_SECRETS_DIR=/run/ket-secrets \
  -v ket-secrets:/run/ket-secrets ghcr.io/<owner>/ket secrets put KET_SECRET_KEY_BASE
```

Then run Ket with `-v ket-secrets:/run/ket-secrets:ro -e KET_SECRETS_DIR=/run/ket-secrets`. Details:
[Configuration](configuration.md#secrets).

## Next

- [Put it behind TLS](reverse-proxy.md) and set `KET_PUBLIC_URL`
- [Plan backups](backups.md)
- [Upgrade it](upgrades.md)
- [Turn on script resource limits](script-limits.md)
- [Monitor the machine it runs on](krm/self-monitor.md)
