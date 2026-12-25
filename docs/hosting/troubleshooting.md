# Troubleshooting

Problems with running Ket, what causes them and how to fix them. Start with the two checks below: they name most
problems on their own.

```sh
curl http://127.0.0.1:9090/_health/ready                     # which check is down, and why
docker compose exec ket /opt/ket/bin/ket-entry doctor        # config, disks, databases, migrations
```

With `ket-setup` the container is named after the install (`docker exec -it ket /opt/ket/bin/ket-entry doctor`);
with a binary, `./ket-server doctor`. Problems while following the first steps are in
[Get started: Troubleshooting](../get-started/troubleshooting.md).

## Ket does not start

**The log names a variable.** The configuration is checked at boot, and an invalid value stops it with one line
naming the variable. Common ones:

| Message about | Fix |
|---|---|
| `KET_SECRET_KEY_BASE` | set it, 64 bytes or more: `openssl rand -base64 64 \| tr -d '\n'` |
| `KET_CH_PASSWORD` | set it; values starting with `change-me` are rejected |
| `KET_CH_URL` / `KET_DORIS_URL` | required for `clickhouse` (the default) and `doris`; for no database server set `KET_ANALYTICS_DB=duckdb` |
| a GeoIP path | the path exists but is not a readable file; a missing file is fine |
| the object storage directory | it must be writable on `api` and `jobs` nodes |

Compose refuses to start at all until `KET_SECRET_KEY_BASE` and `KET_CH_PASSWORD` are in `.env`.

**The binary prints a setup and exits 1.** With none of `KET_APP_DB_URL`, `KET_ANALYTICS_DB` and `KET_CH_URL` set,
`ket-server` shows the smallest setup and stops. Set `KET_ANALYTICS_DB=duckdb` (or `KET_CH_URL`) and
`KET_SECRET_KEY_BASE`. See [Single-file binaries](binaries.md#first-start).

**The binary does not run at all.** It needs glibc 2.35 or newer (RHEL 9 has 2.34), `libssl3` and `libstdc++6`;
Alpine and other musl systems are not supported. On macOS remove the quarantine flag first:
`xattr -d com.apple.quarantine ./ket-server`.

**`start_iex`, `daemon` or `daemon_iex` exit 2.** The binary does not daemonize. Run it under systemd or launchd.

**The edge WAL refuses to start.** The log says `<path> is corrupt at offset <N> and acknowledged records follow`.
Follow [Edge WAL corruption](operations.md#edge-wal-corruption) to cut the segment safely.

## Readiness stays at 503

`/_health/ready` lists every check as `ok` or `down`; `details` says why for the down ones.

| Down check | Usual cause | Fix |
|---|---|---|
| `migrations` | boot migrations still running, or failed | wait; if it stays down, read the log and run `ket schema status` |
| `app_db` | the app database does not answer | check `KET_APP_DB_URL`, the network and the credentials |
| `clickhouse` | the ClickHouse read pool does not answer | check `KET_CH_URL`, the password and that ClickHouse is up |
| `wal` | the WAL sheds load: 80 % of `KET_WAL_MAX_BYTES`, low disk or a stalled fsync | free disk, raise `KET_WAL_MAX_BYTES`, fix the analytics database so the WAL drains |
| `batchers` | a table had work for 120 s without an insert while ClickHouse answers | `details.batchers` names the table; read the log for the insert error |
| `workerd` | no ready workerd process | read the log; check the memory limits of the container |
| `roles` | a role is not running | read the `role <name> is down` lines |
| `draining` | the node got `SIGTERM` | expected during a stop or a rolling upgrade |

The full list of checks and which nodes run them is in [Operating Ket](operations.md).

## The node keeps restarting

A role that crashes past its restart limit is restarted after 5 s, 30 s, 2 min, then every 10 min. After 5 restarts
that did not hold, `/_health/live` answers `503` and the node stops with exit status 1, so Docker or Kubernetes starts
a fresh one. Each attempt logs `role <name> is down`; the line before it says why.

To keep the node running while you look, set `KET_STOP_ON_ROLE_FAILURE=false`, then restart one role from inside the
container:

```sh
docker compose exec ket bash -c \
  'exec 3<>/dev/tcp/127.0.0.1/9090; printf "POST /_admin/roles/edge/restart HTTP/1.0\r\n\r\n" >&3; cat <&3'
```

## Ingest answers 503

- **The WAL sheds load** (readiness check `wal` down): the analytics database is away and the WAL filled to 80 % of
  `KET_WAL_MAX_BYTES`, or the disk is low. Fix the database; the WAL drains on its own.
- **Too many requests in flight:** over `KET_INGEST_MAX_INFLIGHT` (4096 per node) ingest sheds load. Add edge nodes
  or raise the limit.
- **The node is draining:** during a stop, new ingest answers `503` for `KET_DRAIN_DELAY_MS`.

The SDKs retry `503` answers, so short bursts lose nothing.

## Every visitor has the same address or the wrong country

Ket reads `X-Forwarded-For` and CDN headers only from proxies listed in `KET_TRUSTED_PROXIES`. Without it every
client shares your proxy's address, so rate limits, IP allowlists, sessions and geolocation all see one client.
Set the list (`cloudflare`, `private`, your load balancer's CIDR) and check the result:

```sh
curl https://ket.example.com/_ket/whoami
```

See [Running behind a reverse proxy or CDN](reverse-proxy.md).

## Links and redirects point at `localhost`

`KET_PUBLIC_URL` is still `http://localhost:8080`. Set it to the address users type
(`https://ket.example.com`) and restart. It is also an instance setting, so check **Settings → Instance** if the
variable is unset.

## Scripts

**Scripts run without memory or CPU limits.** The image runs as a non-root user that cannot create cgroups, so scripts
run without memory, CPU or pids limits (`KET_WORKERD_MODE=nocgroup`); the watchdog still stops runaways. To enforce
limits, see [Script resource limits](script-limits.md). When cgroup delegation fails, Ket logs a warning and keeps
running without limits.

**Secrets cannot be stored** (`secrets.create` answers `unavailable`). `KET_ENCRYPTION_KEYS` is not set. Set it
and restart; see [Configuration](configuration.md#generating-the-keys).

**Stored secrets stopped opening** (`unreadable` above 0 in `vault.status`). A key was removed from
`KET_ENCRYPTION_KEYS` while values still used it. Put it back.

## The SQL editor answers an error

The ClickHouse user Ket connects as needs access management to create the per-environment editor users. In compose
that is `CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1`; on your own ClickHouse, grant it as described in
[ClickHouse access for the SQL editor](operations.md#clickhouse-access-for-the-sql-editor).

After rotating `KET_SECRET_KEY_BASE`, restart every node at once: editor passwords are derived from it.

## Export links stopped working

Download links are signed with `KET_SECRET_KEY_BASE` and expire after 24 hours. After rotating the secret every
old link fails; `exports.download` mints a new one. Export files are deleted 7 days after the export.

## `ket` commands fail

**A config error in a one-off container.** Commands read the same variables as the server. Pass them: with compose
`docker compose run --rm --no-deps ket <command>` (the compose file sets `KET_CH_URL`, `KET_CH_USER` and
`KET_APP_DB_URL` itself, so `docker run --env-file .env` misses them); with `docker run`
`docker run --rm -it --env-file ket.env -v ket-data:/var/lib/ket ghcr.io/<owner>/ket <command>`, with the server's
env file.

**`analytics freeze` cannot reach the node.** It talks to the running node over Erlang distribution. Run it inside
that container (`docker compose exec ket /opt/ket/bin/ket-entry analytics status`), or set the same
`KET_ERLANG_COOKIE` and `RELEASE_NODE`.

**A binary command cannot reach the server.** Run it as the same user with the same `KET_DATA_DIR`: the cookie is
`<KET_DATA_DIR>/COOKIE` unless `KET_ERLANG_COOKIE` is set.

Exit codes: 0 ok, 1 failed, 2 usage error.

## Ket does not answer

The dashboard, `ket` and the SDKs say this, or "Ket cannot be reached at" the address they tried, when a request got
no answer at all: the server is stopped, the address is wrong, or something between you and it (DNS, a firewall, the reverse proxy) drops the
connection. On the host, `docker ps` shows whether the container runs (`docker start ket` starts it, `docker logs ket`
says why it stopped) and `curl -i http://127.0.0.1:<port>/_health/ready` whether it is ready. When it works there and
not from your machine, look at the [reverse proxy](reverse-proxy.md) and the address in `KET_PUBLIC_URL`.

An open dashboard keeps trying and loads what failed as soon as Ket answers; no reload is needed.

## Queries stop at a time or memory limit

`query_timeout` and `query_limit` name the setting that stopped the statement: `KET_QUERY_TIMEOUT_S` (30 seconds) and
`KET_QUERY_MEMORY_MAX_BYTES` (2 GB). First narrow the time range or select fewer columns; raise the limit when the
analytics database has room for it ([Configuration](configuration.md)).

## Upgrades

**A node is disconnected right after joining**, with a log line naming two versions. Nodes more than one minor
apart cannot share a cluster. Upgrade one minor at a time.

**The Helm `migrate` Job failed.** The upgrade stops before any pod changes, so the old pods keep serving. Read the
Job's log, fix the cause and run `helm upgrade` again.

**`ket-setup upgrade` refuses the version.** Without `--version` it moves to its own version and refuses when that
is older than the bill's tag. Pass `--version`.

More in [Upgrading Ket](upgrades.md).

## `ket-setup`

| Problem | Fix |
|---|---|
| Docker socket not reachable (Linux) | add your user to the `docker` group, or use rootless Docker; `ket-setup` explains both |
| the image is not readable | a private image needs a GitHub token with `read:packages`; `ket-setup` runs `docker login ghcr.io` for you |
| the install stopped half-way (Ctrl-C, reboot, full disk) | run `./ket-setup` again and choose "Continue it"; see [Run it again](setup-cli.md#run-it-again) |
| "an install named … exists and keeps no bill" | an older `ket-setup` made it: run `./ket-setup --bill bill.toml`, or pick another `--name` |
| "… is a restore that did not finish" | run the restore again, it replaces the unfinished one, or `./ket-setup uninstall --name <name> --volumes` |
| a port is in use | the message names the container or the command that finds the program; stop it, or choose another port |
| "Windows reserves port …" | `netsh interface ipv4 show excludedportrange protocol=tcp` lists the reserved ports: choose one outside |
| Docker has too little memory or disk | Docker Desktop: raise `memory=` in `%UserProfile%\.wslconfig` or the disk limit in Settings > Resources; `--min-memory 0` and `--min-disk 0` go on anyway |
| the registry cannot be reached | check DNS, proxy and clock. Offline: `docker save` the image on another machine and `docker load -i ket.tar` here |
| names taken by objects without the install label | another container, volume or network has the name; rename or remove it |
| Doris: `vm.max_map_count` too low | it must be 2000000 or more; `ket-setup` prints the host command |
| macOS: the binary will not open | `xattr -d com.apple.quarantine ./ket-setup` |

Exit codes: 0 ok, 1 failed, 2 usage, 130 cancelled. A failed `restore` exits with the restore's code (2 input,
3 verification mismatch, 4 key failure, 5 the backup's schema is newer than the image: pass `--version`); running it
again replaces the partial install. See [Installing with `ket-setup`](setup-cli.md).

## Backups and restore

Error codes (`backup_key_failed`, `backup_hash_mismatch`, `restore_mismatch`, …) and their fixes are in
[Backups and restore](backups.md#errors). A lost key or passphrase: [Lost keys](backups.md#lost-keys).

## The docs site

**`/docs` shows raw markdown although the docs container runs.** Ket streams `/docs` only when `KET_DOCS_UPSTREAM`
is set on the Ket container. With compose, `.env` needs both `COMPOSE_PROFILES=docs` and
`KET_DOCS_UPSTREAM=http://ket-docs:3000`; a blank value counts as unset. The variable is read at boot: recreate the
Ket container after setting it.

**`502 upstream_error` on `/docs` pages.** Ket cannot reach the container, it timed out (10 s) or answered a 5xx.
Check `docker ps` for `ket-docs` and its health (`/docs/_health`). Meanwhile `.md` paths keep working from the
bundled docs, marked `X-Ket-Docs-Fallback: bundled`, and the `502` names the page's bundled markdown
(`details.markdown`, e.g. `/docs/hosting/upgrades.md`).

**`405` from `/docs`.** Only `GET` and `HEAD`, plus `POST /docs/mcp`, are forwarded.

**`413` from `/docs/mcp`.** Request bodies are capped at 1 MB.

**MCP clients get limited.** The docs MCP allows `DOCS_MCP_RATE_LIMIT` requests per second per client address
(default 10). Behind Ket, the address is the last `X-Forwarded-For` entry. Raise it, or `0` turns the limit off.

**"Open in" sends the text, not a link.** `DOCS_PUBLIC` is `false` (the Docker default), so AI services cannot fetch
your pages and the button copies the page instead. Set `DOCS_PUBLIC=true` only when the site is reachable from the
internet.

**`ket-setup` does not ask about the docs site.** The `[docs]` table is hidden on purpose. Add it to `bill.toml` by
hand and run `./ket-setup --bill bill.toml`: [With `ket-setup`](docs.md#with-ket-setup).
