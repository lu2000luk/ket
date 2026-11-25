# Installing with `ket-setup`

`ket-setup` is a single native binary for Windows x64, Linux x64/arm64 and macOS arm64 that installs Ket on a
Docker host (plan 11 §12). It needs Docker Engine 24 or newer (Docker Desktop works) and touches the host only
through Docker: containers, one network and volumes. It never installs Docker or changes host settings.

```sh
./ket-setup              # ask every choice, then create the install
./ket-setup --dry-run    # ask, then print the docker commands instead of running them
./ket-setup --yes        # take every default (managed ClickHouse, SQLite app DB, generated secrets)
./ket-setup --expert     # also offer every KET_* setting
```

Flags: `--name <install>` (prefix of every container, volume and network, default `ket`), `--version <tag>` (the
image tag; alone it prints the ket-setup version), `--image <repo>`.

## What it does

1. Checks Docker: client, daemon, engine version, socket access (on Linux, explains the `docker` group or rootless
   Docker when the socket is not reachable), and prints engine, OS, arch, CPUs and memory.
2. Checks that the image is readable. A private image asks for your GitHub username and a token with the
   `read:packages` scope and runs `docker login ghcr.io --password-stdin`; Docker's credential store keeps it.
3. Pulls the image.
4. Asks: install name; analytics database (ClickHouse, DuckDB, Doris) and whether it already runs (connection
   details plus a connection test) or should run in containers (ClickHouse memory limit; Doris needs
   `vm.max_map_count` of 2000000 or more, the CLI prints the host command when it is lower, and a fixed subnet);
   app database (SQLite file, Turso, Postgres; existing or in a container); secret key base and encryption keyring
   (generate or paste); storage (a new volume, an existing volume, or in expert mode a host directory); ports
   (admin port on 127.0.0.1 by default; database ports unpublished by default); public URL; expert settings; the
   first owner account.
5. Shows a summary (secrets only as `generated` / `pasted`) and creates: the network, the volumes, every secret as a
   file in the `<name>-secrets` volume (written through a throwaway container from stdin), the database containers
   with health checks, then the Ket container (`--restart unless-stopped`, data volume at `/var/lib/ket`, secrets
   volume read-only at `/run/ket-secrets`, `KET_SECRETS_DIR` pointing there). It waits for `/_health/ready` on the
   admin port and creates the owner account with `ket admin create` (password on stdin).

Every object carries the labels `io.ket.install=<name>` and `io.ket.setup-version=<version>`. An install name that
already has objects is refused.

Secrets never appear on a command line, in `docker inspect` env, or on the host: database containers read them from
the secrets volume too (`CLICKHOUSE_PASSWORD_FILE`, `POSTGRES_PASSWORD_FILE`, sqld's `SQLD_AUTH_JWT_KEY_FILE`).

Without a terminal every prompt reads one line from stdin (numbered choices), so answers can be piped.

## Managed databases

| Choice | Containers | Volumes |
|---|---|---|
| ClickHouse | `<name>-clickhouse` (`clickhouse/clickhouse-server:25.8.33.6`, user `ket`, generated password) | `<name>-clickhouse` |
| Doris | `<name>-doris-fe`, `<name>-doris-be` (`apache/doris` 4.1.5, fixed addresses `.10`/`.11` of the chosen /24) | `<name>-doris-fe`, `<name>-doris-be` |
| Postgres | `<name>-postgres` (`postgres:17.12`, user and database `ket`, generated password) | `<name>-postgres` |
| Turso | `<name>-libsql` (`libsql-server` v0.24.33, Ed25519 JWT auth, plain HTTP inside the network) | `<name>-libsql` |

DuckDB and SQLite live in the data volume of the Ket container.

`bill.toml`, unattended re-runs and upgrades, `status` and `uninstall` are not in this version yet.

## macOS

The binary is unsigned: `xattr -d com.apple.quarantine ./ket-setup` before the first run.
