<!-- ket: aliases=guides/self-hosting/cli.md -->
# The `ket` command

Every Ket image and release runs `ket` commands (plan 11 §9); a [single-file binary](binaries.md) runs them as `./ket-server <command>`. The image's entrypoint `bin/ket-entry` sends the
release commands (`start`, `start_iex`, `daemon`, `daemon_iex`, `eval`, `rpc`, `remote`, `stop`, `restart`, `pid`,
`version`) to `bin/ket` and every other command to `Ket.CLI`, so:

```sh
docker run --rm -it -v ket-data:/var/lib/ket ghcr.io/<owner>/ket doctor          # a one-off container
docker exec -it ket /opt/ket/bin/ket-entry analytics status                       # inside the running one
docker exec -it ket /opt/ket/bin/ket remote                                       # IEx on the running node
```

A one-off container needs the same env (and volume) as the server. With compose installs run
`docker compose run --rm --no-deps ket <command>`: `--env-file .env` alone misses the compose file's `environment:`
block (`KET_CH_URL`, `KET_CH_USER`, `KET_APP_DB_URL`).

| Command | What it does |
|---|---|
| `ket migrate <from> <to> [flags]` | copies an install between app-DB kinds (`turso`, `sqlite`, `postgres`) or analytics kinds (`clickhouse`, `duckdb`, `doris`); see [Moving data with `ket migrate`](migrate.md) |
| `ket schema up` | applies the app DB and analytics backend migrations under the boot migration lock (what boot does with `KET_AUTO_MIGRATE=true`) |
| `ket schema status` | the pending versions per store; exit 1 when a store is unreachable |
| `ket doctor [--offline] [--json]` | checks the config, data directories, open-files limit, free disk, cgroup delegation, the build tools, and (online) the app DB, the analytics backend (ClickHouse version and cluster, DuckDB version and file, Doris version), clock skew against ClickHouse or Doris and pending migrations; exit 1 on any error |
| `ket backup create` / `list` / `inspect` / `verify` / `restore` / `check` | makes, reads and restores `.ketbak` backups, and checks a restored instance; see [Backups and restore](backups.md#from-the-command-line-with-ket-stopped) |
| `ket secrets put <NAME>` / `list` / `rm <NAME> [--yes]` | manages `KET_SECRETS_DIR`: the value of `put` comes from stdin (a masked prompt on a terminal), never argv; files are mode 0600; `list` prints names only; `rm` asks before it deletes, and needs `--yes` without a terminal |
| `ket admin create <email>` | creates an org owner with a password (prompted twice, or `--password-file F`, or one line on stdin); `--org SLUG` (created when missing; default the only org, or `default`), `--project SLUG` (that project of the org, created when missing with the environments `dev` and `prod`), `--name`, `--reset` (new password for an existing member) |
| `ket analytics freeze` / `unfreeze` / `status` | the analytics write freeze of the running node (plan 11 §10.5), over Erlang distribution: run it where the node runs (`docker exec`) |
| `ket setup` | where to get the host-side setup CLI |
| `ket version`, `ket help [command]` | |

Exit codes: 0 ok, 1 failed, 2 usage error (`ket backup` has [three more](backups.md#from-the-command-line-with-ket-stopped)).

## Configuration for commands

Commands read the same env as the server. A command that does not need the config (`help`, `version`, `setup`,
`secrets`) works even when the config is incomplete; the others print the config error and exit 1. Commands start
only what they need (the app DB pool, the analytics client), never the listeners or roles.

- `KET_DATA_DIR` (default `/var/lib/ket`) is the base of the default paths: `app.db` (when `KET_APP_DB_URL` is
  unset), `wal/`, `objects/`, `geoip/`, `symcache/`. A path var you set wins.
- `KET_SECRETS_DIR`: a directory of one file per secret var (`<dir>/KET_SECRET_KEY_BASE`, `<dir>/KET_CH_PASSWORD`,
  ...). At boot a file supplies its var when the env var is unset; a set env var always wins. One trailing newline
  is stripped.

```sh
docker volume create ket-secrets
head -c 48 /dev/urandom | base64 | docker run --rm -i -e KET_SECRETS_DIR=/run/ket-secrets \
  -v ket-secrets:/run/ket-secrets ghcr.io/<owner>/ket secrets put KET_SECRET_KEY_BASE
```

## Prompts

On a terminal, choices move with the arrow keys (or take a digit) and passwords are masked. Without a terminal
every prompt reads one line from stdin, so answers can be piped. Colors are off without a terminal or with
`NO_COLOR` set.

## Remote calls

`analytics …` connects to the running node as a hidden Erlang node: target `RELEASE_NODE` (the release default is
`ket@<host>`), cookie `KET_ERLANG_COOKIE` or the release cookie (`RELEASE_COOKIE`).
