# 13 — Backups with sources and restore, and request analysis

Status: v1 plan · 2026-11-30. Owner ruling R-31 (10-decisions Part 2). Roadmap track **I** (09, #250–#261; #262 later). This file is binding for Ket-made backups (contents, the container format, destinations, schedules, restore, maintenance mode, the `ket backup` commands) and for request analysis (request ids, span recording, the keep/drop decision, trace storage and the Requests views). Where it disagrees with 01 §9.4 / §10.3, 04 §2.3, 08 §3.4 / §7 or 11 §9.1, this file wins.

External facts were checked on 2026-11-30 against the vendors' docs, linked inline.

## 1. Goals and non-goals

Goals

- **G1 Backups as one Ket feature.** The owner configures backup plans (what, where, when, how long to keep, compressed and/or encrypted); Ket writes self-describing backup files to S3-compatible stores, Cloudflare R2, Hugging Face Storage Buckets, or hands them out as a download. Every action is an Op (dashboard, REST, MCP, scripts, R-3).
- **G2 A fixed plaintext header.** Every backup starts with an unencrypted, uncompressed header carrying the backup format version at a fixed offset, the processed hash, the raw hash, the compression settings `{compressed, compLevel, compAlgo}` and the encrypted flag (owner wording), readable without any key.
- **G3 Restore that works on a dead instance.** Into the same or a new instance, any app-DB kind and any analytics kind, validated, dry-runnable, resumable, by scope, from the dashboard, the API, the `ket` CLI and `ket-setup`.
- **G4 Every request has an id** returned on the response, in logs and in errors.
- **G5 Request traces on demand.** Per environment the owner sets whether traces are stored, the percentage kept, a KEX expression a request must match, and the TTL; kept requests show in a "last requests" list and open as a flamegraph of the request's timings in depth, including the work done after the client got its answer.

Non-goals

- No incremental or differential backups in v1: every run is a full backup of its scope (§3.4); chains are later (#262).
- No restore under new ids (cloning an env into another env): ids are stored in every analytics row and object key; restore keeps ids (§8.3).
- No continuous point-in-time recovery: the provider tools of 08 §7 (PITR, Litestream, WAL archiving) stay documented next to Ket backups.
- No head-sampled tracing replacement for #125: Ket's own OpenTelemetry SDK export stays as it is; request analysis is a separate, tail-sampled recorder (§13.1).
- No benchmarks run by agents (owner rule): overhead budgets here are design targets with harnesses built but not run.

## 2. What exists today

| Piece | Where | Used for |
|---|---|---|
| `x-request-id` in/out (client value or a random 20-char id), on the actor, in problem+json `request_id` | `KetWeb.RequestId` (edge router, Ops router, MCP) | becomes the request id carrier (§12) |
| `ket-request-id: air_…` on the AI listener | `KetWeb.AI` | kept; shares the 128-bit value with `req_` (§12.1) |
| `route_trace` `{stage, decision, us}` per AI request | `Ket.AI.Router`, `ai_requests.route_trace` | its stages become spans (§15) |
| Bridge spans `{op, start_offset_us, dur_us, status}` returned by the workerd shim | 03 §14.2 | script child spans (§15) |
| OpenTelemetry SDK, `opentelemetry_phoenix`/`_bandit`/`_ecto`/`_oban` | `mix.exs`, #125 | Ket's own telemetry, unchanged |
| KEX compiler with custom variable schemas (`vars:`), KIR evaluator | `Ket.Flags.Expr`, `Ket.Flags.KIR.Eval` (05 §3, used by 04 §3.6 and §7.2) | the trace expression (§16.3) |
| Envelope encryption (keyring `KET_ENCRYPTION_KEYS` or `KET_KMS_URI`) | `Ket.Vault` | wrapping backup data keys (§5.7) |
| STREAM AES-256-GCM object sealing (`KENC`, 64 KiB chunks, counter + last-flag nonce) | `Ket.Storage.Encrypted` | the same construction for backup bodies (§5.7) |
| Argon2id | `argon2_elixir` (dependency) | passphrase key derivation (§5.7) |
| zstd and zlib | OTP 29 `:zstd` (stdlib since OTP 28) and `:zlib` | compression, no new dependency (§5.6) |
| SigV4 signing for S3-compatible stores (empty bodies) | `Ket.Pipelines.Sign` | extended to streaming multipart (§6.2) |
| Presigned download `GET /api/v1/objects/<token>` and upload `PUT /api/v1/uploads/<token>` | `KetWeb.Objects`, `KetWeb.Uploads` | "download file" and restore uploads (§6.6) |
| Analytics write freeze, `ket migrate` engines (keyset batches, logical types, checkpoints, verify) | #200, #201, 11 §10 | backup readers and restore writers (§3, §8) |
| Integrations (vault credentials, `test`, health, org/project/env installs) and ops alert rules with `backup.failed` | #230, #232, 12 §2, §4 | backup destinations and alerts (§6, §7) |
| `otel_spans` on ClickHouse, DuckDB and Doris with per-row `retention_days` | #235, 12 §6.2 | span storage for kept requests (§17) |

---

# Part A — Backups

## 3. Scopes and contents

### 3.1 Scopes

A backup has one scope: `instance` (everything), `org`, `project` or `env`. A narrower scope is a filter over the same sources. Restore may also narrow: an instance backup can restore one env (§8.3).

### 3.2 What a backup contains

| Source | Instance | Org / project / env | How it is read |
|---|---|---|---|
| App DB (libSQL/SQLite or Postgres): every table | all rows | rows of the scope, by the table's scope column (§3.3) | the #201 `ket migrate` reader (keyset batches, logical types: UUID binary, BLOB, JSON text, timestamps µs) inside one snapshot (§4) |
| Secrets vault: `secrets`, `env_data_keys`, `integrations.credentials_enc`, connector credentials, `backup_plans.passphrase_enc` | yes | of the scope | as app-DB rows: still wrapped by the keyring/KMS, never unwrapped by the backup |
| Analytics (ClickHouse, DuckDB or Doris): every Ket table | all rows (`logical`) or a native snapshot (`native`, §3.5) | rows `WHERE env_id IN (envs of the scope)` | the #200 reader through `Ket.Analytics` (base tables; aggregating tables as finalized values, §3.5) |
| Git repositories (03 §21) | all | the scope's projects | `git_*` app-DB tables plus their `git-objects/<project_id>/…` storage objects |
| Object storage (crash dumps, attachments, debug artifacts and symbol files, feedback media, exports, AI bodies, script bundles and source archives, script deps cache) | all keys | keys under the scope's `<org>/<project>/<env>/` prefixes plus content-addressed objects referenced by the scope's rows (`script-bundles/<sha256>`, `git-objects/…`) | `Ket.Storage.get/2` streamed; sealed (`KENC`) objects are copied as stored |
| Config | redacted `Ket.Config` dump (names and non-secret values, `GET /_admin/config` shape), instance settings rows | the scope's settings rows (already in the app DB) | restore never applies env vars; it prints the differences |
| Keyring (`KET_ENCRYPTION_KEYS`) | only with `include_keyring` (§5.9) | same | from boot config, inside the encrypted payload only |
| Not included | the ingest WAL (transient, 08 §7), the backup catalog of other runs, node heartbeats, Oban jobs other than `available`/`scheduled`/`retryable`, caches, `ket_migrate_runs` | | |

`include` on a plan selects sources: `app_db` (always on: everything else refers to it), `analytics` (`logical` default, `native`, `skip`), `objects` (default on), `request_traces` (default off: they are short-lived diagnostics), `keyring` (default off).

### 3.3 Table registry

`Ket.Backups.Tables` classifies every app-DB table: `instance` (instance settings, roles catalog), `org` (`org_id`), `project` (`project_id`), `env` (`env_id`), `via` (scope reached through a parent key, e.g. `script_versions` → `scripts.project_id`) or `excluded` (with a reason). A test lists the tables of the migration set and fails on any table without a class, so a new table is never silently missing from scoped backups (the same pattern as the DSR store registry, 06 §5). Analytics tables are scoped by `env_id`; instance-level analytics tables (none today) would need a class too.

### 3.4 Full only (v1)

Every run is a full, self-contained backup of its scope. Incremental chains (a base plus deltas) would need change tracking in every app-DB table and in analytics mutations (DSR erase, squash), and a restore that walks chains; they are later (#262). Retention therefore deletes single files, never chain members (§7.3).

### 3.5 Analytics modes

- **`logical`** (default, every scope, every backend): base tables as row batches; aggregating tables (rollups, `users`, `group_activity`, `flag_exposures` …) as finalized values in the 11 §10.4 reseed form. A restore rebuilds rollup buckets from the restored base rows and reseeds the rest, exactly like a cross-kind `ket migrate`, so a ClickHouse backup restores into DuckDB or Doris and back.
- **`native`** (instance scope only, ClickHouse and Doris): the backend's own snapshot goes to the same destination next to the `.ketbak` file: ClickHouse `BACKUP DATABASE ket TO S3('<url>/<bkp_id>.native/', …)` with the destination's credentials, Doris `BACKUP SNAPSHOT` into a `REPOSITORY` created on the destination. The `.ketbak` file records the location, backend and version in its manifest; the native part is **not** encrypted or hashed by Ket (the header says so in `contents.analytics`). It restores only into the same backend kind. Use it when a logical export of terabytes is too slow; HF Storage Buckets are not offered for `native` until ClickHouse's and Doris's S3 clients are checked against the HF gateway's quirks (§6.5).
- DuckDB has no `native` mode: its `logical` export is fast enough on one node, and the old file copy (11 §7.2) stays as the Janitor job's local snapshot.
- **`skip`**: app DB, git and objects only.

## 4. Consistency

A backup is a snapshot at one cut time `T_cut`:

1. One backup per instance at a time (Oban `unique` on the queue `backups`; a second request waits or is refused with `conflict`). Object garbage collection and retention deletes pause for the run (`Ket.Storage` GC flag), so every object referenced at `T_cut` is still there when copied.
2. **App DB snapshot.** Postgres: `BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY` and `pg_export_snapshot()`, so the parallel table readers share one snapshot. SQLite/libSQL file: `VACUUM INTO '<staging>/app-<bkp_id>.db'`, then the reader opens that copy (needs free staging space ≥ the DB size; checked first). Turso remote: one read transaction over the session **[verify that a long Hrana read transaction keeps snapshot isolation]**; if the transaction is cut, the run retries once and then marks `consistency: "fuzzy"`.
3. **Analytics.** `analytics.freeze` (#200) right after the app-DB snapshot opens; `T_cut` is that moment. The WAL keeps accepting, so ingest is unaffected. The freeze holds until the analytics section is written, or until the WAL reaches 50 % of `KET_WAL_MAX_BYTES`: then Ket unfreezes, keeps reading, and marks `consistency: "fuzzy"` (rows newer than `T_cut` may be included; restore tolerates it the way 08 §7 already tolerates app-DB/analytics skew).
4. **Objects** are immutable once written (id- or content-addressed keys), so copying them after `T_cut` is consistent. An object referenced at `T_cut` but missing is listed as `missing` in the manifest and the run ends `ok_with_warnings`.
5. The manifest records `T_cut`, `consistency` (`strict` | `fuzzy`) and why.

As built (Milestone I, #251): `Ket.Backups.Run` (job `Ket.Backups.Jobs.Create`, queue `backups` with one slot, `max_attempts: 1`) with the sources `Ket.Backups.Sources.{AppDB, Analytics, Objects}`, the registry `Ket.Backups.Tables` and the sampled checksum `Ket.Backups.Sample`. Decisions the plan left open: the analytics freeze is taken just **before** the app-DB snapshot (the snapshot is at or after every analytics write it misses, so no analytics row is newer than the app DB it refers to), `cutAt` is the moment the snapshot opens; the Postgres snapshot transaction is read-only, so the run lifts the freeze from another process; the SQLite copy is opened as a dynamic repo of the live repo's module, so every read of it restores the run's own repo (catalog, freeze and GC writes go to the live DB). App-DB rows are stored as the source adapter returns them (the #201 logical values: SQLite BLOBs as `{:blob, bin}`, Postgrex terms) with each column's #201 class in ENTRY_BEGIN `columns`, plus `key` and `schemaVersion`; `oban_jobs` only `available`/`scheduled`/`retryable`. Scope rule: a row is in a scoped backup when its `env_id` is an env of the scope, its `project_id` a project of it or its `org_id` the org, by the columns the table has, so a project-level row is not in an env backup; `secret_values` with `env_id` NULL follow their secret (org-level secret values are in org backups); `members` follow `memberships`. The object GC hold is a row of `storage_gc_holds` (deletes go to `storage_deferred_deletes`; release runs them, keeping a key written again after its deferral); a node reads the hold at most every 2 s (`Ket.Storage.GC`), so another node may still delete for up to 2 s after the hold, and such an object is listed `missing`. ENTRY_END and the manifest entries carry `sample` (`{n, total, sha256}` over the ETF of the rows at the quantile positions; `total` is the row count the positions came from, which a fuzzy read's `rows` may exceed). A run refreshes its GC hold every minute (heartbeat; a hold not refreshed for 15 min no longer counts) and `Ket.Backups.reap/0` (every 5 min, job `Ket.Backups.Jobs.Reap`, and before each `backups.create`) fails a `running` row with no queued job, no fresh hold and older than 5 min, lifts a stored freeze of such a backup and releases its hold (running the deferred deletes); a partial unique index keeps one `running` row. The 50 % WAL guard also covers the app-DB and object sections read under the freeze; a `native` snapshot lifts the freeze as soon as it returns. `native` needs an S3-compatible destination (#252) and is refused before; `request_traces` is only recorded in the header until #258. Destinations now: the node's staging directory (`KET_BACKUP_STAGING_DIR`, default `<KET_DATA_DIR>/backups`) or a local absolute directory (instance admin). Ops `backups.create`, `backups.list`, `backups.get` are org-level (instance backups are catalogued under the owner's org); a passphrase reaches the job wrapped by the keyring (`passphrase_enc`), so an API passphrase backup needs a keyring or KMS. Not built here: the `risk: high` mark for `encryption: none` (with #252's plan Ops).

## 5. Container format (`.ketbak`, format version 1)

### 5.1 Byte layout

```text
offset  size  field
0       8     magic                 89 4B 42 4B 0D 0A 1A 0A   ("\x89KBK\r\n\x1a\n": catches 7-bit and line-ending damage)
8       2     format_version        u16 big-endian; 1 for this spec (owner-required field, fixed offset, §5.3)
10      2     flags                 u16 big-endian; 0 in version 1 (a set bit a reader does not know = refuse)
12      4     region_size           u32 big-endian; size of the plaintext header region, 65 536 in version 1; the body starts here
16      4     header_len            u32 big-endian; n = length of the header JSON, ≤ region_size − 52
20      32    header_mac            HMAC-SHA256 over bytes 0..19 ‖ header JSON (§5.8); 32 zero bytes when unauthenticated
52      n     header JSON           UTF-8, canonical (RFC 8785 JCS: sorted keys, no whitespace)
52+n    …     zero padding up to region_size
region_size … body                  the processed bytes: payload → compression → encryption (§5.4–§5.7)
```

Bytes 0–19 and the presence of `ketVersion` in the header JSON are frozen for every future format version (§5.3), so any Ket can identify any backup and say which Ket wrote it. The file name is `<bkp_id>.ketbak`; the media type is `application/vnd.ket.backup`.

### 5.2 Header JSON

The owner's fields keep the owner's names; the rest follow them in camelCase so the header reads as one object.

```json
{
  "formatVersion": 1,
  "processedHash": "sha256:9f2c…",
  "rawHash": "sha256:41ab…",
  "compression": { "compressed": true, "compLevel": 3, "compAlgo": "zstd" },
  "encrypted": true,
  "critical": [],
  "backupId": "bkp_01jf3…",
  "ketVersion": "1.4.0",
  "createdAt": "2026-11-30T02:00:00.000Z",
  "finishedAt": "2026-11-30T02:41:07.312Z",
  "cutAt": "2026-11-30T02:00:01.204Z",
  "consistency": "strict",
  "scope": { "kind": "env", "orgId": "org_…", "projectId": "prj_…", "envId": "env_…" },
  "schema": { "appDbKind": "postgres", "appDb": "20261130120000", "analyticsKind": "clickhouse", "analytics": 34 },
  "contents": {
    "appDb": { "tables": 141, "rows": 2840113 },
    "analytics": { "mode": "logical", "tables": 41, "rows": 913004512 },
    "git": { "repos": 3, "objects": 18233 },
    "objects": { "count": 51022, "bytes": 18237721344, "missing": 0 },
    "keyring": false,
    "requestTraces": false
  },
  "rawSize": 96112933120,
  "processedSize": 21874402304,
  "manifestHash": "sha256:77d0…",
  "auth": "dek",
  "encryption": {
    "cipher": "aes-256-gcm-stream",
    "chunkSize": 1048576,
    "noncePrefix": "b64:Zm9vYmFy",
    "recipients": [
      { "type": "keyring", "kid": "k2", "wrappedKey": "b64:…" },
      { "type": "passphrase", "kdf": { "alg": "argon2id", "m": 65536, "t": 3, "p": 4, "salt": "b64:…" }, "wrappedKey": "b64:…" }
    ]
  }
}
```

- `processedHash`: SHA-256 of the body as stored (after compression and encryption). Anyone can check it without a key.
- `rawHash`: SHA-256 of the raw payload (the frame stream of §5.4, before compression and encryption). Checking it needs the key when `encrypted`.
- `compression`: `compressed` false ⇒ `compAlgo` `"none"` and `compLevel` 0. Neither compressed nor encrypted ⇒ `processedHash == rawHash`.
- `encrypted` false ⇒ no `encryption` object.
- `critical`: names of fields a reader must understand to read this file (§5.3); empty in version 1.
- Hash strings are `<alg>:<lowercase hex>`; v1 uses only `sha256`.

### 5.3 Versioning rules (owner addition)

- **Where.** `format_version` is the u16 at offset 8, right after the 8-byte magic. A reader reads exactly 10 bytes, checks the magic, then decides on the version before it parses anything else (no JSON, no key derivation, no body).
- **What bumps it.** Any change an older reader would misread: byte layout, frame types, hash algorithm, cipher or nonce scheme, compression framing, the meaning of a field. Versions are contiguous integers starting at 1; 0 is invalid. Adding an optional JSON field does not bump the version: readers ignore unknown fields, unless the writer lists the field in `critical`, which makes readers that do not know it refuse (`backup_critical_unknown`), the JWT `crit` rule.
- **Older version.** Every Ket release reads every format version ever released: readers are never removed, and `server/test/fixtures/backup/v<N>/` keeps a fixture per version and per compression × encryption combination that every release must open. The data inside then goes through the schema rules of §8.4.
- **Newer version.** Refused with `backup_format_too_new` before parsing: "written with backup format N; this Ket reads up to M; upgrade Ket". Because bytes 0–19 and `ketVersion` are frozen, the message also names the Ket version that wrote it when the JSON parses.
- **Unknown version.** 0, a version above the newest released one that is also in the reserved range `0x8000–0xFFFF` (development builds write there, never releases), or a non-zero `flags` bit this reader does not know: refused with `backup_format_unknown`. `--allow-dev-format` (CLI only) opens reserved-range files from the same build.
- **Writers** always write the newest version their release knows; there is no switch to write an older one. A backup made by a newer Ket is restored with that Ket (or a newer one).

### 5.4 Payload (raw bytes)

The raw payload is a stream of frames `type:u8, len:u32 BE, data[len]`:

| Type | Name | Data |
|---|---|---|
| `0x01` | `ENTRY_BEGIN` | JSON `{path, source, table?, columns?: [{name, type}], scope, schemaVersion, codec}`; `path` is `app_db/<table>`, `analytics/<table>`, `objects/<storage key>`, `config/instance.json`, `keyring/keyring.json` |
| `0x02` | `DATA` | ≤ 1 MiB: for tables one batch encoded as Erlang External Term Format `{:rows, [[v…]…]}` of logical values (decoded with `binary_to_term(bin, [:safe])`); for objects and files the raw bytes |
| `0x03` | `ENTRY_END` | JSON `{rows?, bytes, sha256, sample?}`; `sample` = the #200/#201 checksum of 1 000 keys at fixed quantiles |
| `0x04` | `MANIFEST` | JSON: every entry's path, counts, hashes, the scope's env list, `T_cut`, warnings, analytics `native` locations; the last frame before `END`; its SHA-256 is `manifestHash` |
| `0x00` | `END` | empty; anything after it is an error |

Order: app-DB tables in foreign-key order, analytics base tables, analytics aggregating tables, objects, config, keyring, manifest. A reader streams it start to end; partial restore skips entries by reading past them (the body cannot be seeked when compressed or encrypted). The byte-level spec, including the ETF subset used, goes to `docs/reference/backup-format.md` so the format can be read without Ket.

### 5.5 Hashes

SHA-256 (`:crypto` streaming, hardware SHA extensions on x86-64 and arm64) for both hashes, the per-entry hashes and the manifest hash. One pass computes everything: the producer feeds the raw hash and each entry hash, the compressor and encryptor run on the same stream, and the sink feeds the processed hash. Neither hash needs the data in memory or on disk twice.

### 5.6 Compression

| `compAlgo` | `compLevel` | Implementation |
|---|---|---|
| `zstd` (default) | 1–19, default 3 (ultra levels 20–22 refused: their window needs too much memory to restore safely) | OTP `:zstd` streaming context, content checksum on, frames of ≤ 1 MiB input |
| `gzip` | 1–9, default 6 | `:zlib` deflate with gzip wrapper |
| `none` | 0 | — |

Compression runs before encryption (ciphertext does not compress).

### 5.7 Encryption and keys

- **Cipher.** AES-256-GCM in the STREAM construction already used by `Ket.Storage.Encrypted`: plaintext chunks of `chunkSize` (1 MiB; the last one shorter), nonce = 7-byte random `noncePrefix` ‖ chunk counter u32 BE ‖ last flag (`0x00`/`0x01`), 16-byte tag per chunk. Dropping, reordering, truncating or extending chunks fails a tag. AAD per chunk = `"KBK1" ‖ backupId (16 bytes) ‖ noncePrefix`.
- **Keys.** A random 32-byte data key (DEK) per backup. Content key = HKDF-SHA256(DEK, info `"ket-backup v1 content"`), header MAC key = HKDF-SHA256(DEK, info `"ket-backup v1 header"`). The DEK is wrapped once per recipient:
  - `keyring`: `Ket.Vault.encrypt(DEK, aad: "ket-backup-dek:" <> backupId)`, so the active keyring key or the KMS key (`KET_KMS_URI`) wraps it, and any listed keyring kid unwraps it. Default for scheduled plans when a vault backend exists: nothing to remember, and the same keys the restored vault rows need anyway.
  - `passphrase`: KEK = Argon2id(passphrase, 16-byte salt, m = 64 MiB, t = 3, p = 4, the RFC 9106 second recommended setting), wrapped with AES-256-GCM (12-byte IV, AAD `"ket-backup-dek:" <> backupId`). Readers refuse parameters above m = 2 GiB or t = 10 (a crafted header cannot make a restore allocate unbounded memory). Scheduled passphrase plans store the passphrase in the vault (`backup_plans.passphrase_enc`); the dashboard shows it once at creation and asks the owner to confirm they saved it elsewhere.
  - `keyring+passphrase`: both recipients; either opens the file. Recommended for off-site copies.
- **Why not age.** age (X25519/scrypt recipients, ChaCha20-Poly1305 STREAM) fits the shape, but no maintained Elixir implementation exists and a NIF or a sidecar would be new code for what `Ket.Vault` + `Ket.Storage.Encrypted` already do.
- **Unencrypted backups** are allowed (`encrypted: false`); the dashboard marks such plans and destinations with a warning, and `download` of an unencrypted instance backup needs `data:export` (§10).

### 5.8 Header integrity

The header is plaintext so that it can be read without a key; it is authenticated so that it cannot be changed unnoticed:

- `auth: "dek"` (encrypted backups): `header_mac` = HMAC-SHA256(header MAC key, bytes 0..19 ‖ header JSON). It is checked right after the DEK is unwrapped and before the body is read. Changing any field (the hashes, the compression settings, the recipients, the scope) fails the MAC; the recipients are covered too, so swapping in another wrapped key fails.
- `auth: "keyring:<kid>"` (unencrypted backups on an instance with a keyring): the MAC key is HKDF-SHA256(keyring key `kid`, info `"ket-backup v1 header"`); any instance holding that keyring key can check it.
- `auth: "none"`: no keyring and no encryption; `header_mac` is zero. The hashes still detect corruption, not deliberate tampering; the dashboard and `ket backup verify` say "header not authenticated".
- Reading the header to list or inspect needs no key; trusting it for a restore does.

### 5.9 Lost keys

- Keyring recipient only, keyring lost: the backup cannot be opened, and neither could the vault rows inside it. No recovery exists.
- Passphrase lost: the passphrase recipient is useless; with `keyring+passphrase` the keyring still opens it.
- KMS key deleted or access revoked: same as a lost keyring.
- `include_keyring: true` puts the keyring (`KET_ENCRYPTION_KEYS` entries) inside the encrypted payload so that a restore on a machine without the keys still unwraps the vault. It requires a `passphrase` recipient and refuses `keyring`-only (the keyring would protect itself). The plan page and `ket backup create` warn that whoever has the file and the passphrase has every secret.
- Crypto-shredded environments (06 §5.8, destroyed `env_data_keys`) stay shredded: their sealed objects are copied sealed and their key rows are copied in the `destroyed` state.

### 5.10 Writing order

The header holds values known only at the end (`processedHash`, `rawHash`, sizes, `finishedAt`, `header_mac`), so the writer reserves the header region (`region_size` zero bytes), streams the body, then writes the region:

- Local files and the download staging file: `:file.pwrite/3` at offset 0.
- Multipart uploads (§6.2): part 1 = header region + the first `part_size − region_size` body bytes, kept in a staging file and uploaded last (S3 accepts parts in any order). All parts but the last have the same size, which R2 requires.
- No destination ever receives a file without its final header: an interrupted run leaves an aborted multipart upload (cleaned by the run and by the store's own expiry) or a `.partial` staging file.

As built (Milestone I, #250): `Ket.Backups` (`Format`, `Frames`, `Codec`, `Crypto`); byte-level reference `docs/reference/backup-format.md`. Decisions the plan left open: `auth: "none"` puts an unkeyed SHA-256 of bytes 0..19 ‖ header JSON into `header_mac` instead of zeros, so a bit flip in an unauthenticated header is still detected (not tampering); the zero padding is checked; `wrappedKey` of a passphrase recipient is IV ‖ ciphertext ‖ tag; Argon2id `m` must be a power of two KiB (argon2_elixir takes log2) and `p` ≤ 64; `chunkSize` up to 16 MiB is accepted; frame caps are 1 MiB for ENTRY_BEGIN/ENTRY_END/DATA and 64 MiB for MANIFEST; ENTRY_BEGIN carries `codec` `etf` (row batches) or `raw`; the body is one zstd frame or one gzip member; an unencrypted file written on an instance with a keyring gets `auth: keyring:<active kid>`. A deep read whose `keyring:<kid>` is not configured succeeds with `auth: unverified` (restore decides); an encrypted file needs a key. `ket backup inspect|verify` read local files and `file://` URLs (remote URLs with #252). Error codes `backup_format_too_new`, `backup_format_unknown`, `backup_critical_unknown`, `backup_schema_too_new`, `backup_key_failed`, `backup_hash_mismatch` (422). Fixtures: 12 compression × encryption files plus an `auth: none` one in `server/test/fixtures/backup/v1/` (passphrase `correct horse battery staple`, test keyring kid `test`; the regenerate switch is in `test/ket/backups/format_test.exs`, for a new version directory only).

## 6. Destinations ("sources")

### 6.1 Decision: integration kinds with a `backup_target` capability

Remote destinations are integrations (12 §2): they need credentials in the vault, a `test` (probe write/read/delete), health and per-scope installs, which the framework already gives. New capability `backup_target` (direction out) and three kinds:

| Kind | Config | Credentials | Notes |
|---|---|---|---|
| `s3` | endpoint (default AWS by region), region, bucket, prefix, path style (auto: on for non-AWS endpoints), storage class (AWS only) | access key id + secret | AWS S3, MinIO, Garage, SeaweedFS, Backblaze B2 S3, GCS interop |
| `r2` | account id, jurisdiction (`default`, `eu`, `fedramp`), bucket, prefix | R2 access key id + secret | endpoint `https://<account_id>[.<jurisdiction>].r2.cloudflarestorage.com`, region `auto` |
| `hf_bucket` | namespace (user or org), bucket, prefix | HF S3 access key (`HFAK…`) + secret | §6.5 |

Instance-scope plans use an org-level install of the owner's org (instance admins only). A dead instance cannot read its vault, so the CLI takes the same destinations as URLs with credentials from env or `KET_SECRETS_DIR` (§9). `KET_EXPORTS_ALLOW_PRIVATE_NETWORK` does not apply: integrations reach private networks by default (OD-29, R-1); loopback and metadata addresses stay refused by `Ket.Egress`.

### 6.2 S3 client (`Ket.ObjectStore.S3`)

One in-house client on Finch and `Ket.Pipelines.Sign` (SigV4 extended to `UNSIGNED-PAYLOAD` bodies over TLS and to query presigning): `CreateMultipartUpload`, `UploadPart`, `CompleteMultipartUpload`, `AbortMultipartUpload`, `PutObject` (≤ 64 MiB files), `GetObject` with `Range`, `HeadObject`, `ListObjectsV2` (delimiter `/` only), `DeleteObject`. Part size starts at 64 MiB (256 MiB for `hf_bucket`, per its docs), grows with the estimated size so a run stays under 9 000 parts, and is fixed for the whole upload (R2: "All parts except the last must be the same size", 5 MiB–5 GiB, ≤ 10 000 parts; [R2 docs](https://developers.cloudflare.com/r2/objects/multipart-objects/)). Up to 4 parts in flight (memory ≤ 4 × part size, staged on disk under `KET_BACKUP_STAGING_DIR`, not in RAM). Retries: 3 with backoff on 5xx/429 (honouring `Retry-After`) per part. No trailing checksums (`aws-chunked` framing is never sent: the HF gateway does not parse it and the other stores do not need it). `Ket.Storage.S3` (01 §7.6, still a shortcut today) adopts this client when it lands.

Object keys: `<prefix>/<scope>/<yyyy>/<mm>/<bkp_id>.ketbak` with `<scope>` = `instance` or the scope's slugs. No user metadata is relied on (HF drops `x-amz-meta-*`): the file describes itself, so listing a destination = `ListObjectsV2` + a ranged GET of the first `region_size` bytes of each file.

### 6.3 `s3` and 6.4 `r2`

Standard behaviour. `integrations.test` writes `_ket_probe/<random>`, reads it back, deletes it, and checks that a multipart upload of two 5 MiB parts completes and aborts cleanly. R2 and AWS lifecycle rules for aborting stale multipart uploads are recommended in the docs (R2 aborts after 7 days by default).

### 6.5 Hugging Face Storage Buckets (verified 2026-11-30)

What HF offers today: **Storage Buckets**, a Hub repo type for mutable, non-versioned S3-like object storage on the Xet backend, private or public, at `hf://buckets/<namespace>/<bucket>` ([docs](https://huggingface.co/docs/hub/en/storage-buckets)), with "Rolling backups" named as a use case: deleted files free storage, unlike dataset repos whose git history keeps every version. Buckets are reachable through the Hub API and `huggingface_hub` (the native upload path needs the Xet client protocol, `hf_xet`) and through an **S3-compatible gateway** ([docs](https://huggingface.co/docs/hub/storage-buckets-s3)):

- Endpoint `https://<namespace>.s3.hf.co`, region `us-east-1`, **path-style** addressing; the bucket name is the HF bucket name.
- Credentials: an access key id (`HFAK…`) and secret generated from a Hugging Face access token ("Generate S3 credentials" in the token's menu); they inherit the token's read/write scope, and fine-grained tokens can be limited to the bucket. Org buckets can use a service-account token.
- Supported: multipart uploads (256 MiB parts recommended), `ListObjectsV2` only, delimiter `/` only, conditional `If-Match`/`If-None-Match` on `PutObject`. Not supported: user metadata, ACLs, policies, tagging, versioning, lifecycle rules, SSE. Trailing checksums (`aws-chunked`) are not parsed. Incomplete multipart uploads expire after 7 days. Keys must not start/end with `/`, contain `//`, `../` or backslashes.
- `GetObject` usually answers **302 to a CDN URL** (the gateway proxies only clients identifying as `aws-cli`, `botocore` or `aws-sdk-rust`). Ket's client follows the redirect and drops the `Authorization` header on the new host (the CDN URL carries its own signature); it never pretends to be an AWS SDK.

Decision: `hf_bucket` uses the S3 gateway through `Ket.ObjectStore.S3` (no Xet client, no new dependency), with the HF quirks as a client profile (path style, us-east-1, 256 MiB parts, redirect handling, no trailing checksums). The bucket must exist (created by the owner on the Hub, private); `integrations.test` checks write/read/delete and reports a missing bucket clearly. Xet deduplication does not help compressed or encrypted backups; the docs say so (an unencrypted, uncompressed plan dedupes across runs, at the cost of plaintext on HF). Pricing and the free allowance are HF's ([hf.co/storage](https://huggingface.co/storage)).

### 6.6 Download file and upload

- **Download** is a destination: the run writes to `KET_BACKUP_STAGING_DIR` (local, `pwrite` header) and `backups.download` returns a presigned `GET /api/v1/objects/<token>` URL (`KetWeb.Objects`, HMAC token, 1 h expiry, re-issued on demand) that streams the file with `Content-Disposition: attachment; filename="<bkp_id>.ketbak"` and `Content-Length`, supporting `Range` for resumed downloads. The staged file is deleted after `download_ttl_h` (plan setting, default 24 h). `backups.download` also works for remote backups: Ket streams them from the destination through the same URL.
- **Upload for restore**: `backups.upload_url` returns a presigned `PUT /api/v1/uploads/<token>` extended to accept `Content-Range` chunks of ≤ 64 MiB, so a multi-GB file uploads in resumable pieces (the dashboard uploads in chunks with progress). The finished upload is checked (magic, version, `processedHash` streaming) and registered as a `backups` row with `source: upload`.
- **Local** (`file://` path on the node, an operator's mounted volume): allowed for instance admins; same writer as download, no TTL.

## 7. Plans, schedules, retention, verification, health

### 7.1 Model (app DB, adapter-neutral per 01 §5.3)

```sql
CREATE TABLE backup_plans (
  id              uuid PRIMARY KEY,                -- bpl_
  org_id uuid, project_id uuid, env_id uuid,       -- all NULL = instance scope
  scope           text NOT NULL,                   -- instance | org | project | env
  name            text NOT NULL,
  destination     jsonb NOT NULL,                  -- {kind:"integration", integration_id, prefix?} | {kind:"download"} | {kind:"local", path}
  include         jsonb NOT NULL DEFAULT '{}',     -- §3.2: analytics logical|native|skip, objects, request_traces, keyring
  compression     jsonb NOT NULL DEFAULT '{"algo":"zstd","level":3}',
  encryption      text NOT NULL DEFAULT 'keyring', -- none | keyring | passphrase | keyring+passphrase
  passphrase_enc  bytea,                           -- Ket.Vault envelope, only for scheduled passphrase plans
  schedule        text,                            -- 5-field cron in `timezone`; NULL = manual only
  timezone        text NOT NULL DEFAULT 'UTC',
  retention       jsonb NOT NULL DEFAULT '{"keep_last":3,"daily":7,"weekly":4,"monthly":6,"yearly":0}',
  verify          jsonb NOT NULL DEFAULT '{"after_upload":"header","deep_cron":"0 4 * * 0"}',
  download_ttl_h  integer NOT NULL DEFAULT 24,
  enabled         boolean NOT NULL DEFAULT true,
  created_by text NOT NULL, inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6)
);
CREATE TABLE backups (
  id              uuid PRIMARY KEY,                -- bkp_
  plan_id         uuid,                            -- NULL for ad-hoc, upload and CLI backups
  org_id uuid, project_id uuid, env_id uuid, scope text NOT NULL,
  source          text NOT NULL,                   -- schedule | manual | pre_restore | cli | upload | discovered
  status          text NOT NULL,                   -- running | uploading | verifying | ok | ok_with_warnings | failed | cancelled | expired | deleted
  destination     jsonb NOT NULL, location text,   -- object key or file path
  processed_bytes bigint, raw_bytes bigint, processed_sha256 bytea, raw_sha256 bytea,
  header          jsonb,                           -- the parsed header (public fields only, no wrapped keys)
  consistency     text, cut_at timestamp(6),
  verified_at timestamp(6), verify_level text, verify_status text,  -- header | full | deep
  started_at timestamp(6) NOT NULL, finished_at timestamp(6), error text, created_by text NOT NULL
);
CREATE TABLE restore_runs (
  id              uuid PRIMARY KEY,                -- rst_
  backup_id uuid, source jsonb NOT NULL,           -- catalog row, destination URL or upload
  target_scope    jsonb NOT NULL,                  -- {kind, org_id?, project_id?, env_id?}
  mode            text NOT NULL,                   -- dry_run | empty | replace
  status          text NOT NULL,                   -- validating | running | verifying | ok | failed | cancelled
  stats jsonb NOT NULL DEFAULT '{}', report jsonb, -- per-table counts, migrations applied, warnings
  started_at timestamp(6) NOT NULL, finished_at timestamp(6), error text, created_by text NOT NULL
);
```

The catalog is a cache of what destinations hold: `backup_plans.rescan` lists a destination and adds files it does not know as `source: discovered` (after an instance restore, the catalog of the target is rebuilt this way).

### 7.2 Schedules

`Ket.Backups.Jobs.Scheduler` on the in-house per-minute cron (01 §7.5), jobs role, unique per `{plan_id, minute}`. Runs go to the Oban queue `backups` (concurrency 1 per instance, §4). Default plan seeded on first boot, disabled until a destination is chosen: instance scope, logical, zstd 3, keyring encryption, daily 02:00 in the instance timezone.

### 7.3 Retention

Per plan, Grandfather-Father-Son over successful backups of that plan: keep the newest `keep_last`, plus the newest per day for `daily` days, per ISO week for `weekly` weeks, per month for `monthly` months, per year for `yearly` years (a backup may satisfy several). Others become `expired` and are deleted from the destination by `Ket.Backups.Jobs.Prune` after the next successful run (never when the last run failed, so a broken plan does not eat its own history). Failed runs' partial uploads are aborted immediately. `pre_restore` and manual backups are kept until deleted by hand unless the plan says otherwise.

### 7.4 Verification

- **After upload** (`header`, default): `HeadObject` size = expected, ranged GET of the header region equals the bytes written, header MAC checks. `full`: re-download the body and compare `processedHash` (no key needed).
- **Deep** (`deep_cron`, default weekly, the newest backup per plan): stream from the destination, check `processedHash`, decrypt, decompress, check `rawHash`, every entry hash and the manifest, without writing anything (a restore dry run without the target comparison).
- Results land on the `backups` row (`verify_level`, `verify_status`) and as webhook events.

### 7.5 Health and alerts

- Event metrics for ops alert rules (12 §4.2): `backup.failed` (exists), new `backup.verify_failed`; threshold metric `backup.age` (hours since the newest `ok` backup per plan; the seeded "backup stale" rule becomes `backup.age > 26` per enabled scheduled plan). Prometheus: `ket_backup_last_success_timestamp_seconds{plan}`, `ket_backup_duration_seconds`, `ket_backup_bytes{kind="raw|processed"}`, `ket_restore_running`; `KetBackupStale` (08 §8) reads the first.
- Webhook events (08 §3.3): `backup.succeeded`, `backup.failed`, `backup.verify_failed`, `restore.started`, `restore.finished`, `restore.failed`.
- `/admin/backups` and `ket doctor` keep the 08 §7 warning "backups on the same disk as data" while the only destinations are `local`/`download` on the data volume.

As built (Milestone I, #252): `Ket.ObjectStore.S3` (profiles `:s3`, `:r2`, `:hf`; every request through `Ket.Egress`, test hosts via `config :ket, Ket.ObjectStore, allow_hosts:`) and the kinds `Ket.Integrations.Kinds.BackupTargets.{S3, R2, HFBucket}`; `Ket.Backups.{Plans, Plan, Destination, Lifecycle, Retention, Transfer, URL}` with the jobs `Ket.Backups.Jobs.{Tick, Verify}`. Decisions the plan left open: §7.2's scheduler is the minute job `Ket.Backups.Jobs.Tick` (queue `default`), which moves a plan's `next_run_at`/`next_verify_at` with a compare-and-set before it starts the run, so one node fires it; a missed fire runs once, late. Pruning (§7.3) runs inline after each successful run of the plan (no separate `Jobs.Prune`); GFS buckets are counted in the plan's time zone over days that have a backup (restic's rule), so a stopped plan keeps its history. After-upload verification moves the row `uploading → verifying → ok`; a failed verification keeps the file, sets `verify_status: failed` and emits `backup.verify_failed`. `backup.age` is a threshold metric of `Ket.AlertRules.Metrics` (source `backups`, group `plan`); `backup.failed` and `backup.verify_failed` are event metrics resolved by `backup.succeeded`; the webhook `data.object` names the plan (`name`, or the backup id without a plan) so incidents are per plan. Uploads for restore (`KetWeb.Uploads`) answer 308 with `Range` per chunk, 409 with the state for a chunk that does not start at the bytes received, and 201 `{backup_id}` after the last one; the CLI reads `s3://`, `r2://` and `hf://buckets/` URLs (`Ket.Backups.URL`). `native` analytics needs an `s3`/`r2` install (HF is refused). Ops added: `backup_plans.{list, get, create, update, delete, run_now, rescan}` and `backups.{download, upload_url, verify, delete, inspect}`. Not built: §10's `risk: high` for `encryption: none` (the Op risk levels have no `high`; the create/update Ops are `sensitive`), and the `restore.*` events and `ket_restore_running` (#253).

## 8. Restore

### 8.1 Sources

A catalog row, a destination URL (`s3://…`, `r2://…`, `hf://buckets/…`, `file://…`, §9), or an uploaded file (§6.6).

### 8.2 Validation (always, in this order)

1. Magic, `format_version` (§5.3), `flags`, `region_size`, `header_len` bounds. No key needed.
2. Header JSON parse, `critical`, scope and schema fields present.
3. Key: unwrap the DEK through a recipient (keyring/KMS, or the passphrase given now), then the header MAC. `auth: "none"` asks for explicit confirmation (`--accept-unauthenticated`).
4. Body: `processedHash` while streaming; for encrypted files every chunk tag; `rawHash`, every entry hash and `manifestHash` at the end. With a remote source the default is a **verify pass first** (one full read without writing; `skip_preverify` trades the second read for the risk of a half-applied restore that then fails, which `replace` mode only allows together with a fresh `pre_restore` backup).

### 8.3 Modes and scopes

- **`dry_run`**: everything up to writing: validation, the full stream decoded, per-table counts backup vs target, the schema steps of §8.4 that would run, objects missing in the backup, and the warnings. Writes only the `restore_runs` report.
- **`empty`**: the target has no Ket data (fresh install, any app-DB kind × analytics kind). Instance backups only, or an org/project backup into an instance where those ids do not exist. Schema migrated to the backup's versions, data loaded, schema migrated forward (§8.4).
- **`replace`**: the scope exists in the target and is replaced: Ket first writes a `pre_restore` backup of the target scope (to the plan's destination or staging; skippable only with a typed confirmation), puts the scope in maintenance mode (§8.6), deletes the scope's rows (app DB by the §3.3 registry in reverse FK order, analytics through the DSR-style scoped delete of 11 §4.4 / §7.4, objects under the scope's prefixes), loads, verifies and leaves maintenance. Other scopes are not touched; a test proves other envs stay byte-identical.
- **Partial restore by scope**: any backup restores any scope it contains (instance → one org, project or env).
- **No restore under new ids** (non-goal); restoring an env backup into a different env id is refused.
- **Excluded from replace**: the target's `audit` rows (§8.7), its backup catalog, `backup_plans`, members' sessions; the target's keyring config.

### 8.4 Schema and version rules

| Backup vs this Ket | Format version | App DB / analytics schema |
|---|---|---|
| Same | read | load directly |
| Older | read with that version's reader (§5.3) | `empty`: create the schema at the backup's versions (`ket schema up --to`), load, then `ket schema up` to the latest (the normal migration path, so data migrations run as they would have). `replace`/scoped: allowed when every migration in between is expand-only (the 08 §6 `:contract` marker); missing new columns get their defaults. A `:contract` migration in between ⇒ refused with the path: restore into an empty instance (or a scratch one, then back up and restore the scope) |
| Newer | `backup_format_too_new` | `backup_schema_too_new`: upgrade Ket first |

Cross-kind restores (Postgres backup into SQLite, ClickHouse into DuckDB …) use the `ket migrate` writers and type mapping (11 §10.4); rollups are rebuilt/reseeded (§3.5). `native` analytics sections restore only into the same backend kind, through `RESTORE` / `RESTORE SNAPSHOT`.

### 8.5 Order, checkpoint, verify

App DB (FK order, Oban rows last) → analytics base → analytics aggregating (rebuild/reseed) → objects → config report → caches. Writers reuse `ket_migrate_runs` with `run_id = rst_…`, so a killed restore resumes (`--resume`): the stream is read again from the start and finished tables are skipped. Analytics inserts use tokens `restore:<rst_id>:<table>:<batch>`, so a repeated batch is a no-op. At the end: row counts and sampled checksums per table against the manifest (exit 3 on mismatch, nothing rolled back automatically: the `pre_restore` backup is the undo), then cache invalidation over PubSub (config snapshots, key ETS, flag snapshots, script bundle caches) and a readiness check.

### 8.6 Maintenance mode

- `Ket.Maintenance`: instance or per env, stored in instance/env settings, broadcast over PubSub; `KET_MAINTENANCE=1` starts a node in instance maintenance (for restoring into a new instance with the server up).
- Instance maintenance: the public listener answers `503 maintenance` (problem+json, `Retry-After: 60`) on every path except sign-in, `GET /api/v1/instance`, and the Ops marked `maintenance_ok` (restore status, maintenance get/set, health) for instance admins; the admin port is unaffected; durable jobs pause (Oban queues paused); SDKs retry and queue offline as they do on any 503.
- Env maintenance: requests authenticated with that env's keys (ingest, flags, computed, AI, OTLP, env-scoped Ops) answer 503; the env's jobs snooze; other envs run normally.
- The dashboard shows a banner with who started it and why; ending it is an Op (and automatic when a restore finishes, unless the operator keeps it).

### 8.7 Audit

Audit entries are never deleted by a restore: `replace` keeps the target's audit rows; restored audit rows are inserted where their ids are absent; then `restore.started` / `restore.finished` entries (backup id, header hashes, mode, scope, counts, actor) are appended after the load so the record of the restore survives it. In `empty` mode the restored audit log continues with the restore entries.

### 8.8 Restore drill (#124)

The weekly `backup-drill` CI job (08 §7) uses this path: compose stack with fixtures → `ket backup create --to file` (and to a `Ket.Test.FakeS3` in R2 and HF profiles) → destroy volumes → `ket backup restore --mode empty` into a fresh stack, also cross-kind (Postgres → SQLite, ClickHouse → DuckDB) → the 08 §7 assertions (row counts, event checksums, identical flag evaluations, scripts deploy) and OP6 RTO recorded.

As built (Milestone H, #124): two layers share one comparison, `Ket.Backups.Check` (`ket backup check [--against <report>] [--checksum-max N] [--json]`, exit 3 on a difference): pending migrations, key ids the keyring lacks, rows per app-DB table, rows and an order-independent checksum per analytics table (`Migrate.table_digest/2`: the sum of the rows' SHA-256 in the form `ket migrate` compares rows in, so ClickHouse, DuckDB and Doris agree), every flag evaluated for 50 fixed users at the report's own time, and per live deployment its version, source hash, hooks and whether the stored bundle is intact. The tables a restore itself writes to (`audit_entries`, `instance_settings`, `oban_jobs`, `webhook_deliveries`) may grow. `cityHash64` of 08 §7 was dropped: it exists only in ClickHouse.

- `server/test/ket/backups/drill_test.exs` runs in the normal suite: ClickHouse and the suite's app DB → file, fake R2 and fake HF → DuckDB and SQLite, and proves that a lost event, a changed flag and a missing bundle are noticed.
- `scripts/backup-drill/drill.mjs` is the full drill over the real image: fill (`fixture.exs` through the Ops), stop, report, three backups, then per leg destroy containers and volumes, restore (file → Postgres + ClickHouse, R2 → SQLite + DuckDB, HF → Postgres + DuckDB), compare, start, deploy a new script version. RTO runs from the first command after the loss to a ready Ket and lands in `result.json`; more than 20 % over the last good run (`--baseline`, kept in the Actions cache) is a warning, a difference fails the run. The fake stores are `Ket.Test.FakeS3` run by the Ket image. The orchestration is tested over a faked docker (`scripts/backup-drill/test/`).
- Not run while building it: the compose drill (no images or containers in that round) and OP6's 50 GB fixture (a performance run, R-17).

As built (Milestone I, #253): `Ket.Backups.Restore` (one engine for the Op, queued as `Ket.Backups.Jobs.Restore` on `backups`, and `ket backup restore` in the CLI process) with `Restore.{Schema, Filter, Loader}`, the `restore_runs` table (`rst_…`), `Ket.Maintenance` and the public-listener gate `KetWeb.MaintenanceGate`. Decisions the plan left open: maintenance state is one `instance_settings` row (`_maintenance`, `{instance, envs}`) kept in `:persistent_term` on every node and broadcast over PubSub, so it survives an env row being replaced; instance maintenance pauses this node's Oban queues except `backups` (where the restore runs) and lets restore uploads through; env maintenance is checked from the request's key (Bearer, Basic user, `k`/`api_key`/`sentry_key`) and in `Ket.Ops` for env-scoped Ops (`maintenance_ok` Ops pass). A migration is `:contract` when its file declares `@phase :contract`; an `empty` restore onto a target ahead of the backup rolls the schema back to the backup's version first. A partial restore learns the scope's projects, envs and `via` parent keys in the verify pass (`Filter.learn/3`), since a parent may come after its child in the stream. `replace` keeps the scope's own org/project/env rows (overwritten by the load), audit rows, backup plans and members; restored rows whose key already exists are skipped for audit, members, `oban_jobs` and `instance_settings`, and overwrite the scope's own org/project/env rows. Verification compares counts per table under the scope and up to 100 sampled rows by key; a difference is `restore_mismatch` (422, CLI exit 3). Every app-DB batch commits with its `ket_migrate_runs` row (`run_id = rst_…`), so `resume` with the same id skips the delete and committed batches. Cache invalidation reuses the existing reloads (key cache, flag snapshots, env config, cached insight results). Webhooks `restore.started`, `restore.finished`, `restore.failed`; metric `ket.restore.running`. Error code `maintenance` (503, `details.retry_after` becomes `Retry-After`). `ket backup create|list|restore` work with the server stopped (`KET_BACKUP_TARGET`, `KET_BACKUP_ACCESS_KEY_ID`/`KET_BACKUP_SECRET_ACCESS_KEY`, `KET_BACKUP_PASSPHRASE`); a non-dry-run CLI restore is refused while a node heartbeats (use `restores.create` there). Not built: §10's second-member approval for `replace` in protected envs (`Ket.Op` refuses `approval: true` on an Op with sensitive inputs, the passphrase; `restores.create` is `confirm: :always` + `sensitive`, so agents and MCP get `confirmation_required`), and the `ket-setup restore` wizard (the setup CLI's own item).

## 9. CLI and `ket-setup`

`Ket.CLI` (11 §9) gains:

| Command | What it does |
|---|---|
| `ket backup create [--scope instance\|org:<id>\|project:<id>\|env:<id>] [--to <url>] [--compress zstd:3\|gzip:6\|none] [--encrypt keyring\|passphrase\|keyring+passphrase\|none] [--include …]` | running node: enqueues `backups.create` through `rpc`; stopped instance: runs in-process (no freeze needed, the node heartbeat check of 11 §10.3 decides) |
| `ket backup list --from <url>` | lists a destination by reading headers (no app DB needed) |
| `ket backup inspect <file\|url>` | prints the header; no key |
| `ket backup verify <file\|url> [--deep]` | `processedHash`; `--deep` decrypts and checks `rawHash`, entries and manifest |
| `ket backup restore <file\|url> [--scope …] [--mode dry_run\|empty\|replace] [--resume] [--yes]` | §8; on a stopped instance (dead-instance path) or through `rpc` |

URLs: `s3://<bucket>/<prefix>?endpoint=<url>&region=<r>&path_style=1`, `r2://<account_id>/<bucket>/<prefix>[?jurisdiction=eu]`, `hf://buckets/<namespace>/<bucket>/<prefix>`, `file:///<path>`. Credentials: `KET_BACKUP_ACCESS_KEY_ID` and `KET_BACKUP_SECRET_ACCESS_KEY` (env or `KET_SECRETS_DIR` files), never argv; the passphrase from `KET_BACKUP_PASSPHRASE` or a hidden prompt (`Ket.CLI.Prompt`); `KET_BACKUP_TARGET` is the default `--to`/`--from`. Keyring recipients need `KET_ENCRYPTION_KEYS` (or `KET_KMS_URI`) as at boot. Exit codes: 0 ok, 2 usage/missing input, 3 verification mismatch, 4 key failure, 5 version refused.

`ket-setup restore` (11 §12.2): asks for the source (URL or file), credentials and passphrase, then the install questions (prefilled from a `bill.toml` when given), creates the containers with Ket stopped, runs `docker run --rm <image> backup restore … --mode empty` against the new app DB and analytics containers with the secrets volume mounted, and starts Ket. `--bill <file> --from <url>` runs it unattended (secrets still from the secrets volume or prompts, never the bill).

As built (track I, #254): `packages/setup-cli/src/restore.ts`; decisions in 11 §12 (as-built note #254).

## 10. Ops, permissions, audit

New permission resource `backups` (`read`, `write`, `delete`, `admin`; registered in 01 §4.5). Instance scope always needs `instance:admin` in addition.

| Op | Permission | Notes |
|---|---|---|
| `backup_plans.list`, `backup_plans.get`, `backups.list`, `backups.get`, `backups.inspect`, `restores.list`, `restores.get`, `maintenance.get` | `backups:read` | headers only, never wrapped keys or passphrases |
| `backup_plans.create`, `backup_plans.update`, `backup_plans.run_now`, `backup_plans.rescan`, `backups.create`, `backups.verify` | `backups:write` | `sensitive` (sudo mode); `encryption: none` on a scope with PII tables is `risk: high` |
| `backups.download`, `backups.upload_url` | `backups:write` + `data:export` | hands out all data of the scope |
| `backup_plans.delete`, `backups.delete` | `backups:delete` | `confirm: :always` |
| `restores.create` (incl. `mode: dry_run`), `restores.cancel`, `maintenance.set` | `backups:admin` (+ `instance:admin` for instance scope or `empty` mode) | `confirm: :always`, `risk: irreversible`, `sensitive`; agent and MCP actors always get `confirmation_required` with the URL-mode approval on Ket's origin (07 A5); protected envs need the second-member approval (`apr_`, 01 §4.5) for `replace` |

Every Op is audited (transactional audit, 01 §9.3); restores also write §8.7. Scripts reach these Ops only with an explicit capability, and the request-path hook allowlists refuse them (R-26 rules unchanged).

## 11. Dashboard (follows `apps/web/DESIGN.md`)

- `/admin/backups` (instance): Plans (DataGrid: name, scope, destination chip, schedule in words, last run status/age/size, next run; row menu Run now, Edit, Disable), Runs (status, trigger, size raw → processed with ratio, duration, consistency, verify state; drawer with the header fields, the manifest table and Download), Restore (wizard), Maintenance (state and toggle).
- Org `/:org/settings/backups` and project `/settings/backups` (env column) with the same parts for their scopes.
- Plan editor: scope, destination (integration picker filtered to `backup_target`, Download, Local), contents toggles, compression algorithm + level, encryption (with the passphrase shown once and a "I saved it" checkbox), schedule (cron with a human preview and the next 3 runs), retention (GFS fields with the resulting count of kept files over a year), verification.
- Restore wizard: source (catalog, destination listing, upload with chunk progress) → key (passphrase input when needed) → dry run report (per-table backup vs target counts, schema steps, warnings) → mode and scope → confirm by typing the scope's slug → progress per table, maintenance banner, final report.
- Destinations live with the other integrations (`/:org/settings/integrations`, group "Backups").
- No page descriptions or explanatory filler (owner rule); empty states name the one next action ("Add a destination").

As built (Milestone I, #255): `apps/web/src/components/settings/{backups, backup-plan-editor, restore-wizard}.tsx` on the routes `/admin/backups`, `/:org/settings/backups` and `/:org/:project/:env/settings/backups`, with the helpers in `src/lib/backups.ts` (cron parsing and the next runs in the plan's time zone, the GFS count after a year with #252's rule, the passphrase generator, the chunked upload loop). The parts are tabs (Plans, Runs, Restores, Maintenance; the org page has no Maintenance tab); Restore and "Back up to a file now" / "Upload a backup…" sit in the page header, and a restore run opens a drawer with the report. The run drawer shows the header's `contents` summary in place of the manifest table, since the manifest is inside the (possibly encrypted) body (`backups.inspect` for a deep look stays in the CLI). The project page filters `backups.list` and `restores.list` to its scope on the client. The maintenance banner is on the backup pages only, not app-wide. `ConfirmDialog` gained an `extra` slot (the maintenance reason). The wizard's dry run and the real restore both go through `restores.create` and poll `restores.get`.

---

# Part B — Request analysis

## 12. Request id

### 12.1 Format and headers

- Every request on the public listener gets `req_<base32>` (UUIDv7 via `Ket.ID.generate("req")`) in `KetWeb.PathDispatch`, the first plug, before routing. On the AI listener the existing `air_` id is the same 128-bit value with the `air` prefix, so `air_X` and `req_X` name the same request.
- Response headers on every public response (success, error, 503, streamed):
  - `ket-request-id: req_…` (`air_…` on `/ai/`, unchanged there);
  - `x-request-id`: the client's own value when it sent a valid one (1–128 chars of `A-Za-z0-9._:-`, unchanged rule), else the `req_` id;
  - `traceresponse: 00-<trace-id>-<root-span-id>-<flags>` ([W3C Trace Context Level 2](https://www.w3.org/TR/trace-context-2/)): the trace id of §12.2 and Ket's root span; flag `01` when the request is being recorded (it may still be dropped by §16). `traceparent` is a request header in the spec, so Ket does not echo it on responses.
- CORS on the edge, AI and API listeners exposes `ket-request-id, x-request-id, traceresponse`.
- The `req_` id is the actor's `request_id` (audit), the logger metadata `request_id`, the problem+json `request_id`, the ClickHouse `query_id`/`log_comment`, the workerd invocation's request id, and the id shown in dashboard error toasts with a copy button.

### 12.2 Incoming trace context

- A valid `traceparent` (version `00`) is adopted: its trace id becomes the request's trace id and its parent id the root span's `parent_span_id`; `tracestate` is kept (≤ 512 bytes). Invalid values are ignored (not an error).
- Without one, the trace id is the `req_` UUID's 16 bytes (UUIDv7: time-ordered, random enough for W3C).
- The incoming sampled flag never forces storage (end users are untrusted, R-1); a caller authenticated with a secret, member, `pat` or `sat` key may send `ket-trace: force` to keep its request (§16.4).
- R-40 (21 §6.5): Ket's SDKs send `traceparent` on their own calls, so a kept request trace joins the customer's trace; the listeners allow `traceparent` and `tracestate` in CORS preflights, and `request_traces` records `client_traced` and `client_sampled`.
- Outbound calls (providers, webhooks, connectors, workerd, OTLP export) carry `traceparent` with the request's trace id and the calling span (08 O3, unchanged rule, now pointing at the recorded span).

- **As built (Milestone I, #256).** `KetWeb.RequestId.start/1` runs in `KetWeb.PathDispatch.call/2` right after the client-IP plug, so the three headers are set before any handler (also on 404, 421, 503 and chunked answers); the client's `x-request-id` is still echoed and Ket's id stays in `ket-request-id`. `traceresponse` flags are `01` while the request records (recording off for the node or the env: `00`). A valid `traceparent` must be lowercase, version `00`, with non-zero ids; `tracestate` over 512 bytes is dropped. `ket-trace: force` counts for `sk`, `pat`, `sat` and member sessions (`Ket.Trace.actor/2` notes `auth.kind`); other callers' force is ignored. A 5xx crash before the response started is now answered by the listener with an `internal` problem carrying the id (logged as `request <id> crashed: …`); after the response started the exception goes on as before. ClickHouse: the SQL path's `query_id` (`<req_id>-<hex>`) and `log_comment.request_id` take the actor's request id, which is now the `req_` id. The OTel server span (#125) gets `ket.request_id` when one is current. Outbound `traceparent` pointing at the recorded span is #257.

## 13. Recording (`Ket.Trace`)

### 13.1 Decision: a process-local recorder, not the OpenTelemetry SDK

The Erlang OTel SDK creates spans in shared ETS tables, samples at the head and has no tail decision; recording every request through it would cost too much and still drop the interesting ones. `Ket.Trace` records into the request process's own state and decides at the end. The SDK keeps serving #125 (Ket's own traces, head-sampled); its server span gets the attribute `ket.request_id` so both can be joined.

### 13.2 API (server internal)

- `Ket.Trace.start(meta)` in `PathDispatch`; `Ket.Trace.finish/1` after the decision. The trace lives in the process dictionary of the request process (Bandit runs one process per connection and reuses it for keep-alive requests, so `finish/1` clears it).
- `span(name, attrs \\ [], fun)`, `start_span/2` + `end_span/2` for non-lexical phases, `event(name, attrs)` (span events = logs), `set(attrs)`, `cached()` (marks the current span), `phase(:post_response)` (set once the response is sent), `aggregate(name, n, total_ns, max_ns, attrs)` for hot loops.
- Cross-process: `Ket.Trace.ctx()` gives `{trace_ref, span_id}` to Tasks and to calls that do their own work (shard owner, connector pool, vault cache); the child records with `Ket.Trace.child(ctx, fun)` and its spans come back in the reply or as a `{:ket_spans, ref, spans}` message that `finish/1` collects with a 5 ms cap (late spans are dropped and counted). The workerd shim's per-bridge-call spans (03 §14.2) come back in the invoke response, as today.
- When recording is off for the env (or `KET_TRACES=off`), `span/3` is a process-dictionary read and the function call.

### 13.3 Caps

Per trace: ≤ `max_spans` spans (env setting, default 512, range 64–2048), ≤ 32 attributes and 16 events per span, attribute values ≤ 1 KiB, ≤ 64 KiB total in memory. Over a cap, further spans with the same `(parent, name)` merge into one aggregate span (`ket.aggregate.count`, `ket.aggregate.total_ns`, `ket.aggregate.max_ns`), attributes and events are truncated with `ket.truncated = true`. Known hot loops are aggregates by design (§15.3), not by overflow.

**As built (Milestone I, #256).** `Ket.Trace` is a leaf boundary (no deps) in the request process's dictionary (`:ket_trace`); `start/1` takes `trace_id`, `root_span_id`, `parent_span_id`, `tracestate`, `request_id`, `name`, `max_spans`, `vars` and an `on_env` callback (`Ket.Traces.head/2`) that runs once when the first env is named (`Ket.Trace.actor/2` from `Ket.Keys.authenticate/3` and `Ket.Ops.execute/4`, or `Ket.Trace.env/1`). Over `max_spans` or 64 KiB a span becomes a stack marker that adds to the `(parent, name)` aggregate (at most 64 aggregates, then counted in `dropped`); attribute values are cut at 1 KiB on a UTF-8 boundary. `finish/0` returns the spans (root first) with `span_count`, `error_count` (spans with status error), `dropped`, `late` (children that did not answer within 5 ms; their later messages are dropped by ref) and `truncated`. `recording` is `:record`, `:partial` (root only: errors, first byte and post-response still noted) or `:off`. The §20.2 encoded 256 KiB bound belongs to the store (#258).

## 14. Span model and OTel mapping

| Field | Meaning | OTel |
|---|---|---|
| `span_id` (8 random bytes), `parent_span_id` | tree | same |
| `name` | §15 names, e.g. `ai.route`, `script.invoke` | `name` |
| `kind` | `server` (root), `internal`, `client` (provider HTTP, connector queries, webhooks), `producer` (WAL append, job enqueue) | `SpanKind` |
| `start_ns`, `end_ns` | monotonic offsets from the root's start; the root's wall-clock start converts them on write | `start_time_unix_nano`, `end_time_unix_nano` |
| `status` | `ok` \| `error` + message | `status` |
| `attrs` | semantic-convention names where they exist (`http.request.method`, `http.route`, `http.response.status_code`, `url.path`, `client.address`, `user_agent.original`, `server.address`, `db.system.name`, `db.query.text` (template), `gen_ai.*` as in 12 §6.3) and `ket.*` otherwise | `attributes` |
| `events` | logs and points in time (`first_byte`, `first_token`, `client.first_byte`, `response.end`, script log lines) | span events |
| `ket.cached` | the span's result came from a cache (KEX compiled in the snapshot, vault DEK cache, bundle cache, AI response cache, flag snapshot) | attribute |
| `ket.phase` | `pre_response` \| `post_response`: work after the client got its last byte | attribute |
| `ket.aggregate.*` | aggregated hot-loop spans | attributes |
| `ket.link.kind`, `ket.link.id`, `ket.link.parent`, `ket.link.ids` | the subsystem record this span's work produced or used (§15.5) | attributes, plus an OTel span link when the target has its own span |

Kept traces are ordinary OTel spans: they go to `otel_spans` (§17.1) and, when the env has an `otlp` integration (12 §6.3, #238), out with the other spans of that env.

## 15. Instrumentation map

### 15.1 The owner's example, mapped

The owner's example (an AI request with a script on the path) becomes this tree; names in the first column are the owner's, the second the Ket span name.

| Owner's step | Ket span | Recorded in |
|---|---|---|
| request | root `POST /ai/v1/chat/completions` (`server`) | `KetWeb.PathDispatch` |
| router | `ket.route`: prefix dispatch, role check, sub-router match, CORS | `PathDispatch`, `KetWeb.AI` / `Edge.Router` / `OpsRouter` |
| script (all_requests_hook) | `script <slug> <hook>` per sync hook that runs on the request path. Ket has no hook that runs on every request; the request-path hooks are `http.route`, `events.transform`, `flags.evaluate`, `ai.conversation.newMessage`, `ai.onRequest.initialPickModel`, `ai.onRequest.beforeSend` and the `ai.provider` conversions | `Ket.Scripts.Invoke` |
| getScriptData | `script.resolve`: deployment lookup (ETS bitmap), bundle cache (`ket.cached`) | same |
| RequestScriptVM | `script.isolate`: workerd process pick, inflight slot, isolate load (`ket.script.cold`) | same |
| EvalScript | `script.invoke`: the UDS round trip; children = the shim's bridge-op spans | same + shim |
| GetDBConnection → ExecuteDBquery → ParseResult | bridge op `connectors.query` with `connector.checkout` (pool wait), `connector.query` (`client`, statement template, row count), `connector.decode` | `Ket.Connectors` |
| GetScriptResult → Validate | `script.result` (effects decode), `script.validate` (effects against grants and hook allowlists) | `Ket.Scripts.Invoke` |
| KetHandler | `ai.handle` (or `ingest.batch`, `flags.evaluate_request`, `ops.run <op>`, `mcp.call <tool>`, `git.<service>`, `otlp.receive`) | the handler |
| ValidateAIRequest | `ai.auth`, `ai.parse`, `ai.budgets` (04 §3.2 steps 2–4) | `KetWeb.AI.Proxy` |
| script [checkScripts → Pass] | `ai.hooks.check`: the ETS deployment bitmap; no deployment = a zero-length span with `ket.skipped = true` | `Ket.AI.Router` |
| GetModel [Expression {Parse (CACHED) → GetVariables → Eval}] | `ai.route` with one child per 04 §7.1 stage (the `route_trace` stages become spans); a routing rule's KEX shows `kex.compile` (`ket.cached` from the snapshot), `kex.vars` (shard profile fetch, 5 ms deadline), `kex.eval`; alias resolution, sticky, scoring | `Ket.AI.Router` |
| GetProviderCredentials | `ai.credentials`: vault unwrap (`ket.cached` on `Ket.Vault.Cache` hits) | `Ket.AI.Adapter` |
| AI Provider Request [TLS → TTFB → Body Stream {ForwardTask}] | `ai.upstream` (`client`, one per attempt): `net.connect` (TCP + TLS in one Mint call, `net.reused` when `Ket.AI.Conns` hands out an idle connection), `http.send`, `http.ttfb` (request sent → status line), `ai.stream` (aggregate over chunks: count, bytes, max gap; events `first_byte`, `first_token`) | `Ket.AI.Relay` |
| ForwardStream (first byte \| durable) | `ai.forward`: writes to the client (aggregate; event `client.first_byte`); after a client abort with `drain` (04 §3.6) the rest of the stream continues as `ai.drain` with `ket.phase = post_response` | `Ket.AI.Relay` |
| endStream → endClientRequest | event `response.end` on the root; from here `ket.phase = post_response` (the client is gone, cleanup runs without it) | `Ket.Trace.phase/1` |
| Log | `ai.observe`: `ai_requests` row to the WAL, body spool | `Ket.AI.Observe` |
| KetHandlerCleanup | `ai.cleanup`: connection check-in, counters, conversation cast, response cache write | proxy |
| KetCheckRequestTraceValidity [PercentageEval → 100%] | `trace.decide` with `ket.trace.keep_reason`, `ket.trace.pct`, `ket.trace.expr` result (§16) | `Ket.Trace` |
| Collecting Events | `trace.collect`: late child spans, aggregation, PII masking (§20) | `Ket.Trace` |
| DB Handler | `trace.write`: encode + WAL append (its end time is taken just before the append, so only that last ≤ 5 µs is missing) | `Ket.Trace` |
| EndRequest | root end | `Ket.Trace.finish/1` |

### 15.2 Other request kinds

| Kind | Spans |
|---|---|
| Ingest (`/i/v1`) | `ingest.read` (body), `ingest.decode` (KPK NIF / JSON), `ingest.auth`, `ingest.consent`, `ingest.enrich` (aggregate over events), `ingest.hooks` (sync `events.transform`, the 1 s budget), `ingest.wal_append` (`producer`, group-commit wait as an event) |
| Flags (`/f/v1`, `/ofrep`) | `flags.snapshot` (`ket.cached`), `flags.evaluate` (aggregate per flag over the request's flags), `script flags.evaluate:<key>` when deployed, `flags.server_data` (shard lookups) |
| Computed (`/c/v1`) | `computed.read` / `computed.compute` with the script spans, `shard.call` |
| API Ops (`/api/v1`), MCP | `ops.authz`, `ops.run <op>` with `db.query` spans for the app DB (`client`, statement template; Ecto telemetry → `Ket.Trace` handler while a trace is active), `analytics.query` (backend, query id), `audit.write`, `idempotency.*` |
| Git | `git.auth`, `git.upload_pack` / `git.receive_pack`, `git.apply` (deploy gates) |
| OTLP receiver | `otlp.decode`, `otlp.limits`, `otlp.wal_append` |
| Webhooks in (`/i/v1/hooks`) | `webhooks.verify`, `webhooks.enqueue` |

### 15.3 Hot loops

Per-event, per-flag, per-chunk and per-row work is recorded as one aggregate span per `(parent, name)` from the start: a 10 000-chunk stream is two spans (`ai.stream`, `ai.forward`), a 500-event ingest batch is one `ingest.enrich`.

**As built (Milestone I, #257).** Names as recorded: root → `ket.route` (prefix dispatch and role check in `KetWeb.PathDispatch`; the sub-router match runs in the handler) → the handler. AI (`KetWeb.AI`, `KetWeb.AI.Proxy`, `Ket.AI.Router`, `Ket.AI.Relay`): `ai.auth`, `ai.handle` { `ai.parse`, `ai.route` { `ai.hooks.check` (`ket.skipped` without an AI hook), `ai.route.<stage>` per 04 §7.1 stage (`resolve`, `rules` { `kex.compile` (cached), `kex.vars`, `kex.eval` }, `conversation`, `hook` { `script.resolve`, `script <slug> <hook>` }, `targets`) }, `ai.budgets`, `ai.cache` (exact response cache, `ket.cached` on a hit), per attempt `ai.credentials` (adapter build with the vault unwrap; a DEK cache hit marks it cached) and `ai.upstream` (`client`) { `net.connect` (`net.reused` for a pooled connection), `http.send`, `http.ttfb`, `ai.stream` / `ai.forward` / `ai.drain` aggregates (`ket.bytes` summed; the stream's `total_ns` is the sum of chunk gaps, `max_ns` the longest), `ai.observe` }, `ai.cleanup` }. The post-response phase starts when the stream's last byte is written, a drained client abort, or (whole answers) when `ai.observe` begins after the response started; `ai.observe` of a stream sits inside its attempt's `ai.upstream` (it runs before the handler returns). Scripts (`Ket.Scripts.Dispatch`, `Runtime`): `script.resolve` (deployment pick), `script <slug> <hook>` { `script.isolate`, `script.invoke` { the shim's spans: `bridge <op>` per bridge call and the script's own `utils.trace` spans; log lines as `log` events when `capture.script_logs` }, `script.result`, `script.validate` }; bridge calls record Elixir-side spans (`connector.checkout`, `connector.query` with `db.response.returned_rows`) into the request through a `Ket.Trace.ctx(wait: false)` carried in the bridge context; `:all`-fan-out handlers run in tasks under `Ket.Trace.child/2`. Ingest: `ingest.read` (router), `ingest.auth` (twice: header key, body key), `ingest.decode` (twice: batch header, then `ket.stage = events`), `ingest.consent`, `ingest.enrich`, `ingest.wal_append` (`producer`), `ingest.hooks`, then `ingest.fan_out` post-response. Flags: `flags.snapshot` (cached), `flags.evaluate` (`ket.aggregate.count` = flags evaluated). Computed: `computed.read` per key. Ops (REST, MCP, scripts): `ops.authz`, `ops.run <op>`, `audit.write`; app-DB queries of a recording process are `db.query` client spans from Ecto telemetry (`[:ket, :repo, :pg | :lite, :query]`, attached by `Ket.Traces`; `db.query.text` only with `capture.db_statements`); `Ket.Analytics.query/2` is `analytics.query` (`client`, `ket.query_id`). MCP: `mcp.call <tool>`. Git: `git.auth`, `git.upload_pack` / `git.receive_pack`. Incoming webhooks: `webhooks.enqueue` (signature check and job). Crash envelopes: `crashes.accept`. Outbound `traceparent` (the current span, flag `01` while recorded) goes to providers (`Ket.AI.Relay`, unless the caller set one) and to workerd invocations. The decision variables `ai.*`, `scripts.*` (ids, hooks, count, errors, max_ms), `cache.hits` (`flags_snapshot`, `kex`, `vault`, `ai_response`), `response.client_aborted` and `request.bytes_in` (ingest) are set by the same handlers. Not instrumented here: the OTLP receiver (#235 is not on this base; its `otlp.decode` / `otlp.limits` / `otlp.wal_append` come with it), `git.apply` and `flags.server_data` (inside the Ops and the shard lookups they call), the bundle cache and `shard_profile` cache hits, and `connector.decode` (the drivers decode inside the query call).

### 15.4 Work after the request

`.background` hooks, durable jobs and the hook WAL run later, often on other nodes. They are not children of the request: their spans (script invocation spans, 03 §14.2) carry an OTel **link** to the request's root span, and the request detail lists them as "follow-up work" with their status.

### 15.5 Links to handler records (owner addition, 2026-11-30)

The request trace is about the pipeline and code timing. When a span belongs to a subsystem that keeps its own detailed record or view, the span links to that record instead of copying its domain detail (no prompts, usage or `route_trace` decisions in the AI spans beyond what timing needs; no script console output beyond §20.1; no crash frames).

- **On the span**: `ket.link.kind` (registry key below), `ket.link.id` (the record's Ket id) and, when the route needs it, `ket.link.parent` (the owning record: `scr_` for an invocation, `iss_` for a crash occurrence, `whk_` for a delivery, the flag key for an explain). An aggregate span that touched several records (flag evaluations of one request) carries `ket.link.ids` (≤ 16, `kind:id` strings, then `ket.link.more = n`). A span links to one kind; a request that produced records of several kinds has several linked spans.
- **On the trace header**: `request_traces.links` (≤ 32 `kind:id` strings, §17.1) for the chips in the detail header and the list filter "has link of kind".
- **Registry** (`Ket.Trace.Links`, one map): kind → id prefix, permission, dashboard route template and the reverse-link field. `request_traces.get` resolves every link for the calling actor: it checks `Ket.Authz.can?/3` with the kind's permission on the record's scope and returns `{kind, id, href}` only when allowed; for a viewer without access the link is omitted and the `ket.link.*` attributes are stripped from the span (the id is not shown either). The web app renders the `href` it gets and holds no route table of its own.

| Kind | Id (parent) | Route | Permission | Reverse link from that view |
|---|---|---|---|---|
| `ai_request` | `air_` | `/ai/requests/$requestId` (prompt/response capture, usage, cost, `route_trace`) | `ai:read` | same 128-bit id as `req_`: the AI request detail shows "Request trace" when a kept trace exists |
| `script_invocation` | `inv_` (`scr_`) | `/scripts/$scriptId/invocations?inv=<inv_>` (bridge calls, console logs, its own trace) | `scripts:read` | `script_invocations.request_id` (§17.1) |
| `agent_run` | `agr_` | `/:org/:project/agent/runs/$runId` | `agent:read` | new column `agent_runs.request_id` (the request that started the run) |
| `crash` | `crs_` (`iss_`) | `/issues/$issueId/occurrences/$crashId` | `crashes:read` | occurrence tag `ket.request_id` (script errors, `$script_error`) or its stored trace id (12 §6.2) |
| `webhook_delivery` | `wdl_` (`whk_`) | `/webhooks/$webhookId?delivery=<wdl_>` | `pipelines:read` | new column `webhook_deliveries.request_id` when a request caused the event |
| `flag_explain` | flag key (env) | `/flags/$flagKey?explain=<ctx hash>` (the `flags.explain` view for the evaluated context) | `flags:read` | the explain view opened from a trace shows a back link (`?from=req_…`); evaluations are not stored per request |
| `job` | `job_` | `/jobs?job=<job_>` (the run, attempts, errors) | `jobs:read` | job args carry `request_id` when a request enqueued the job |
| `event_batch` | `req_` (the ingest request) | `/events/explore?request=<req_>`: the explorer reads the batch's event uuids from the kept trace's ingest span (stored there, ≤ 1 000) and filters on them | `events:read` | the event drawer's "Find request" searches kept ingest traces around the event's ingest time for its uuid (one bounded query); events carry no request id column |
| `journey_enrollment` | `enr_` | `/messaging/journeys/$journeyId?enrollment=<enr_>` (when G's journeys exist) | `messaging:read` | `journey_enrollments.request_id` |
| `message_delivery` | `dlv_` | the message delivery view of track G (when it exists) | `messaging:read` | `message_deliveries.request_id` |
| `customer_trace` | 32-hex trace id | `/traces/$traceId` (12 §6.4) | `analytics:read` | the customer trace shows Ket's spans already (§17.1) |

New kinds join the registry with their subsystem; a test fails when a span sets a `ket.link.kind` the registry does not know. R-40 (21 §4.5): `customer_trace` links resolve through the federation layer, so the customer's spans show even when they are stored in an external backend or another Ket; kept traces are exportable on demand (`request_traces.export`, 21 §5.1).

**As built (Milestone I, #257).** The registry is `Ket.Trace.Links` (kind → `prefix`, optional `parent`, `permission`, env-relative `route` with `{id}`/`{parent}`, `reverse`); `Ket.Trace.link/3` and `link_ids/2` raise on a kind it does not know. Routes are env-relative (the web app prefixes the current `/$org/$project/$env`): `agent_run` is `/agent/runs/{id}`, `crash` `/crashes/{id}` (the envelope's event id; the occurrence's issue is not known at ingest), `flag_explain` `/flags/{key}/explain`, `message_delivery` `/messaging/deliveries/{id}`. `Ket.Traces.Links.resolve/4` (actor, the trace's `%{org_id, project_id, env_id}`, header links, spans) returns `%{links: [%{kind, id, parent, href}], spans}` with the denied kinds' links dropped and their `ket.link.*` attributes stripped; it reads `Ket.Trace` spans (`attrs`) and stored rows (`"attributes"`), so #258's `request_traces.get` calls it as it is. `Ket.Trace.finish/0` returns `links` (≤ 32 `kind:id`, the header). Set by their handlers: `ai_request` on `ai.handle` (`KetWeb.AI`), `script_invocation` on each `script <slug> <hook>` span (`Ket.Scripts.Dispatch`, parent `scr_`), `agent_run` in `Ket.Agent.start_run/3`, `crash` on `crashes.accept` (envelope routes), `webhook_delivery` in `Ket.Webhooks.create_delivery` when it runs inside a request (test sends, redeliveries; parent `whk_`), `flag_explain` (`ket.link.ids`) on `flags.evaluate` (`/f/v1`, OFREP), `job` on `webhooks.enqueue` (incoming webhooks) and on the span that called `Ket.Webhooks.enqueue/5` (the Oban job id, no `job_` prefix: Oban ids are integers), `event_batch` on `ingest.wal_append` with `ket.event.uuids` (at most 64 uuids: the recorder's list cap and the 64 KiB trace bound, not the 1 000 above), `customer_trace` on the root when a `traceparent` was adopted. `journey_enrollment` and `message_delivery` are registered and wait for track G's tables. Reverse links: `agent_runs.request_id` and `webhook_deliveries.request_id` (app DB, nullable text; a delivery made by the dispatch job takes the request id from the job's args, which now carry `request_id`); `script_invocations.request_id` already existed as a string column on all three backends and now gets the `req_` id of a request-path invocation (the caller's `:request_id`, else the trace of the process), so no analytics migration was needed.

- **OTel export** (#238): the `ket.link.*` attributes are exported as they are, plus `ket.link.url` (the absolute dashboard URL from `KET_PUBLIC_URL`, for Tempo/Jaeger users). When the target has its own exported span (script invocation spans and GenAI AI spans, 12 §6.3), the linking span also carries an OTel **span link** to it (trace id + span id).

## 16. Tail decision (`KetCheckRequestTraceValidity`)

### 16.1 Settings (per env, plus one instance-level set for requests without an env)

| Setting | Default | Meaning |
|---|---|---|
| `enabled` | `true` | store traces at all; off = nothing recorded for the env |
| `percent` | 100 on non-production envs, 5 on production; instance set 0 | share of matching requests kept, 0–100 with 2 decimals |
| `expression` | empty (= true) | KEX boolean a request must satisfy to be kept |
| `ttl_days` | 7 (1–90) | written as the rows' `retention_days` |
| `always_keep_errors` | `true` | 5xx, a Ket error code, a script error/timeout or a provider failure is kept regardless of `percent` and `expression` (still under the write budget) |
| `slow_ms` | none | optional: a request slower than this is kept like an error |
| `record_ratio` | 1.0 | head pre-filter: share of requests recorded at all (§16.5) |
| `max_per_s` | 20 (burst 100) | write budget per env per node (§20.3) |
| `max_spans` | 512 | §13.3 |
| `capture` | `{db_statements: true, script_logs: true}` | span detail switches |

Stored in env settings under `request_traces` (instance settings for the instance set), changed by `request_trace_settings.update`; the env snapshot carries the compiled expression.

### 16.2 Variables (KEX `vars:` schema, snake_case like the 04 §7.2 AI variables)

| Variable | Type | Value |
|---|---|---|
| `request.id` | string | `req_…` |
| `request.type` | string | `ingest`, `flags`, `ofrep`, `computed`, `ai`, `api`, `mcp`, `git`, `otlp`, `webhook`, `objects`, `oauth`, `other` |
| `request.route` | string | route template (`/ai/v1/chat/completions`, `/api/v1/flags/{key}`) |
| `request.listener` | string | `public` (the admin port is never traced), `otlp_grpc` |
| `request.method` | string | HTTP method |
| `request.op` | string | Op name for API and MCP calls, else `""` |
| `request.time` | number | start, epoch ms (KEX time convention, 05 §3.3) |
| `request.hour`, `request.weekday` | number | 0–23 and 1–7 (ISO) in the project timezone |
| `request.ip` | string | client IP after the trusted-proxy plug (12 §3); `ip.inCidr("…")` works on it |
| `request.user_agent` | string | |
| `request.bytes_in` | number | request body bytes |
| `request.sdk` | string | SDK name/version from the request, else `""` |
| `response.status` | number | HTTP status |
| `response.error_code` | string | `Ket.Error` code or provider error class, `""` when none |
| `response.duration_ms` | number | root start → last byte to the client |
| `response.ttfb_ms` | number | root start → first byte to the client |
| `response.post_ms` | number | post-response work so far |
| `response.bytes_out` | number | |
| `response.streamed`, `response.client_aborted` | bool | |
| `geo.country`, `geo.region`, `geo.city`, `geo.continent` | string | CDN headers or GeoIP (12 §3.4), computed even when `ip_mode = drop` (the IP is then not stored) |
| `geo.asn` | number | |
| `auth.kind` | string | `pk`, `sk`, `pat`, `sat`, `vk`, `session`, `oauth`, `none` |
| `auth.key_id`, `auth.member_id` | string | `key_…`, `mem_…` or `""` |
| `user.id`, `user.app_id`, `user.verified` | string, string, bool | the end user when the request names one |
| `env.id`, `env.kind`, `project.id` | string | |
| `ai.model`, `ai.alias`, `ai.provider`, `ai.upstream_model`, `ai.cache` | string | requested model, resolved alias, provider slug, served model, `hit` / `miss` / `bypass` / `semantic` |
| `ai.attempts`, `ai.input_tokens`, `ai.output_tokens`, `ai.cost_micros`, `ai.ttft_ms` | number | |
| `scripts.ids`, `scripts.hooks` | list | `scr_` ids and hook ids that ran on the request path |
| `scripts.count`, `scripts.errors`, `scripts.max_ms` | number | |
| `scripts.chain_id`, `scripts.grouped` | string, bool | the request's script chain id and whether it ran grouped (17 §7.5, R-36) |
| `cache.hits` | list | names of caches that answered (`flags_snapshot`, `kex`, `vault`, `bundle`, `ai_response`, `shard_profile`) |
| `trace.span_count`, `trace.error_count` | number | |
| `trace.client_traced`, `trace.client_sampled` | bool | the request carried a valid `traceparent`, and its sampled flag (R-40, 21 §6.5); unused by the default expression |

Absent values are `null` (AI variables on a non-AI request): comparisons with `null` make the expression false (05 §3.3, OD-47).

Examples: `request.type == "ai" && response.duration_ms > 3000`, `geo.country in ["IT", "DE"] && request.hour >= 9`, `"scr_01jf…" in scripts.ids`, `ip.inCidr("10.0.0.0/8")`, `auth.kind == "sk" && request.op.startsWith("flags.")`.

### 16.3 Compile and evaluate

- `Ket.Flags.Expr.compile(src, vars: Ket.Trace.Vars.schema())` on `request_trace_settings.update`; errors return `{line, col, message, hint}` like every KEX editor. The KIR goes into the env snapshot (compiled once, evaluated per request).
- KEX has no loops and the compiler's limits (4 KiB, 500 nodes, depth 32) bound evaluation; regexes are the portable subset (no backtracking blowups). On top, evaluation counts KIR steps and stops at 10 000 (treated as false). A runtime error is false (05 §3.3). Errors and step-limit hits count in `ket_trace_expr_errors_total{env}`; more than 100 per minute disables the expression for 10 minutes (only errors and forced requests are kept meanwhile) and shows a notice on the settings page.
- **Type pre-filter**: when the expression is a conjunction containing `request.type == X` or `request.type in [...]` (or the same for `request.route`/`request.op` prefixes), the compiler extracts it, and requests of other types are not recorded at all, so an AI-only expression costs ingest nothing.

### 16.4 Order

At the end of the request (`trace.decide`):

1. `enabled` false or `KET_TRACES=off` → drop (`disabled`).
2. `ket-trace: force` from an authorized caller (§12.2) → keep (`forced`).
3. Error (per `always_keep_errors`) or slower than `slow_ms` → keep (`error` / `slow`).
4. Expression false → drop (`expr`).
5. Percentage: `uint64(trace_id[8..15]) mod 1 000 000 < percent × 10 000` → keep (`sampled`), else drop (`pct`). Hashing the trace id keeps the decision consistent across services and Ket nodes of one distributed trace. As built (Milestone I, #256 review): for a caller not authenticated with a secret, member, `pat` or `sat` key the trace id is first replaced by `HMAC-SHA256(secret_key_base, trace_id)[0..15]` (also for `record_ratio`), so an end user cannot pick an always-sampled `traceparent`; Ket nodes still agree.
6. Kept → write budget (§20.3): over budget → drop (`budget`).

Drops are counted by reason in `ket_trace_decisions_total{env, decision, reason}`; the Requests page shows the kept share.

### 16.5 Head pre-filter

`record_ratio < 1` decides with the same trace-id hash at the start: unrecorded requests cost nothing. If such a request ends in an error and `always_keep_errors` is on, a root-only trace is kept with what the end of the request knows (`partial = true`). Useful only for very high request rates; the default records everything and decides at the end.

**As built (Milestone I, #256).** Settings: env scope in `environments.settings["request_traces"]`, the instance set in the `instance_settings` row `request_traces` (JSON); both cached per node in ETS (10 s, cleared on change through PubSub `traces:settings`). Defaults: percent 5 on production, 100 on other envs, 0 for the instance set; `max_per_s` 20 per env with a 5x burst, then the node budget `KET_TRACES_MAX_PER_S`. A stored expression that no longer compiles keeps nothing by expression (fail closed) and shows in `expression_error`; one that errors more than 100 times in a minute is switched off for 10 minutes (`expression_disabled_until`, `ket_trace_expr_errors_total`). The pre-filter (§16.5) covers top-level conjuncts over `request.type`, `request.method`, `request.route` and `request.op` and makes the trace root-only (so errors are still kept), as `record_ratio` does. Errors for `always_keep_errors` are 5xx, failed spans and script errors; a 4xx Ket error is kept by `response.error_code != ""`. `hour`/`weekday` are UTC. The plan's `ip.inCidr(...)` is `request.ip.inCidr(...)`. `ket_trace_decisions_total` carries `decision` and `reason` only (no env label, 08 §8.1). The hand-off to storage is the telemetry event `[:ket, :trace, :kept]` (#258 writes it; the WAL 50 % guard comes with it). Each kept trace ends with its `trace.decide` span.

## 17. Storage

### 17.1 Decision: spans in `otel_spans`, one summary row per kept request

Kept requests write (a) their spans into the R-30 `otel_spans` table (12 §6.2) with `service_name = 'ket'`, `scope_name = 'ket.request'`, the request's trace id and `retention_days = ttl_days`, and (b) one summary row in a new table `request_traces`. Sharing `otel_spans` means one span store, one TTL mechanism (per-row `retention_days`), the DSR coverage by `user_id`, the waterfall of #237 for free, and a customer's distributed trace (inbound `traceparent`) showing Ket's spans next to the customer's own in `/traces/$traceId`. The summary table carries the request-specific columns the list filters on, which the generic `otel_traces` rollup does not have. Dependency: request trace storage (#258) depends on the OTLP storage row (#235), not the other way.

| Table | Columns | Sort / engine |
|---|---|---|
| `request_traces` | env_id (zero UUID for env-less requests, OD-65), ts (start, µs), request_id (UUID), trace_id (16 B), root_span_id, client_request_id, type, route, method, op, listener, status, error_code, duration_us, ttfb_us, post_us, bytes_in, bytes_out, ip (per the env's `ip_mode`), country, region, city, asn, user_agent, user_id, distinct_id, key_id, member_id, ai_request_id, model, alias, provider, ai_cache, script_ids Array(UUID), invocation_ids Array(UUID), cache_hits Array(String), links Array(String) (`kind:id`, §15.5), span_count, error_count, keep_reason, partial, node, ket_version, retention_days | ClickHouse `MergeTree` PARTITION BY toDate(ts) ORDER BY (env_id, ts), TTL ts + retention_days, `bloom_filter` on request_id, trace_id, client_request_id, user_id; DuckDB table + ART index on (env_id, ts) and on request_id, Janitor TTL; Doris Duplicate Key (env_id, ts) with bloom filters on the same columns and the 11 §4.4 retention mapping. Migration headers `ket:sql_exposed: true`, `ket:dsr subject_columns=user_id` |
| `otel_spans` | unchanged (12 §6.2) | rows with `service_name = 'ket'` |
| `script_invocations` | new column `request_id` (UUID, zero when not on a request) | all three backends |
| app DB | `agent_runs.request_id`, `webhook_deliveries.request_id`, `journey_enrollments.request_id` and `message_deliveries.request_id` (when track G's tables exist), nullable; job args `request_id` | reverse links (§15.5) |

### 17.2 Write path and lookups

- Kept traces are encoded once (summary row + span rows) and appended to the node's WAL as record kind `request_trace`, written by a dedicated batcher (the path `ai_requests` and OTLP records take), so traces get the WAL's durability and backpressure.
- "Last requests": `WHERE env_id = ? AND ts BETWEEN ? AND ? [filters] ORDER BY ts DESC LIMIT 50` on the sort key.
- By id: `req_`/`air_` ids are UUIDv7, so their embedded time narrows the scan to ±5 minutes around it before the bloom filter; a bare trace id or client `x-request-id` needs a time range (default the last 24 h).
- The detail reads the summary row and the spans `WHERE env_id = ? AND trace_id = ? AND ts BETWEEN <root start> AND <root end + post>` from `otel_spans`.

**As built (Milestone I, #258).** Migration `0258_request_traces` on all three backends; `ts` is `DateTime64(3)` (milliseconds, like `otel_spans.ts`), durations stay µs; `trace_id` / `root_span_id` are lowercase hex strings like `otel_spans`; the TTL saturates like the other per-row TTLs. DuckDB has no ART index (its other analytics tables have none either; the Janitor expires rows per `retention_days`). The DSR header is `subject_columns=user_id,distinct_id` (the app user id is stored too); erasure runs through the existing Otel store, which now also covers `request_traces`. `script_invocations.request_id` already existed as a `String` (0057, #257 fills it), so no new column; the reverse lookup matches the `req_` and `air_` forms. `Ket.Traces.Store` builds the summary and span rows at the edge and appends one WAL record (`{:request_trace, row}` plus `{:otel_span, row}` entries); `request_traces` gets its own batcher through `Ket.Ingest.Rows`. Span rows: `service_name = 'ket'`, `scope_name = 'ket.request'`, attributes, events and OTel links as JSON. Env-less requests are stored under the zero env id and read by `request_traces.list_instance` / `get_instance`. A SQL editor view `request_traces` (no `ip`, canonical `user_id`) is on all three backends. `config :ket, Ket.Traces.Store, enabled: false` turns writing off (the test config does, so other tests' memory WAL stays clean). The #257 link registry (`Ket.Trace.Links`, `Ket.Traces.Links`) is copied verbatim from its branch so the merge is clean. Shortcut: on Doris the list cursor and `ts` read back at second precision (`toUnixTimestamp64Milli` rewrites to `unix_timestamp(ts) * 1000`); upgrade the Compat rewrite when Doris pages by millisecond matter.

## 18. Ops

| Op | Permission | Effect |
|---|---|---|
| `request_traces.list` | `analytics:read` | last requests with filters (type, route, status class, duration ≥, user, key, model, provider, has error, keep reason) and a time range; masked without `pii:read` |
| `request_traces.get` | `analytics:read` | one request by `req_`, `air_`, trace id or client request id: summary, span tree, linked AI request, invocations, crashes, follow-up work; `format: "tree"` returns a compact indented tree for agents |
| `request_trace_settings.get`, `request_trace_settings.update` | `analytics:read` / `analytics:write` (instance set: `instance:admin`) | §16.1; `update` compiles the expression and rejects errors with positions |
| `request_trace_settings.variables` | `analytics:read` | the §16.2 schema (drives editor autocomplete and the MCP tool schema) |
| `request_trace_settings.test` | `analytics:read` | evaluates an expression against the kept requests of a time range and against a variables JSON sample; returns matches and per-request values |

All are in REST and MCP (R-3). The agent can open a trace and explain where the time went.

**As built (Milestone I, #256).** The instance set is its own Op pair, `request_trace_settings.get_instance` / `update_instance` (`instance:admin`, `/api/v1/orgs/:org_id/admin/request-traces/settings`), so the env pair keeps a plain env scope. `request_trace_settings.test` evaluates sample variable maps only until stored requests exist (#258 adds the time range). `request_traces.list` / `get` come with the store (#258).

**As built (Milestone I, #258).** `request_traces.list` (`GET /api/v1/environments/:env_id/request-traces`, paged with `limit` / `after`, default range the last 24 h) filters by type, route, method, op, status, status_class, min_duration_ms, error_code, has_error, model, provider, keep_reason, user_id, key_id, script_id and link_kind; rows carry `link_kinds` (only the kinds the caller may open), `ai_request_id` only with `ai:read` and `invocation_ids` only with `scripts:read`. `request_traces.get` (`.../request-traces/:id`, `from` / `to` for trace and client ids) returns `trace`, `spans` (start offsets, `cached`, `phase`, `aggregate`, OTel links filtered by permission), `links` (`Ket.Traces.Links.resolve/4`, with `href`), `invocations` (`follow_up` for non-sync hooks) and, with `format: "tree"`, a text `tree` instead of spans. Both are `pii_output`: without `pii:read` (agents always) `ip` and `distinct_id` are null and span attributes, events and messages are masked. Instance twins `request_traces.list_instance` / `get_instance` (`instance:admin`, `/api/v1/orgs/:org_id/admin/request-traces`). `request_trace_settings.test` takes `samples` or, without them, the stored kept requests of `from` / `to` (`limit` ≤ 200); results add `request_id` and `values` (the variables the expression reads, rebuilt from the summary by `Ket.Traces.Read.vars/1`; the ones a summary does not keep are null).

## 19. Dashboard (follows `apps/web/DESIGN.md`)

- `/requests` (env level): a DataGrid of the last kept requests: time, type chip, method + route, status, duration with an inline bar, TTFB, user, model, error code, keep reason. Filters and time range in the URL, a 5 s live mode, and an id box that accepts a pasted `req_…`, `air_…`, 32-hex trace id or client request id and opens it. A Settings tab holds §16.1 with the KEX editor (Monaco, ADR-42; autocomplete from `request_trace_settings.variables`, inline compile errors, "Test" against recent requests).
- `/requests/$requestId`: a facts header (status, duration, TTFB, post-response time, type, route, user, key, model, node, keep reason) with one chip per linked record (§15.5: AI request, invocations, agent run, crash, deliveries, jobs, event batch, enrollments), only those the viewer may open; the **flamegraph** (icicle, root on top, x = time, width = duration, aggregate spans labelled with their count) with a **waterfall** toggle (the #237 component, extended); the **critical path** highlighted in the accent colour (from the root, the chain of children that determines each parent's end); a vertical marker at `response.end` with post-response spans hatched; `cached` spans in a lighter fill with a "cached" tag; a span drawer with timing (start offset, duration, self time), attributes (masked values stay masked), events/logs, the span's resolved link (§15.5) and follow-up work. Spans with a link show a small link glyph in the flamegraph. Keyboard: `j`/`k` between spans, `Enter` opens, `f` fits, `z` zooms to the selection.
- `/admin/requests` (instance): the same views for env-less requests, and the instance settings.
- Links in (the reverse links of §15.5): the AI request detail, the script invocation drawer, the agent run page, crash occurrences, webhook deliveries, the job run, journey enrollments and message deliveries show "Request trace" when their `request_id` has a kept trace (looked up on open, one indexed read); the flag explain view and the event drawer as described in §15.5; and any problem+json toast with a request id.

**As built (Milestone I, #259).** Routes `/requests` (list) and `/requests/settings` (tab), `/requests/$requestId`, and the instance twins `/admin/requests`, `/admin/requests/settings`, `/admin/requests/$requestId` (env-less traces: link chips without paths, no user links); nav item "Requests" under Reliability. The list filters (type, status class, slower than, kept because, linked to, errors, plus route/model/provider/user/key/script/op chips set by links) and the range live in the URL; live mode refetches every 5 s; the id box classifies `req_`/`air_`, 32-hex and client ids and opens `/requests/<id>` (the detail's `request_traces.get` resolves all forms). The detail is a facts panel, one chip per API-resolved link (the web app only prefixes the env path; a `flag_explain` link adds `?from=<req_>`, which the explain view turns into a back link), and a Flamegraph | Waterfall switch (`?view=waterfall`): the flamegraph is a listbox of positioned boxes (j/k or arrows, Enter opens, `z` zooms to the selection, `f` fits, double click zooms; actions `flame:zoom` / `flame:fit`); the waterfall is #237's component with a `decor` option (bar color, faded cached bars, hatched post-response bars, badges, the "response sent" marker, the caller's drawer). The critical path is computed in the browser (`lib/requests.ts criticalPath`: at each span the child that ends last, then the siblings that end before that child's start, recursively; the root counts children that end after it). The span drawer shows start, duration, self time, aggregate count and longest call, phase, cached, the resolved link, attributes without `ket.link.*`, events, OTel links and, on the root, follow-up work; a "Copy span tree" menu item copies `format: "tree"`. Settings: SettingsForm for the §16.1 values (the capture switches flattened) and the keep expression in the KEX Monaco editor with autocomplete from `request_trace_settings.variables` (the editor gained `completions` and `markers`), compile errors underlined as you type (`request_trace_settings.test` with one empty sample) and Test against the last 24 hours' kept requests; the instance settings check the expression on save only (no instance test or variables Op). Reverse links: `RequestTraceLink` (one `request_traces.get` with `format: "tree"`, no retry) on the AI request page, the script invocation drawer (`request_id`), the agent run facts and the webhook delivery drawer (`agent_runs.request_id` and `webhook_deliveries.request_id` are now in the `AgentRun` and `WebhookDelivery` outputs), crash occurrences (the `ket.request_id` tag) and the flag explain view (`?from=`). `/agent/runs/$runId` opens the agent panel like `/agent/$runId`, and `?delivery=wdl_…` opens that delivery on the webhook page. Not built: the event drawer's "Find request" and the explorer's `?request=` filter (they need a server lookup of the batch's event uuids), the job run view (no job page exists), journey/message delivery links (track G), the kept-share figure on the list (no Op reports `ket_trace_decisions_total`), and problem+json toast links.

## 20. Privacy, limits and overhead

### 20.1 Privacy

- Attributes and span events go through the env's PII policy (06 §5.4) like event properties; `request_traces.ip` follows `ip_mode` (`drop`: not stored, `truncate`, `full`); geo is stored at the env's `geo_precision`.
- App-DB and connector statements are stored as templates (parameters as `?`), never with bound values; request headers are never stored except `user-agent`, `content-type`, `content-length`, `accept` and non-secret `ket-*` headers; query strings pass the log redaction filter (secret-looking parameters removed, 03 §14).
- AI prompts and completions are never in traces; the span links to the AI request log, which applies its own log level (04 §12).
- Script log lines attach as span events only when `capture.script_logs` is on; they are already redacted (03 §14).
- DSR erase covers `request_traces` and `otel_spans` by `user_id`; viewing needs `analytics:read`, unmasked values `pii:read`.

### 20.2 Size

A stored trace is ≤ 256 KiB encoded: beyond it, events and attributes of the deepest spans go first, then spans merge into aggregates.

### 20.3 Write budget and backpressure

Per env per node a token bucket of `max_per_s` (default 20/s, burst 100); per node `KET_TRACES_MAX_PER_S` (default 200). When the WAL is above 50 % of `KET_WAL_MAX_BYTES`, traces are dropped (`budget`) before anything else is affected; the analytics freeze (§4) buffers them like other WAL records. Drops are counted, never retried.

**As built (Milestone I, #258).** `Ket.Ingest.WAL.level/0` (`:ok`, `:half` at 50 % of the byte budget, `:high` at the pressure mark) gates `Ket.Traces.finish/2`: a keep becomes `{:drop, :budget}` and `ket_trace_write_dropped_total{reason="wal"}` counts it; a refused append counts as `reason="append"`. The 256 KiB bound (§20.2) drops the events of the deepest spans, then their attributes (`ket.link.*`, `ket.aggregate.*`, `ket.cached`, `ket.phase` stay), then the deepest spans themselves (not merged into aggregates); the root carries `ket.truncated` and `ket.dropped_spans`, counted by `ket_trace_truncated_total`. `ip_mode` and `geo_precision` come from the env's ingest config (`Ket.Ingest.EnvConfig`; env-less requests use the defaults, i.e. IP dropped). OTLP export (12 §6.3): the `otlp` kind has a `request_traces` signal (on by default); kept Ket spans go out with their `ket.link.*` attributes, `ket.link.url` (`KET_PUBLIC_URL/<org>/<project>/<env>` + the registry href) and OTel span links to the linked script invocation or AI request span (`Ket.Otel.Export.span_ref/3`). Shortcut: an invocation exported inside an ambient #125 span sits in that trace, so its link names the derived trace (the span id is right).

### 20.4 Overhead budget (design targets; harness `server/bench/trace/overhead.exs` built, not run)

- Recording ≤ 0.3 µs per span and ≤ 15 µs per request for a 40-span AI request; decision ≤ 10 µs; encoding and the WAL append only for kept requests.
- Added p99 latency ≤ 2 % of each path's existing budget (P1 ingest, P9/P10 AI, the API budgets of 08 §3.5) with recording on for every request.
- Memory ≤ 64 KiB per in-flight trace, in the request process (freed with it), so 10 000 concurrent streams add ≤ 640 MiB only in the worst case of full traces; typical AI traces are 4–8 KiB.

## 21. Storage summary

| Change | Stores | Section |
|---|---|---|
| `backup_plans`, `backups`, `restore_runs` | app DB (Postgres, SQLite/libSQL) | §7.1 |
| instance/env settings `maintenance`, env settings `request_traces` | app DB settings columns | §8.6, §16.1 |
| `request_traces` | ClickHouse, DuckDB, Doris | §17.1 |
| `otel_spans` rows with `service_name = 'ket'` | all three (table from #235) | §17.1 |
| `script_invocations.request_id` | all three | §17.1 |
| `agent_runs.request_id`, `webhook_deliveries.request_id` (+ G's enrollments and deliveries) | app DB | §15.5 |
| WAL record kind `request_trace` | edge/AI node WAL | §17.2 |
| staging files `<KET_BACKUP_STAGING_DIR>/<bkp_id>.ketbak[.partial]` | node disk | §5.10, §6.6 |

## 22. Configuration (registered in 01 §10.4)

| Var | Default | Meaning |
|---|---|---|
| `KET_BACKUP_STAGING_DIR` | `<KET_DATA_DIR>/backups` | staging for download/local backups, deferred first parts and `VACUUM INTO` copies |
| `KET_BACKUP_TARGET` | — | default destination URL of the `ket backup` commands (§9) |
| `KET_BACKUP_ACCESS_KEY_ID` / `KET_BACKUP_SECRET_ACCESS_KEY` | — | destination credentials for the CLI (env or `KET_SECRETS_DIR`) |
| `KET_BACKUP_PASSPHRASE` | — | passphrase for the CLI when not prompted |
| `KET_MAINTENANCE` | `0` | `1` boots the node in instance maintenance mode (§8.6) |
| `KET_TRACES` | `on` | `off` turns request recording off on this node (kill switch) |
| `KET_TRACES_MAX_PER_S` | 200 | kept traces per second per node (§20.3) |

Everything else is per scope settings, through Ops.

## 23. Script API (requested additions)

Scripts get their own spans inside the `script.invoke` span, recorded by the shim like bridge calls and returned in the invoke response:

Types (in `packages/script-types/index.d.ts` and the 03 §7 block since #257):

```ts
interface TraceUtils {
  /** Times `fn` as a child span of the current hook invocation; attributes ≤ 16, values ≤ 1 KiB. */
  span<T>(name: string, fn: () => T | Promise<T>, attrs?: Record<string, string | number | boolean>): Promise<T>;
  /** Adds an event (a log point) to the current span. */
  event(name: string, attrs?: Record<string, string | number | boolean>): void;
  /** The request id (`req_…`) when the hook runs on a request, else null. */
  readonly requestId: string | null;
}
interface Utils { trace: TraceUtils }
```

No capability is needed (the data stays in the invocation's own trace); outside a recorded request the calls are no-ops.

**As built (Milestone I, #257).** The shim (`runtime/script-api`) records `utils.trace.span` as a span `{op: name, kind: "user", start_offset_us, dur_us, status, attrs?, events?}` next to the bridge spans (the same 256-span cap; `status: "error"` when `fn` throws, then rethrown); `event` adds to the innermost open script span (≤ 16, offsets from the span's start) or, outside one, is a zero-length span of its own; attributes keep strings (cut at 1 KiB), numbers and booleans, at most 16. `requestId` is the invocation's `x-request-id` when it is a `req_` id. The hook output cache (03 §6.4) ignores `user` spans when it checks for failed bridge calls. In the 03 §7 block the attribute type is the named alias `TraceAttrs`.

## 24. Docs (markdown, R-4)

- `docs/self-hosting/backups.md` (rewritten): plans, destinations (S3, R2, HF Storage Buckets with the S3-credentials steps), encryption choices and lost-key consequences, retention, verification, restore (dashboard, CLI, `ket-setup restore`), maintenance mode, the provider tools of 08 §7 next to it.
- `docs/reference/backup-format.md`: §5 at byte level with the version rules and a worked hex example.
- `docs/guides/request-analysis.md`: request ids and headers, settings, the variable table, expression examples, reading a flamegraph, privacy.
- `docs/reference/errors.md` gains `maintenance`, `backup_format_too_new`, `backup_format_unknown`, `backup_critical_unknown`, `backup_schema_too_new`, `backup_key_failed`, `backup_hash_mismatch`.

As built (Milestone I, #260): the self-hosting guide is `docs/guides/self-hosting/backups.md` (the repo keeps self-hosting under `docs/guides/self-hosting/`), linked from the guides and self-hosting indexes, from `operations.md` (keyring rotation keeps old keys while keyring-wrapped backups are retained), `setup-cli.md` and the integrations kind table (`s3`, `r2`, `hf_bucket`); the request analysis guide is `docs/guides/request-analysis.md`; `docs/reference/backup-format.md` gained the version rules in full, the reader limits, the fixture list and an error table. `docs/reference/errors.md` does not exist yet (it is generated by `mix ket.docs.gen`, #121, from `Ket.Error`, where the codes are registered), so the new codes (`backup_*`, `restore_mismatch`, `maintenance`) are documented in error tables in the backups guide and the format reference until then.

## 25. Risks, open questions (defaults chosen)

Risks

- Logical analytics backups of multi-TB ClickHouse installs take hours and hold the write freeze; the 50 % WAL guard turns them fuzzy rather than blocking ingest, and `native` mode covers big installs.
- A restore into an instance whose keyring differs cannot unwrap the vault rows; validation checks that every `kid` in the backup's vault rows is present (or `include_keyring`) and refuses before writing.
- HF's S3 gateway is new and documents several S3 gaps; the client profile is tested against a fake with those quirks, and `integrations.test` runs a real multipart probe.
- Recording every request adds work to every hot path; the kill switch, the type pre-filter, `record_ratio` and the harness keep it bounded.
- Traces can carry personal data; masking, the IP mode and short TTLs default to the conservative side.

Open questions (owner), with the defaults this plan implements

1. Default encryption for new plans: `keyring` (no passphrase to lose; restore needs the same `KET_ENCRYPTION_KEYS` the vault needs anyway). Alternative: `keyring+passphrase` by default.
2. Default trace percentage: 100 % on non-production envs, 5 % on production, errors always kept. Alternative: 100 % everywhere until the write budget bites.
3. Response header: `ket-request-id` (matching the AI listener's existing header) plus `traceresponse`, not `x-ket-request-id` or `traceparent`. `x-request-id` stays for compatibility.
4. Incremental backups: later (#262). Default v1 = full backups with GFS retention.
5. Restore under new ids (clone an env): not planned; default refuse.
6. HF Storage Buckets through the S3 gateway only; the native Xet upload path is not used.
