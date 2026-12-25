# Configuration

Ket is configured with `KET_*` environment variables. A few settings can also be stored in the instance from the
dashboard or the API. Secrets can live in files.

```sh
# .env next to deploy/compose/docker-compose.yml
KET_PUBLIC_URL=https://ket.example.com
KET_SECRET_KEY_BASE=<openssl rand -base64 64 | tr -d '\n'>
KET_CH_PASSWORD=<any password>
KET_ENCRYPTION_KEYS=k1:<openssl rand -base64 32>
KET_TRUSTED_PROXIES=cloudflare
```

Every variable, with its type, default and meaning, is in [Environment variables](../reference/env-vars.md).
`deploy/compose/.env.example` lists the same variables with the same comments.

## Where a value comes from

For each setting Ket takes the first of:

1. the environment variable, when it is set;
2. for a secret, the file of that name in `KET_SECRETS_DIR`;
3. for a setting the reference marks *live* or *restart*, the value stored in the instance;
4. the default.

Values are checked at boot. An invalid value stops the boot with one line that names the variable, for example a
`KET_SECRET_KEY_BASE` shorter than 64 bytes or a `KET_CH_PASSWORD` that starts with `change-me`.

## What you must set

| Variable | Why |
|---|---|
| [`KET_SECRET_KEY_BASE`](../reference/env-vars.md#ket_secret_key_base) | signs sessions, tokens and links; 64 bytes or more |
| [`KET_PUBLIC_URL`](../reference/env-vars.md#ket_public_url) | the address users type; compose and the image default to `http://localhost:8080` |
| the analytics database | ClickHouse: [`KET_CH_URL`](../reference/env-vars.md#ket_ch_url) and [`KET_CH_PASSWORD`](../reference/env-vars.md#ket_ch_password); DuckDB: `KET_ANALYTICS_DB=duckdb`; Doris: [`KET_DORIS_URL`](../reference/env-vars.md#ket_doris_url) |
| [`KET_ENCRYPTION_KEYS`](../reference/env-vars.md#ket_encryption_keys) | needed to store script secrets and connector credentials |

The app database defaults to the SQLite file `<KET_DATA_DIR>/app.db`. Set
[`KET_APP_DB_URL`](../reference/env-vars.md#ket_app_db_url) for Turso (`libsql://`) or Postgres (`postgres://`).

## Secrets

A secret can be a file instead of an environment variable, so it never shows in `docker inspect`. Point
`KET_SECRETS_DIR` at a directory with one file per variable, named like the variable:

```sh
docker volume create ket-secrets
head -c 48 /dev/urandom | base64 | docker run --rm -i -e KET_SECRETS_DIR=/run/ket-secrets \
  -v ket-secrets:/run/ket-secrets ghcr.io/<owner>/ket secrets put KET_SECRET_KEY_BASE
```

Then start Ket with the volume mounted read-only and `KET_SECRETS_DIR` set:

```sh
docker run -d -v ket-secrets:/run/ket-secrets:ro -e KET_SECRETS_DIR=/run/ket-secrets ... ghcr.io/<owner>/ket
```

- `ket secrets put <NAME>` reads the value from stdin (a masked prompt on a terminal), never from the command line.
  Files are mode 0600.
- `ket secrets list` prints the names only. `ket secrets rm <NAME>` deletes one after you confirm; without a terminal pass `--yes`.
- A file is read only when its variable is unset: a set variable always wins.
- One trailing newline is stripped.

`ket-setup` installs work this way: every secret is a file in the `<name>-secrets` volume.

### Generating the keys

```sh
openssl rand -base64 64 | tr -d '\n'        # KET_SECRET_KEY_BASE
echo "k1:$(openssl rand -base64 32)"         # KET_ENCRYPTION_KEYS
```

`KET_ENCRYPTION_KEYS` is a comma list of `kid:base64` entries; the first one encrypts new values and every listed
one can still decrypt. Rotating it, or moving to a KMS with `KET_KMS_URI`, is in
[Operating Ket](operations.md#encryption-keys-for-secrets-ket_encryption_keys-ket_kms_uri).

## Settings stored in the instance

Settings marked *live* or *restart* in the reference can be changed without touching the environment: in the
dashboard under **Settings → Instance**, or with the
[`instance_settings.update`](../reference/api/projects/instance_settings.update.md) operation. The body keys are
the variable names in lower case without `KET_`:

```sh
curl -X PATCH https://ket.example.com/api/v1/orgs/<org_id>/admin/settings \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{"trusted_proxies": ["cloudflare"]}'
```

- Only instance admins can change them, and every change is audited.
- A setting whose variable is set is refused: the environment wins, and the dashboard shows it read-only.
- `null` clears a stored value back to its default.
- A change applies on every node at once. *Restart* settings (worker, WAL, symbolizer and plugin settings) apply
  when their process starts again, for example after **Restart instance** (`instance.restart`).

The list of stored settings is in [Operating Ket](operations.md#instance-settings-adminsettings).

## Changing the configuration

| Install | Change | Apply |
|---|---|---|
| Docker Compose | edit `.env` | `docker compose up -d` recreates the container with the new env |
| `docker run` | change the `-e` flags or `--env-file` | remove and run the container again |
| `ket-setup` | edit `[env]` in `bill.toml` | `ket-setup --bill bill.toml` recreates the Ket container |
| Helm | edit your values | `helm upgrade` |
| Binary | export the variables | restart `ket-server` |

## Checking the result

`ket doctor` checks the configuration, the data directories, free disk, the databases and pending migrations, and
exits 1 on any error:

```sh
docker compose exec ket /opt/ket/bin/ket-entry doctor
docker compose exec ket /opt/ket/bin/ket-entry doctor --json
```

The configuration the node actually booted with, with secrets and URL credentials redacted, is on the admin port at
`GET /_admin/config`. It answers loopback callers only, so ask from inside the container:

```sh
docker compose exec ket bash -c \
  'exec 3<>/dev/tcp/127.0.0.1/9090; printf "GET /_admin/config HTTP/1.0\r\n\r\n" >&3; cat <&3'
```

The image has no `curl`; the line above uses bash's `/dev/tcp`.

## Commands use the same configuration

`ket` commands (`doctor`, `schema`, `migrate`, `backup`, `admin`) read the same variables as the server. In a
one-off container pass the same env and volume:

```sh
docker compose run --rm --no-deps ket schema status                                    # compose
docker run --rm -it --env-file ket.env -v ket-data:/var/lib/ket ghcr.io/<owner>/ket schema status  # docker run
```

With compose use `docker compose run`: part of the env is in the compose file's `environment:` block, not in `.env`.

`help`, `version`, `setup` and `secrets` work even when the configuration is incomplete. The others print the
configuration error and exit 1. See [The `ket` command](cli.md).
