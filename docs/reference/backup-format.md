# The `.ketbak` backup format

A Ket backup is one file, `<bkp_id>.ketbak` (media type `application/vnd.ket.backup`). This page describes format
version 1 at byte level so that a backup can be read without Ket. The design and the rules behind it are in
`docs/plan/13-backups-and-request-analysis.md` §5. Ket's reader is `Ket.Backups.Format`; the fixtures every Ket
release must open are in `server/test/fixtures/backup/v1/`.

All integers are unsigned and big-endian. Hashes are written `sha256:<64 lowercase hex>`; binary values in JSON
are `b64:<standard base64>`.

## Layout

| Offset | Size | Field | Notes |
|---|---|---|---|
| 0 | 8 | magic | `89 4B 42 4B 0D 0A 1A 0A` (`\x89KBK\r\n\x1a\n`): catches 7-bit and line-ending damage |
| 8 | 2 | format_version | `1`. Read before anything else (see Versions) |
| 10 | 2 | flags | `0`. A reader refuses any bit it does not know |
| 12 | 4 | region_size | `65536`: the size of the plaintext header region; the body starts here |
| 16 | 4 | header_len | `n`, the length of the header JSON, at most `region_size − 52` |
| 20 | 32 | header_mac | see Header integrity |
| 52 | n | header JSON | UTF-8, canonical: keys sorted, no whitespace (RFC 8785 for the values Ket writes) |
| 52+n | … | padding | zero bytes up to `region_size`; a non-zero byte is an error |
| region_size | … | body | payload frames → compression → encryption |

Bytes 0–19 and the `ketVersion` header field keep their meaning in every future format version, so any Ket can
recognise any backup and name the Ket that wrote it.

## Header JSON

| Field | Meaning |
|---|---|
| `formatVersion` | equals the u16 at offset 8 |
| `processedHash`, `processedSize` | SHA-256 and size of the body as stored (after compression and encryption); checkable without a key |
| `rawHash`, `rawSize` | SHA-256 and size of the payload frames (before compression and encryption) |
| `compression` | `{compressed, compLevel, compAlgo}`: `zstd` 1–19 (default 3), `gzip` 1–9 (default 6) or `none` with level 0 and `compressed: false` |
| `encrypted` | `true` ⇒ an `encryption` object; `false` ⇒ none. Unencrypted and uncompressed ⇒ `processedHash == rawHash` |
| `critical` | header field names a reader must understand; a reader that does not know one refuses the file. Empty in version 1 |
| `backupId`, `ketVersion`, `createdAt`, `finishedAt`, `cutAt`, `consistency` | identity, the writing Ket and the snapshot time (`strict` or `fuzzy`) |
| `scope`, `schema`, `contents` | what the backup covers (`{kind: instance|org|project|env, …}`), the schema versions, counts per source |
| `manifestHash` | SHA-256 of the MANIFEST frame's data |
| `auth` | what `header_mac` is: `dek`, `keyring:<kid>` or `none` |
| `encryption` | `{cipher: "aes-256-gcm-stream", chunkSize, noncePrefix, recipients: [...]}` |

Unknown non-critical fields are ignored.

## Payload frames

The raw payload is a sequence of frames `type:u8, len:u32, data[len]`:

| Type | Name | Data |
|---|---|---|
| `0x01` | `ENTRY_BEGIN` | JSON `{path, codec, source?, table?, columns?, scope?, schemaVersion?}`, ≤ 1 MiB. `codec` is `etf` or `raw` |
| `0x02` | `DATA` | ≤ 1 MiB. `raw`: the bytes. `etf`: one row batch, Erlang External Term Format of `{rows, [[v, …], …]}` |
| `0x03` | `ENTRY_END` | JSON `{bytes, sha256, rows?, sample?}`: the entry's DATA bytes, their SHA-256 and the row count |
| `0x04` | `MANIFEST` | JSON `{entries: [{path, bytes, sha256, rows?}, …], …}`, ≤ 64 MiB, after the last entry |
| `0x00` | `END` | empty; nothing may follow it |

Paths are `app_db/<table>`, `analytics/<table>`, `objects/<storage key>`, `config/instance.json` and
`keyring/keyring.json`. The manifest lists every entry in order with the same counts and hashes as its ENTRY_END.

The `etf` subset: a tuple `{rows, List}` (tag 104 small tuple with the atom `rows`), lists of rows, and row values
that are integers, floats, binaries (strings, UUIDs and BLOBs as 16-byte or raw binaries), `nil` (the atom), `true`
and `false`. A reader decodes with atom creation disabled (`binary_to_term(Bin, [safe])` in Erlang).

## Compression

Applied to the whole frame stream before encryption: one zstd frame (content checksum on) or one gzip member. A
reader decompresses in bounded pieces so a crafted body cannot expand in memory.

## Encryption

- A random 32-byte data key (DEK) per backup. Content key = HKDF-SHA256(DEK, salt empty, info
  `ket-backup v1 content`, 32 bytes); header MAC key = HKDF-SHA256(DEK, info `ket-backup v1 header`).
- Body: the compressed stream cut into plaintext chunks of `chunkSize` (1 MiB; the last one shorter, possibly
  empty), each sealed with AES-256-GCM: nonce = `noncePrefix` (7 bytes) ‖ chunk index u32 ‖ `0x01` for the last chunk
  else `0x00`; AAD = `KBK1` ‖ the 16 bytes of the backup id (the UUID inside the `bkp_` id) ‖ `noncePrefix`; each
  chunk is stored as ciphertext ‖ 16-byte tag. Dropping, reordering, truncating or appending chunks fails a tag.
- Recipients wrap the DEK; any one opens the file:
  - `{type: "keyring", kid, wrappedKey}`: a Ket vault envelope of the DEK with AAD `ket-backup-dek:<backupId>`
    (opened by the keyring key `kid` of `KET_ENCRYPTION_KEYS`, or the KMS for `kms:…` kids).
  - `{type: "passphrase", kdf: {alg: "argon2id", m, t, p, salt}, wrappedKey}`: KEK = Argon2id(passphrase, salt,
    m KiB, t passes, p lanes, 32 bytes); `wrappedKey` = IV (12) ‖ AES-256-GCM(KEK, IV, DEK, AAD
    `ket-backup-dek:<backupId>`) ‖ tag (16). Defaults m = 65536 (64 MiB), t = 3, p = 4. Readers refuse m above
    2 GiB, m that is not a power of two, t above 10 or p above 64 before deriving anything.

## Header integrity

`header_mac` covers bytes 0–19 and the header JSON:

- `auth: "dek"` (encrypted): HMAC-SHA256(header MAC key, bytes 0..19 ‖ JSON), checked after the DEK is unwrapped and
  before the body is read. The recipients are covered, so swapping in another wrapped key fails.
- `auth: "keyring:<kid>"` (unencrypted, written on an instance with a keyring): HMAC-SHA256(HKDF-SHA256(keyring key,
  info `ket-backup v1 header`), …). Any instance holding that keyring key can check it.
- `auth: "none"`: SHA-256(bytes 0..19 ‖ JSON), an unkeyed checksum: it detects corruption, not tampering.

## Versions

A reader reads 10 bytes, checks the magic, then decides on the version before parsing anything else:

- a version it knows: read with that version's reader (Ket never drops a reader);
- a higher version: refused (`backup_format_too_new`: upgrade Ket);
- 0, or `0x8000–0xFFFF` (development builds): refused (`backup_format_unknown`; `--allow-dev-format` opens them);
- a set `flags` bit it does not know or an unknown `critical` field: refused (`backup_format_unknown`,
  `backup_critical_unknown`).

Any change an older reader would misread (layout, frame types, hash, cipher, nonce scheme, compression framing, the
meaning of a field) bumps the version. Adding an optional header field does not; a writer that needs readers to
understand a new field lists its name in `critical` (the JWT `crit` rule), so older readers refuse instead of
misreading.

Rules every release keeps:

- Versions are contiguous integers from 1; 0 is invalid. `0x8000–0xFFFF` is reserved for development builds and
  never written by a release.
- Readers are never removed: every release opens every format version ever released. `server/test/fixtures/backup/`
  keeps one directory per version (`v1/`, …) with a fixture per compression × encryption combination, and the test
  suite opens all of them.
- Writers always write the newest version their release knows; there is no switch to write an older one. A backup
  made by a newer Ket is restored with that Ket or a newer one.
- When the JSON of a too-new file still parses, the refusal names the `ketVersion` that wrote it.
- The data inside then follows the schema rules of a restore: an older app-DB or analytics schema is migrated forward,
  a newer one is refused (`backup_schema_too_new`). See [Backups and restore](../guides/self-hosting/backups.md#restore).

## Limits a reader enforces

| Item | Limit |
|---|---|
| `region_size` | 65 536 in version 1 |
| `header_len` | ≤ `region_size − 52`; padding all zero |
| ENTRY_BEGIN, ENTRY_END, DATA frames | ≤ 1 MiB each |
| MANIFEST frame | ≤ 64 MiB |
| `chunkSize` | ≤ 16 MiB (writers use 1 MiB) |
| Argon2id | `m` a power of two KiB, ≤ 2 GiB; `t` ≤ 10; `p` ≤ 64 |
| zstd level | 1–19 (ultra levels 20–22 are refused: their window needs too much memory to restore safely) |
| After `END` | nothing; trailing bytes are an error |

`ENTRY_END.sample`, when present, is `{n, sha256}`: the SHA-256 of the ETF of the rows at `n` fixed quantile
positions of the entry (up to 1 000), which a restore compares after loading.

## Fixtures

`server/test/fixtures/backup/v1/` holds `<compression>-<encryption>.ketbak` for compression `none`, `gzip`, `zstd`
and encryption `none`, `keyring`, `passphrase`, `keyring+passphrase` (12 files), plus `zstd-none-noauth.ketbak`, an
unencrypted file with `auth: none` (an unkeyed header checksum). Passphrase: `correct horse battery staple`; keyring
recipient: the test keyring's kid `test`.

## Errors

| Code | Status | When |
|---|---|---|
| `backup_format_too_new` | 422 | `format_version` above the newest this Ket reads |
| `backup_format_unknown` | 422 | bad magic or a file shorter than the prefix, version 0 or in the reserved range, an unknown `flags` bit, `region_size` or `header_len` out of bounds |
| `backup_critical_unknown` | 422 | a `critical` field this reader does not know |
| `backup_schema_too_new` | 422 | the payload's app-DB or analytics schema is newer than this Ket's |
| `backup_key_failed` | 422 | no recipient opens the DEK |
| `backup_hash_mismatch` | 422 | the header MAC (or the `auth: none` header checksum) does not match, non-zero header padding, or `processedHash`, a chunk tag, `rawHash`, an entry hash or `manifestHash` differs |

## Worked example

The first bytes of `server/test/fixtures/backup/v1/none-none.ketbak` (unencrypted, uncompressed, `auth:
keyring:test`):

```text
00000000: 894b 424b 0d0a 1a0a 0001 0000 0001 0000  magic · format 1 · flags 0 · region_size 0x00010000
00000010: 0000 0360 f566 ec50 0384 8df5 f95a 09ed  header_len 0x360 = 864 · header_mac …
00000020: 4f72 6e1c eec4 0b8e 6f8e bca9 e7f4 1071  … header_mac …
00000030: 5bb6 d2e4 7b22 6175 7468 223a 226b 6579  … header_mac · {"auth":"key…
```

The header JSON (864 bytes, shortened):

```json
{"auth":"keyring:test","backupId":"bkp_01m8y3zz8qe57s34cb0jcy9n7v","compression":{"compAlgo":"none","compLevel":0,"compressed":false},…,"formatVersion":1,…,"processedSize":46396,"rawHash":"sha256:a3d1…3655",…}
```

The body at offset 65536 starts with the first frame, ENTRY_BEGIN of `app_db/projects`:

```text
01 000000c2 7b22636f646563223a22657466222c...   type 1 · len 194 · {"codec":"etf",...
```

## CLI

`ket backup inspect <file|url>` prints the header (no key; wrapped keys left out); a URL (`s3://`, `r2://`,
`hf://buckets/…`, `file://`) is read with one ranged GET of the header region. `ket backup verify <file>` checks the
header and `processedHash`; `--deep` also decrypts and checks every chunk, entry, the manifest and `rawHash`. The
passphrase comes from `KET_BACKUP_PASSPHRASE` (env or `KET_SECRETS_DIR`) or a hidden prompt. Exit codes: 0 ok,
1 any other failure (destination, I/O or permission errors), 2 usage or missing input, 3 verification mismatch, 4 key failure, 5 version refused. `--allow-dev-format` opens
reserved-range files written by a development build. The same checks are Ops: `backups.inspect` and `backups.verify`.
