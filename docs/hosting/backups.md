<!-- ket: aliases=guides/self-hosting/backups.md -->
# Backups and restore

Ket backs itself up into one self-describing file per run, `<bkp_id>.ketbak`, and restores from it into the same
instance or a new one, with any app database (SQLite, libSQL/Turso, Postgres) and any analytics backend
(ClickHouse, DuckDB, Doris). Backups are configured as **plans** (what, where, when, how long to keep, compressed
and/or encrypted); every action is an Op, so the dashboard, the REST API, MCP, scripts and the `ket backup` commands
all do the same thing. The byte layout is in the [`.ketbak` reference](../reference/backup-format.md).

Ket backups do not replace point-in-time recovery: see [provider tools](#provider-tools-next-to-ket-backups).

## What a backup contains

A backup has one scope: `instance` (everything), `org`, `project` or `env`. A narrower scope is a filter over the same
data, and a wider backup can restore a narrower scope (an instance backup can restore one env).

| Part | `include` key | Default | Notes |
|---|---|---|---|
| App database: every table of the scope | — | always | read in one snapshot (Postgres exported snapshot, SQLite `VACUUM INTO` copy, Turso read transaction) |
| Secrets vault rows | — | always | still wrapped by your keyring or KMS; a backup never unwraps them |
| Analytics | `analytics` | `logical` | `logical`: rows, restorable into any backend; `native`: a ClickHouse or Doris snapshot next to the file (instance scope, `s3`/`r2` destinations, same backend kind only); `skip` |
| Git repositories and objects (crash dumps, attachments, exports, script bundles …) | `objects` | on | sealed objects are copied as stored |
| Request traces | `request_traces` | off | short-lived diagnostics |
| Your keyring (`KET_ENCRYPTION_KEYS`) | `keyring` | off | inside the encrypted payload only, needs a passphrase recipient ([lost keys](#lost-keys)) |
| Config | — | always | a redacted dump; a restore prints the differences, it never applies env vars |

Not included: the ingest WAL, node heartbeats, caches, finished Oban jobs, the backup catalog of other runs.

Analytics and the app DB are cut at one moment (`cutAt`) with the analytics write freeze; ingest keeps running into
the WAL meanwhile. If the WAL fills to half of `KET_WAL_MAX_BYTES` before the analytics part is written, Ket lifts the
freeze and marks the backup `consistency: fuzzy` (rows newer than the cut may be in it; restore tolerates that).
Every run is a full backup of its scope; there are no incremental chains in v1.

## Destinations

| Destination | `destination` | Who |
|---|---|---|
| S3-compatible bucket (AWS S3, MinIO, Garage, SeaweedFS, Backblaze B2, GCS interop) | `{kind: "integration", integration_id}` of an `s3` install | `backups:write` |
| Cloudflare R2 | an `r2` install | `backups:write` |
| Hugging Face Storage Bucket | an `hf_bucket` install | `backups:write` |
| Download | `{kind: "download"}`: staged on the node, deleted after `download_ttl_h` (default 24 h) | `backups:write` + `data:export` to download |
| Staging | `{kind: "staging"}`: kept on the node in `KET_BACKUP_STAGING_DIR` | `backups:write` |
| A local directory | `{kind: "local", path: "/mnt/backups"}`: an absolute path on the node, e.g. a mounted volume | instance admin |

Remote destinations are [integrations](../admin/integrations/README.md) with the `backup_target` capability: their
credentials live in the vault, **Test** writes, reads and deletes a probe object and runs a small multipart upload,
and their health shows with the other installs. An instance-scope plan uses an install of the owner's org. Files land
at `<prefix>/<scope>/<yyyy>/<mm>/<bkp_id>.ketbak`; Ket never relies on object metadata, so listing a bucket
(`backup_plans.rescan`, `ket backup list`) reads each file's header with one ranged GET.

Staging, download and local directories on the data volume are not off-site: a lost disk takes the backups with it.
Use a remote destination for at least one plan.

### S3 and S3-compatible stores (`s3`)

1. Create a private bucket. Give Ket an access key limited to it: `s3:PutObject`, `s3:GetObject`, `s3:DeleteObject`,
   `s3:ListBucket`, `s3:AbortMultipartUpload`, `s3:ListMultipartUploadParts`.
2. Add a lifecycle rule that aborts incomplete multipart uploads after a few days (a killed run leaves one).
3. Install the `s3` integration: bucket, optional prefix (no leading or trailing slash), region (default
   `us-east-1`), endpoint (empty for AWS; e.g. `http://minio:9000` for MinIO), path-style addressing (on by
   default for non-AWS endpoints), storage class (AWS only: `STANDARD`, `STANDARD_IA`, `ONEZONE_IA`,
   `INTELLIGENT_TIERING`, `GLACIER_IR`), and the access key id and secret as credentials. Press **Test**.

Integrations may reach private networks (a MinIO on your LAN works); loopback and cloud metadata addresses stay
refused.

### Cloudflare R2 (`r2`)

1. In the Cloudflare dashboard, create an R2 bucket and an R2 API token with **Object Read & Write** on that bucket.
   Copy its S3 access key id and secret, and your account id.
2. Install the `r2` integration: account id, jurisdiction (`default`, `eu` or `fedramp`, as the bucket was created),
   bucket, prefix, and the key pair. The endpoint is `https://<account_id>[.<jurisdiction>].r2.cloudflarestorage.com`
   with region `auto`; set `endpoint` only to override it.
3. R2 aborts stale multipart uploads after 7 days by default; keep that rule.

### Hugging Face Storage Buckets (`hf_bucket`)

[Storage Buckets](https://huggingface.co/docs/hub/en/storage-buckets) are mutable, non-versioned object storage on
the Hub: a deleted backup frees its storage, unlike a dataset repo whose git history keeps every version. Ket talks
to them through their [S3-compatible gateway](https://huggingface.co/docs/hub/storage-buckets-s3).

1. Create a **private** bucket on the Hub under your user or organization (Ket does not create it).
2. Create a Hugging Face access token with write access, limited to that bucket if you use a fine-grained token (an
   organization can use a service-account token). In the token's menu choose **Generate S3 credentials**: you get
   an access key id starting with `HFAK` and a secret. They inherit the token's scope; revoking the token revokes
   them.
3. Install the `hf_bucket` integration: namespace (the user or organization), bucket, prefix and the HFAK key pair.
   The endpoint is `https://<namespace>.s3.hf.co` (path style, region `us-east-1`); set `endpoint` only to override
   it. Press **Test**: a missing bucket or a read-only token is reported there.

What to know: uploads use 256 MiB parts; incomplete uploads expire after 7 days; the gateway has no lifecycle rules,
so Ket's own retention is what deletes old files; downloads follow the gateway's redirect to the CDN. `native`
analytics snapshots are not offered on HF. Xet deduplication saves nothing on compressed or encrypted files; only an
unencrypted, uncompressed plan dedupes across runs, at the cost of plaintext on HF. Pricing and the free allowance
are [Hugging Face's](https://huggingface.co/storage).

## Plans

A plan is created with `backup_plans.create` (`POST /api/v1/orgs/:org_id/backup-plans`); the scope fields pick
`instance` (instance admins), `org`, `project` or `env`.

| Field | Default | Meaning |
|---|---|---|
| `name` | — | shown in runs, alerts and webhook events |
| `destination` | — | see [Destinations](#destinations); `prefix` adds a folder under the install's prefix |
| `include` | `{analytics: "logical", objects: true, request_traces: false, keyring: false}` | [contents](#what-a-backup-contains) |
| `compression` | `{algo: "zstd", level: 3}` | `zstd` 1–19, `gzip` 1–9, `none` |
| `encryption` | `keyring` | `none`, `keyring`, `passphrase`, `keyring+passphrase` ([keys](#encryption-and-keys)) |
| `passphrase` | — | at least 12 characters; stored wrapped by the keyring or KMS so scheduled runs can use it; never returned (`passphrase_set` says whether one is stored) |
| `schedule`, `timezone` | none, `UTC` | 5-field cron in that IANA time zone; no schedule = manual only |
| `retention` | `{keep_last: 3, daily: 7, weekly: 4, monthly: 6, yearly: 0}` | [retention](#retention) |
| `verify` | `{after_upload: "header", deep_cron: "0 4 * * 0"}` | [verification](#verification) |
| `download_ttl_h` | 24 | 1–720: how long a downloadable file stays staged |
| `enabled` | true | a disabled plan neither runs nor prunes |

`backup_plans.run_now` starts a run at once; `backups.create` makes a one-off backup without a plan. One backup runs
per instance at a time (a second waits or answers `conflict`). A missed schedule (node down) runs once, late.

The plan and run Ops are `sensitive` (they ask for sudo mode in the dashboard); creating, changing or deleting plans,
downloading and restoring are audited.

## Encryption and keys

Each backup gets a random data key. The body is encrypted with AES-256-GCM in 1 MiB chunks; the data key is wrapped
for one or two recipients, and either one opens the file:

| `encryption` | Opened by | Use it for |
|---|---|---|
| `keyring` (default) | the keyring key (`KET_ENCRYPTION_KEYS`) or KMS key (`KET_KMS_URI`) that was active when the backup was written, on any instance that has it | everyday backups: nothing new to remember, and a restore needs these keys for the vault rows anyway |
| `passphrase` | the passphrase (Argon2id, 64 MiB, 3 passes) | backups you may restore where the keyring is not |
| `keyring+passphrase` | either | off-site copies (recommended) |
| `none` | anyone with the file | only for data you would store in plaintext; the header still carries both hashes |

Compression always runs before encryption. The file's header stays readable without any key (scope, sizes, hashes,
Ket and schema versions), so listing and inspecting never need a key; trusting the header for a restore does (it is
authenticated by an HMAC under the backup's key).

### Lost keys

- **Keyring recipient only, keyring lost** (or the KMS key deleted or access revoked): the backup cannot be opened.
  Neither could the vault rows inside it. There is no recovery.
- **Passphrase lost**: that recipient is useless; with `keyring+passphrase` the keyring still opens the file.
- **`include.keyring: true`** puts your `KET_ENCRYPTION_KEYS` entries inside the encrypted payload, so a restore on
  a machine without them still opens the vault. It needs a passphrase recipient (a keyring-only backup cannot carry
  the keys that open it). Whoever has the file and the passphrase has every secret of the scope.
- Rotating the keyring does not re-encrypt old backups: keep retired keys in `KET_ENCRYPTION_KEYS` for as long as
  backups wrapped with them are kept.
- Store the keyring and the passphrase outside the machine and outside the backup destination (a password manager,
  a sealed envelope).
- Crypto-shredded environments stay shredded: their sealed objects are copied sealed and their keys stay destroyed.

## Retention

Grandfather-father-son over the plan's successful backups: keep the newest `keep_last`, plus the newest backup per day
for `daily` days, per ISO week for `weekly` weeks, per month for `monthly` months and per year for `yearly` years,
counted in the plan's time zone over days that have a backup (a stopped plan keeps its history). One backup can
satisfy several buckets. The others become `expired` and are deleted from the destination right after the plan's next
successful run, never after a failed one. Manual runs count only with `retention.include_manual: true`;
`pre_restore` backups are kept until deleted by hand (`backups.delete`). The defaults keep at most 20 files.

## Verification

| Level | When | Checks | Key |
|---|---|---|---|
| `none` | never | no check after upload; the deep check still runs when `deep_cron` is set | no |
| `header` | after every upload (default) | the stored size, the header bytes and the header MAC | no |
| `full` | after every upload, when set | also re-reads the body and checks `processedHash` | no |
| deep | `verify.deep_cron` (weekly by default, the newest backup of each plan) or `backups.verify` with `deep: true` | decrypts and decompresses, checks every chunk, `rawHash`, every entry and the manifest, writes nothing | yes |

A failed check keeps the file, marks it `verify_status: failed` and sends `backup.verify_failed`.
`ket backup verify <file|url> [--deep]` does the same from the command line.

## Alerts and metrics

- Webhook events: `backup.succeeded`, `backup.failed`, `backup.verify_failed`, `restore.started`,
  `restore.finished`, `restore.failed` ([webhook events](../reference/webhook-events.md)).
- Ops alert rules ([alerts guide](../admin/alerts.md)): the event metrics `backup.failed` and `backup.verify_failed`
  (resolved by `backup.succeeded`, one incident per plan) and the threshold metric `backup.age` (hours since a plan's
  newest good backup; e.g. `backup.age > 26` for a daily plan). Send them to any notification integration.
- Prometheus: `ket_backup_last_success_timestamp_seconds{plan}`, `ket_backup_duration_seconds`,
  `ket_backup_bytes{kind}` and `ket_restore_running`.

## Downloading and uploading

- `backups.download` returns a one-hour URL (`GET /api/v1/objects/<token>`) that streams the file, resumable with
  `Range`, also for backups at a remote destination. It needs `backups:write` and `data:export`: the file holds all
  data of its scope.
- `backups.upload_url` returns an upload URL for a `.ketbak` you want to restore: send it with `PUT` in chunks of up to
  64 MiB with `Content-Range`. Each chunk answers `308` with the bytes received so far (`Range`), a chunk at the wrong
  offset `409`, and the last one `201 {backup_id}`. The file is checked (magic, version, `processedHash`) and joins
  the catalog as `source: upload`.
- `backup_plans.rescan` lists the plan's destination and adds files the catalog does not know (`source:
  discovered`), e.g. after restoring into a new instance.

## Restore

A restore reads a catalog backup (`backup_id`, uploads included), a destination URL or a local file, and always
validates first, in this order: magic and format version, header, key and header MAC, then the body hashes. A remote
source is read once in full before anything is written (`skip_preverify` trades that second read for the risk of a
half-applied restore).

| Mode | Target | What happens |
|---|---|---|
| `dry_run` | any | validation, the full stream decoded, per-table counts backup vs target, the schema steps that would run, warnings. Writes only the report |
| `empty` | a target without the scope's data (a fresh install) | instance admins only; the schema is created at the backup's version, the data loaded, then migrated forward to this Ket |
| `replace` | an existing scope | Ket writes a `pre_restore` backup of the target scope first (skipping it needs `skip_pre_restore` plus the scope's id typed into `confirm_scope`), puts the scope in maintenance mode, deletes the scope's rows and objects, loads, verifies and leaves maintenance. Other scopes are not touched |

Any backup restores any scope it contains (`scope`, `project_id`, `env_id`). Ids are kept: restoring into a different
env id is refused, and there is no "restore as a copy". The target's audit log, backup catalog, backup plans, member
accounts and keyring config are never replaced; restored audit rows are added where their ids are missing, and the
restore itself is audited after the load.

Cross-kind restores work: a Postgres backup into SQLite, a ClickHouse backup into DuckDB or Doris and back (logical
analytics; rollups are rebuilt from the restored rows). `native` analytics snapshots restore only into the same
backend kind.

Schema versions: a backup from an older Ket restores into an empty target and is migrated forward the normal way; a
scoped or `replace` restore from an older Ket works when every migration in between is expand-only, else it is
refused with the way out (restore into an empty scratch instance, back up the scope, restore that). A backup from a
newer Ket is refused (`backup_schema_too_new`, or `backup_format_too_new` for a newer file format): upgrade Ket first.

At the end Ket compares the row counts per table and up to 100 sampled rows by key with the backup's manifest. A
difference fails the restore with `restore_mismatch`; nothing is rolled back automatically (the `pre_restore` backup
is the undo). A killed restore resumes from its checkpoints with `resume_id` (CLI `--resume <rst_id>`).

### From the API or dashboard

`restores.create` (`POST /api/v1/orgs/:org_id/restores`) takes `backup_id` or `url`, `mode`, the scope, `passphrase`
for passphrase backups, `accept_unauthenticated` for a backup whose header is not authenticated (`auth: none`),
`keep_maintenance` to stay in maintenance afterwards, and the flags above. It needs `backups:admin` (plus instance
admin for instance scope or `empty` mode) and always asks for confirmation: agents and MCP clients get
`confirmation_required` and the approval happens on Ket's own origin. `restores.get`, `restores.list` and
`restores.cancel` follow the run; webhook events `restore.started`, `restore.finished`, `restore.failed` report it.

### From the command line, with Ket stopped

The `ket` command restores a dead instance: it runs in its own process against the configured app DB and analytics
database and is refused while a node heartbeats (use `restores.create` then). In Docker:
`docker compose run --rm --no-deps ket backup …` with compose, or
`docker run --rm --env-file ket.env -v ket-data:/var/lib/ket ghcr.io/<owner>/ket backup …` (see [the `ket` command](cli.md)).

```sh
ket backup list --from s3://ket-backups/prod?endpoint=https://minio.lan:9000&path_style=1
ket backup inspect r2://<account_id>/ket-backups/instance/2026/11/bkp_01jf3….ketbak
ket backup verify ./bkp_01jf3….ketbak --deep
ket backup restore hf://buckets/acme/ket-backups/instance/2026/11/bkp_01jf3….ketbak --mode dry_run
ket backup restore ./bkp_01jf3….ketbak --mode empty --yes
ket backup restore ./bkp_01jf3….ketbak --mode replace --scope env:env_01jf… --yes
ket backup create --scope instance --to file:///mnt/backups --encrypt keyring+passphrase
ket backup check
```

| Input | Where it comes from |
|---|---|
| Source and destination URLs | `s3://<bucket>/<prefix>?endpoint=<url>&region=<r>&path_style=1`, `r2://<account_id>/<bucket>/<prefix>[?jurisdiction=eu]`, `hf://buckets/<namespace>/<bucket>/<prefix>`, `file:///<path>` or a path; `KET_BACKUP_TARGET` is the default |
| Bucket credentials | `KET_BACKUP_ACCESS_KEY_ID`, `KET_BACKUP_SECRET_ACCESS_KEY` (env or `KET_SECRETS_DIR` files, never arguments) |
| Passphrase | `KET_BACKUP_PASSPHRASE` or a hidden prompt |
| Keyring | `KET_ENCRYPTION_KEYS` or `KET_KMS_URI`, as at boot; `--keyring-out <path>` writes the keyring of an `include_keyring` backup |

Other flags: `--json`, `--accept-unauthenticated`, `--skip-preverify`, `--skip-pre-restore`, `--allow-dev-format`
(development-build files). Exit codes: 0 ok, 1 any other failure (destination, I/O or permission errors), 2 usage or missing
input, 3 verification mismatch (`restore`) or a problem found (`check`), 4 key failure, 5 version refused.

### Into a fresh install with `ket-setup`

`ket-setup restore --from <url>` (or a file) builds a new Docker install from a backup: it reads the header, asks the
install questions (prefilled from `--bill <file>`), asks for the keyring or the passphrase, creates the containers with
Ket stopped, runs `backup restore --mode empty` through the image and starts Ket. Details, flags and exit codes:
[Installing with `ket-setup`](setup-cli.md#restore-a-backup-into-a-fresh-install).

## Check a restored instance

A backup is proven only by restoring it. `ket backup check` tells whether an instance is ready to serve: every
migration is applied, the keyring opens the stored secrets, every analytics table can be read and the bundle of every
deployed script is intact. It writes nothing. Exit code 0 is ready, 3 is a problem, one per line. On DuckDB stop Ket
first: only one process can open the file.

To know that nothing was lost, compare the restored instance with the one you backed up:

```sh
# on the source, with Ket stopped, right before the backup
ket backup check --json > expected.json
ket backup create --to file:///mnt/backups --encrypt keyring

# on the restored instance, before Ket starts
ket backup restore /mnt/backups/bkp_01jf3….ketbak --mode empty --yes
ket backup check --against expected.json
```

The report holds, for the whole instance:

| Part | What is compared |
|---|---|
| App database | the rows of every table. A restore writes its own audit, webhook and job rows, so those tables may have more |
| Analytics | the rows of every table, and a checksum of all values that is the same on ClickHouse, DuckDB and Doris |
| Flags | the result of every flag for 50 made-up users in every environment, at the same point in time |
| Scripts | the version, source hash and hooks of every live deployment |

So the two sides may run different databases. The report contains counts and hashes, no data and no secrets. The
checksum reads every row: tables above `--checksum-max` rows (default 1000000) are only counted, `0` counts all of
them, and the command names the tables it only counted. With `--against`, a running Ket is refused, because rows it writes would show up as differences.

### Restore drill

Repeat this on a schedule, not only after an incident; once per release or per quarter is common. For an install with
`ket-setup`, restore the newest backup under another name and other ports, check it, and remove it:

```sh
./ket-setup restore --from "r2://<account_id>/ket-backups/instance/2026/12/bkp_01jf3….ketbak" --name ket-drill
docker exec ket-drill /opt/ket/bin/ket-entry backup check
./ket-setup uninstall --name ket-drill --volumes
```

On DuckDB the check needs Ket stopped. Replace the `docker exec` line with a check in a container of its own, with the
same settings, volumes and network:

```sh
docker stop ket-drill
docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' ket-drill > drill.env
docker run --rm --env-file drill.env --volumes-from ket-drill --network ket-drill \
  "$(docker inspect -f '{{.Config.Image}}' ket-drill)" backup check
```

Write down how long it took: that is your recovery time (RTO). A restored copy has the same plans, webhooks and
integrations as the original, so give the drill a host without access to production systems, or remove it right after
the check. If you erase user data on request, run `compliance.reapply_erasures` after every real restore.

Ket's own drill is `node scripts/backup-drill/drill.mjs --build` in the repo (workflow `backup-drill.yml`): it fills
Ket on Postgres and ClickHouse, backs it up to a file, a fake R2 and a fake Hugging Face bucket, destroys every
volume, restores into the same databases, into SQLite with DuckDB and into Postgres with DuckDB, runs the comparison
above, deploys a script on each restored instance and records the recovery times in `.drill/result.json`.

## Maintenance mode

A restore puts its scope into maintenance mode; you can also set it by hand with `maintenance.set` (`scope`
`instance` or `env`, `on`, `reason` shown in the dashboard banner) and read it with `maintenance.get`, or boot a node
with `KET_MAINTENANCE=1` (for restoring into a new instance with the server up).

- **Instance**: the public listener answers `503` with the error code `maintenance` and `Retry-After` on every path
  except sign-in, `GET /api/v1/instance`, restore uploads and the Ops that manage the restore and maintenance for
  instance admins. Durable jobs pause, except the `backups` queue. The admin port is unaffected. SDKs retry and
  queue offline as on any 503.
- **Env**: requests with that env's keys (ingest, flags, computed, AI, OTLP, env-scoped Ops) answer 503; the env's jobs
  wait; other envs run normally.

A restore leaves maintenance when it finishes unless `keep_maintenance` was set.

## Errors

| Code | Status | Meaning |
|---|---|---|
| `backup_format_too_new` | 422 | the file was written with a newer backup format than this Ket reads: upgrade Ket |
| `backup_format_unknown` | 422 | format version 0, a development-build version, or a header flag this Ket does not know |
| `backup_critical_unknown` | 422 | the header lists a `critical` field this Ket does not understand |
| `backup_schema_too_new` | 422 | the backup's app-DB or analytics schema is newer than this Ket's: upgrade Ket |
| `backup_key_failed` | 422 | no recipient opened the data key (wrong passphrase, missing keyring key or KMS access) |
| `backup_hash_mismatch` | 422 | the header MAC (or the `auth: none` header checksum), `processedHash`, `rawHash`, an entry, a chunk tag or the manifest does not match: the file is damaged or was changed |
| `restore_mismatch` | 422 | the restored rows do not match the backup's manifest (CLI exit 3); nothing was rolled back |
| `maintenance` | 503 | the instance or env is in maintenance mode; retry after `Retry-After` seconds |

## Permissions

The `backups` resource: `read` (plans, backups, headers, restores, maintenance state), `write` (plans, runs, verify),
`delete`, `admin` (restores, maintenance). Download and upload also need `data:export`; anything at instance scope also
needs instance admin. Scripts reach these Ops only with an explicit capability, and request-path hooks never can.

## Provider tools next to Ket backups

Ket backups are full snapshots on a schedule. For continuous protection keep a provider tool too: managed Postgres
point-in-time recovery, pgBackRest or WAL-G for your own Postgres, Litestream for a SQLite file, ClickHouse's own
`BACKUP … TO S3`. Ket's backup is the portable copy that restores into any backend kind and any new install. Also keep
`KET_ENCRYPTION_KEYS` (or KMS access) and your `.env` with the backup set: see [Operating Ket](operations.md).
