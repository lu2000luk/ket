# Upgrading Ket

An upgrade is a new image tag (or a new binary) plus the database migrations that come with it. Ket applies the
migrations itself when it boots, so for one node an upgrade is: back up, check, swap, wait for ready.

```sh
# ket-setup install: one command
./ket-setup upgrade --version 1.3.0
```

## Before you upgrade

1. **Take a backup.** Run a backup plan now (`backup_plans.run_now`) or start a one-off backup with
   [`backups.create`](../reference/api/projects/backups.create.md). A backup is the only way back once migrations
   ran. See [Backups and restore](backups.md).
2. **Keep your keys.** A backup is useless without `KET_ENCRYPTION_KEYS` (or the KMS) and, for passphrase
   backups, the passphrase.
3. **List the pending migrations** with the new image against your live databases. Nothing is changed:

   ```sh
   # compose: check out the new release, then
   docker compose build ket
   docker compose run --rm --no-deps ket schema status
   # docker run: the same -e flags (or --env-file) and volume as the server
   docker run --rm --env-file ket.env -v ket-data:/var/lib/ket ghcr.io/<owner>/ket:<new tag> schema status
   ```

   `docker compose run` gives the command the service's whole environment (the `environment:` block sets
   `KET_CH_URL`, `KET_CH_USER` and `KET_APP_DB_URL`, which `.env` does not hold) and its network. `schema status`
   exits 1 when a store is unreachable.
4. **One minor at a time on a cluster.** Nodes at most one minor apart (1.4 with 1.5) work together during a
   rolling upgrade. A node that joins with a bigger gap is disconnected at once.

## Docker Compose

The compose file builds the image from the repository, so upgrading means checking out the new release and
building again:

```sh
cd ket
git fetch --tags
git checkout v1.3.0
cd deploy/compose
docker compose up --build -d --wait
```

`--wait` returns once the new container answers `/_health/ready`. The old container stops first; ingest pauses
for the restart and the SDKs retry. Volumes (`ket-data`, `ch-data`) are kept.

## `ket-setup`

```sh
./ket-setup upgrade --version 1.3.0
```

It pulls the image, runs `schema status` of the new image against the live databases, asks before recreating the
Ket container (`--yes` skips the question) and rewrites the `[image] tag` line of `bill.toml`. Without `--version`
it moves to the ket-setup binary's own version, and refuses when that is older than the bill's tag. Editing the tag
in `bill.toml` and running `./ket-setup --bill bill.toml` does the same, minus the rewrite. Details:
[Installing with `ket-setup`](setup-cli.md#upgrade).

When the bill has a `[docs]` table, the docs container moves to the same tag unless `tag` is pinned in that table
([The docs site and `/docs`](docs.md#with-ket-setup)).

## `docker run`

```sh
docker pull ghcr.io/<owner>/ket:1.3.0
docker stop ket && docker rm ket
docker run -d --name ket ... ghcr.io/<owner>/ket:1.3.0     # the same flags as before
```

The data volume carries everything over. Stopping sends `SIGTERM`, so the node drains before it exits.

## Single-file binary

```sh
unzip ket-server-1.3.0-linux_x64.zip
./ket-server-1.3.0-linux_x64/ket-server schema status   # the new binary, same env and KET_DATA_DIR
./ket-server stop                                       # the running (old) binary
cp ket-server-1.3.0-linux_x64/ket-server ./ket-server
./ket-server                                            # or restart your systemd / launchd unit
```

Run the new binary as the same user with the same `KET_DATA_DIR`, so it finds the data and the Erlang cookie.

## Kubernetes

```sh
helm upgrade ket deploy/helm/ket -n ket --reuse-values --set image.tag=1.3.0
```

The chart's `migrate` Job runs `ket schema up` before any pod changes; if it fails, the old pods keep serving. Pods
are then replaced one at a time and drain on the way out. With `docs.enabled`, the docs Deployment follows
`image.tag` unless `docs.image.tag` is set. The full sequence and the drain settings are in
[Kubernetes and rolling upgrades](kubernetes.md#upgrading).

## After the upgrade

```sh
curl http://127.0.0.1:9090/_health/ready                        # 200, every check "ok"
docker compose exec ket /opt/ket/bin/ket-entry schema status    # nothing pending
docker compose exec ket /opt/ket/bin/ket-entry doctor
```

`ket_build_info{version}` on `/metrics` shows the version each node runs.

## Going back

- **No migrations ran** (`schema status` listed none before the upgrade): put the old tag back the same way you
  upgraded.
- **Migrations ran:** going back to the old tag is no longer possible. Restore the backup you took before the
  upgrade with the old version ([Backups and restore](backups.md#restore)). Data written since that backup is lost.

A backup made by a newer Ket is refused by an older one (`backup_schema_too_new`, CLI exit 5): restore it with the
version that wrote it or a newer one.
