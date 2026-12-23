<!-- ket: aliases=guides/self-hosting/setup-cli.md -->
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

```sh
./ket-setup --bill bill.toml          # unattended install, or reconcile an existing install with the bill
./ket-setup upgrade [--version X]     # move the install to another image tag and rewrite the bill's tag
./ket-setup status                    # containers, health, image tags, volumes and sizes, drift from the bill
./ket-setup bill > bill.toml          # the bill kept with the install, when you lost the file
./ket-setup uninstall [--volumes] [--images]
```

Flags: `--name <install>` (prefix of every container, volume and network, default `ket`), `--version <tag>` (the
image tag, default the ket-setup version; alone it prints the ket-setup version), `--image <repo>` (or env
`KET_SETUP_IMAGE`), `--dry-run`, `--yes` (`-y`), `--expert`, `--volumes` and `--images` (uninstall),
`--health-timeout <seconds>` (how long an install, upgrade or restore waits for Ket to be ready: 10 to 86400, default
600), `--min-memory <GiB>` and `--min-disk <GiB>` (what a new install needs, default 1.5 and 5; 0 turns the check
off), `--rollback` (a failed new install removes what it created, without asking), `-h`/`--help`.
`status`, `upgrade` and `uninstall` read `./bill.toml` when it exists, or the file of `--bill`, else the bill kept in
the install's secrets volume.

Exit codes: 0 ok, 1 failed, 2 usage, 130 cancelled (Ctrl-C).

Binaries: the manual workflow `.github/workflows/setup-cli.yml` builds Windows x64, Linux x64/arm64 and macOS arm64
zips (`ket-setup` binary, `LICENSE`, `SHA256SUMS`) as workflow artifacts. Inside a Ket container, `ket setup` prints
where to get it.

## What it does

1. Checks Docker: client, daemon, engine version, socket access (on Linux, explains the `docker` group or rootless
   Docker when the socket is not reachable), and prints engine, OS, arch, CPUs and memory. A new install also needs
   enough memory and free disk: see [Checks before anything is created](#checks-before-anything-is-created).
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
   admin port and creates the owner account with `ket admin create --project app` (password on stdin), so the dashboard opens on
   a project `app` with the environments `dev` and `prod`.

Every object carries the labels `io.ket.install=<name>` and `io.ket.setup-version=<version>`; containers also carry
`io.ket.spec`, a hash of their `docker run` arguments, which reconcile compares.

6. Offers to write `bill.toml` to the working directory (an existing one is overwritten only on an explicit yes).
   The bill holds every choice and no secret: see the [`bill.toml` reference](../reference/bill-toml.md).

Secrets never appear on a command line, in `docker inspect` env, or on the host: database containers read them from
the secrets volume too (`CLICKHOUSE_PASSWORD_FILE`, `POSTGRES_PASSWORD_FILE`, sqld's `SQLD_AUTH_JWT_KEY_FILE`).

Without a terminal every prompt reads one line from stdin (numbered choices), so answers can be piped.

## Checks before anything is created

Each problem stops the run with what is wrong and the command that fixes it on your system. Nothing has been created
at that point. The checks run through Docker, so they describe the machine Docker runs on.

| Check | What stops the run |
|---|---|
| Docker | not installed, not running, no access to the socket, older than 24, running Windows containers, a processor that is neither x64 nor arm64 |
| Memory | less than 1.5 GiB for Docker (`--min-memory`). A database that may use more than Docker has is a warning |
| Disk | less than 5 GiB free where the data goes (`--min-disk`) |
| Network | the registry cannot be reached: DNS, proxy, clock or certificate, rate limit. An image that is already on the host is used without a network, so an offline host only needs `docker load` |
| Ports | a public, admin or database port that is taken, reserved by Windows, below 1024 with rootless Docker, or used twice. A question that asks for a port says so at once and asks again |
| Storage | an existing volume or host directory that is missing, that another container uses, or that Ket's user cannot write to |

```console
$ ./ket-setup --yes
✖ port 8080 is in use by the container web
  → docker stop web, or choose another port (bill.toml: public_port and admin_port of [ket]; …)
```

## Run it again

Running `ket-setup` twice is safe. It keeps the bill of every install in the `<name>-secrets` volume (the bill holds
no secret), so an install that was cut off (Ctrl-C, a reboot, a full disk, a failed pull) is continued from its
earlier answers:

```console
$ ./ket-setup
⚠ The install ket is not complete: ket-clickhouse stopped, ket missing.
? What now?
❯ Continue it              keeps every earlier answer and secret
  Install under another name
  Remove it and start over  deletes its containers and volumes
  Cancel
```

- A complete install offers "Check and repair it": only what differs from its bill is changed.
- With `--yes` an existing install is continued or repaired without a question.
- The checks for memory and free disk are for a new install: an existing one is continued without them.
- An install that was cut off before its owner account was made asks for it when it is continued (`--yes` prints the
  command that creates it).
- A run that stopped before the bill was kept cannot be continued: it prints the commands that remove what it made.
- When a new install fails, `ket-setup` asks whether to remove what it created (`--rollback`: yes, without asking).
  Without a terminal it leaves everything in place, and prints the command that continues and the commands that remove.
  Objects that were there before are never removed.
- `./ket-setup bill --name ket > bill.toml` writes the kept bill to a file.
- An install made by an older `ket-setup` keeps no bill until the next `ket-setup --bill bill.toml`.

## Managed databases

| Choice | Containers | Volumes |
|---|---|---|
| ClickHouse | `<name>-clickhouse` (`clickhouse/clickhouse-server:25.8.33.6`, user `ket`, generated password) | `<name>-clickhouse` |
| Doris | `<name>-doris-fe`, `<name>-doris-be` (`apache/doris` 4.1.5, fixed addresses `.10`/`.11` of the chosen /24) | `<name>-doris-fe`, `<name>-doris-be` |
| Postgres | `<name>-postgres` (`postgres:17.12`, user and database `ket`, generated password) | `<name>-postgres` |
| Turso | `<name>-libsql` (`libsql-server` v0.24.33, Ed25519 JWT auth, plain HTTP inside the network) | `<name>-libsql` |

DuckDB and SQLite live in the data volume of the Ket container.

## Unattended runs and reconcile (`--bill`)

`ket-setup --bill bill.toml` runs the same steps without questions:

- Objects of the install that match the bill are kept (a stopped container is started); a container whose settings
  or image differ is recreated (the Ket container at once, a database container after a confirmation or with
  `--yes`; volumes stay); an object not in the bill is reported and left in place.
- Names taken by objects without the install label stop the run.
- Secrets already in the volume are not rewritten. A missing secret is asked for on a terminal, or regenerated when
  the bill says `source = "generated"`, except when that would lose data: a generated `KET_ENCRYPTION_KEYS` is not
  regenerated once the data volume (or the existing volume or bind path) holds anything, and credentials a database
  volume already holds are not either. A regenerated `KET_CH_PASSWORD` recreates the ClickHouse and Ket containers.
- `--version X` uses that tag for this run without editing the file. `--dry-run` prints the plan without comparing
  existing objects.
- The Doris bootstrap (root password, `CREATE DATABASE IF NOT EXISTS`) runs on every reconcile, so a re-run
  finishes a first run that failed part-way.
- A `[docs]` table, which ket-setup never asks for, runs the docs site next to Ket
  ([docs on your instance](docs.md#with-ket-setup)).

## Upgrade

`ket-setup upgrade --version X` (default: the CLI's own version, refused when that is older than the bill's tag)
pulls the new image, runs `schema status` of the new image against the live databases to list pending migrations,
asks before recreating the Ket container (`--yes` skips it; Ket migrates at boot) and then rewrites only the
`[image] tag` line of the bill. When migrations are pending it warns that going back to the old tag is no longer
possible once they ran; with none, putting the old tag back stays possible. Without a `bill.toml` it works from the
bill kept in the secrets volume (`ket-setup upgrade --name ket`). Editing the tag
in the bill and running `--bill` does the same, minus the rewrite.

## Restore a backup into a fresh install

`ket-setup restore [--from <url> | <file>] [--bill <file>]` builds a new install from a `.ketbak` backup
(plan 13 §9; plans, destinations, keys and the other restore paths are in [Backups and restore](backups.md)). The source is an `s3://`, `r2://` or `hf://buckets/…` URL, a `file://` URL or a path on this host
(mounted read-only into the one-off containers). Then:

1. Docker checks, image check and pull, as for an install.
2. Remote sources: `KET_BACKUP_ACCESS_KEY_ID` and `KET_BACKUP_SECRET_ACCESS_KEY` from the environment, else asked
   (for Hugging Face: user name and token). They reach Docker only as environment variables, never as arguments.
3. `backup inspect` in a throwaway Ket container reads the header (id, scope, Ket version, the app-DB and analytics
   kinds it came from; any kind can receive it). An unauthenticated header (`auth: none`) is confirmed, or under
   `--yes` needs `--accept-unauthenticated`.
4. The install questions (or the bill; its secrets still come from prompts or are generated, never from the bill).
   No owner account is asked for: the backup has its members.
5. Keys: a backup that only the keyring opens needs the old keyring pasted (`KET_ENCRYPTION_KEYS`); otherwise
   the passphrase comes from `KET_BACKUP_PASSPHRASE` or a hidden prompt. With a generated keyring and a backup
   made with `include_keyring`, the restore writes the backup's keyring out and ket-setup puts it into the secrets
   volume as `KET_ENCRYPTION_KEYS` (the bill then records it as `pasted`). A generated keyring without that warns
   that the vault's secrets of the backup will not open.
6. Network, volumes, secrets and the database containers are created and waited for; the Ket container is not.
7. `docker run --rm <image> backup restore <source> --mode empty --yes` with the install's network, data volume,
   settings and the secrets volume read-only: schema, data, objects, then the count verification.
8. The Ket container starts and is waited for; without `--bill` the bill is offered.

A failed restore leaves Ket stopped. Run the same command again: it recognizes the unfinished restore, asks, removes
it and starts from empty databases (`--rollback` removes it as soon as it fails). It removes only the volumes it made:
a host directory or volume of yours, or a database that runs elsewhere, keeps what the failed restore wrote, and
ket-setup prints the command that empties it. Until then `ket-setup` and `--bill`
refuse to start Ket on that half of the data. ket-setup exits with
the restore's code (2 input, 3 verification mismatch, 4 key failure, 5 the backup's schema is newer than the image:
pass `--version`). `--skip-preverify` skips the verify read of a remote backup; `--dry-run` prints every command,
the restore included, without reading the backup.

## Status and uninstall

`ket-setup status` lists the install's containers with health and image, the network, the volumes with sizes and,
with a bill, the drift (in the bill but not created, differs from the bill, not in the bill).

`ket-setup uninstall` removes the containers and the network carrying `io.ket.install=<name>` after one
confirmation (`--yes` skips it). `--volumes` also deletes the volumes: it lists them with sizes and asks you to type
the install name. `--images` also removes the images the containers used. `--dry-run` prints the commands.
`bill.toml` and the ghcr.io credentials are never touched.

## The docs site (`[docs]`)

`ket-setup` can run the docs site container (`ghcr.io/<owner>/ket-docs`) next to Ket, reached at
`<public URL>/docs`. It never asks about it, not even with `--expert`: add a `[docs]` table to `bill.toml` by hand
and run `./ket-setup --bill bill.toml`.

```toml
[docs]
enabled = true
```

The container `<name>-docs` gets no published port, volume or secret, and Ket gets
`KET_DOCS_UPSTREAM=http://<name>-docs:3000`. `upgrade` moves its tag with Ket's unless `tag` is pinned in the table;
`enabled = false` stops it. Every key: [The docs site and `/docs`](docs.md#with-ket-setup).

## macOS

The binary is unsigned: `xattr -d com.apple.quarantine ./ket-setup` before the first run.
