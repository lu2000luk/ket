# KPK v1: packed wire format (normative)

This is the byte-level specification of KPK v1, the binary batch format of the Ket ingest endpoint `POST /i/v1/batch` (`Content-Type: application/vnd.ket.kpk`). It is the authoritative copy of `docs/plan/02-ingestion-and-data-model.md` §4. The golden vectors in [`vectors/`](vectors) are authoritative where this text and a vector disagree. How SDKs encode, queue and retry is in [SDK_SPEC.md](SDK_SPEC.md).

MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119. "Decoder" means the server (the `ket_wire` NIF behind `Ket.Wire.decode/1`) and the reference decoder `@ket/wire/decode`. Both behave exactly as described here.

## 1. Design

- A batch is self-contained: it holds every table its events reference. There is no state across batches, so any node can decode any retry.
- Strings, uuids, contexts and per-event-name key sets are stored once per batch and referenced by index.
- Compression is declared in the frame header, not in HTTP headers, so `navigator.sendBeacon` works.
- The header can be checked (dedup, rate limit, size) before the body is decompressed.

## 2. Primitive encodings

| Name | Encoding |
|---|---|
| `u8`, `u16le`, `u32le`, `u64le` | Fixed width, little-endian. |
| `uvarint` | Unsigned LEB128: 7 bits per byte, low group first, high bit = continuation. At most 10 bytes, and the 10th byte MUST be `0x00` or `0x01`. Non-minimal encodings (such as `80 00` for 0) are valid. |
| `svarint` | Zigzag, `(n << 1) ^ (n >> 63)`, then `uvarint`. Range i64. |
| `uuid` | 16 raw bytes, RFC 9562 network byte order. |
| `bytes(n)` | `n` raw bytes. |
| `ref` | `uvarint` optional reference: **0 = absent, k = table[k − 1]**. |
| index | `uvarint`, 0-based, required (schema index, key refs, value refs). |

## 3. Frame

The frame is the whole HTTP request body. The header is never compressed.

| Offset | Size | Field | Rules |
|---|---|---|---|
| 0 | 3 | magic | `4B 50 4B` ("KPK") |
| 3 | 1 | version | `01` |
| 4 | 1 | codec | `0` none, `1` deflate-raw (RFC 1951), `2` gzip (RFC 1952), `3` zstd (RFC 8878). `4` brotli (RFC 7932) is reserved. Every other value is unsupported. |
| 5 | 1 | flags | bit0 `DICT` (a u32 dictionary id follows the header; no dictionary exists in v1), bit1 `CRC` (a u32 CRC-32C of the uncompressed body follows), bit2 `RETRY` (this send is a resend; informational), bits 3–7 MUST be 0. |
| 6 | 2 | event_count | u16le, 1..1000, MUST equal the EVENTS count. |
| 8 | 16 | batch_id | UUIDv7, generated once per batch and never changed (§8). |
| 24 | 8 | sent_at_ms | u64le, client wall clock (epoch ms) at this send attempt. |
| 32 | 4 | body_len | u32le, uncompressed body length, ≤ 4 MiB (4,194,304). |
| 36 | 4 | dict_id | Present iff `DICT`. |
| 36 or 40 | 4 | crc32c | Present iff `CRC`: CRC-32C (Castagnoli, reflected, init and xorout `FFFFFFFF`, check value of `"123456789"` = `E3069283`) of the uncompressed body, u32le. |
| … | … | data | The body compressed with `codec`, to the end of the frame. |

A decoder checks the frame in this order and stops at the first failure:

1. Magic `KPK` with a version other than 1 → `unsupported_wire_version`. Fewer than 36 bytes, or another magic → `invalid_frame`.
2. A reserved flag bit → `invalid_frame`. `DICT` → `unsupported_dict` (no dictionaries are advertised). `CRC` without 4 more bytes → `invalid_frame`.
3. `event_count` 0 → `invalid_frame`; over 1000 → `batch_too_large`. `body_len` over 4 MiB → `body_too_large`.
4. Codec not in 0–3 → `unsupported_codec`. Codec 0: `data` MUST be exactly `body_len` bytes. Codecs 1–3: the decompressor MUST stop as soon as its output passes `body_len` (bomb guard), the output MUST be exactly `body_len` bytes, and the compressed stream MUST end at the last byte of `data`: trailing bytes, a further gzip member or a further zstd frame (even an empty or skippable one) are `invalid_frame`, as is a truncated or corrupt stream.
5. With `CRC`, a checksum mismatch → `invalid_frame`.
6. The body (§4–§7). Then `event_count` MUST equal the EVENTS count, else `invalid_frame`.

## 4. Body

```
Body    := base_ts:u64le  Section+
Section := type:u8  len:uvarint  payload:bytes(len)
```

`base_ts` is the smallest event `ts` in the batch (client clock, epoch ms). Sections appear in strictly ascending `type` order, each at most once. A section's payload MUST be consumed exactly (no trailing bytes), except for skipped extensions.

| Type | Name | Required | Payload |
|---|---|---|---|
| `0x01` | STRINGS | yes | `count:uvarint`, then `count × (len:uvarint, utf8:bytes(len))`. Each entry MUST be valid UTF-8. |
| `0x02` | UUIDS | no | `count:uvarint`, then `count × uuid`. |
| `0x03` | CONTEXTS | no | `count:uvarint`, then `count × Map`. |
| `0x04` | SCHEMAS | yes | `count:uvarint`, then `count × Schema` (§6). |
| `0x05` | EVENTS | yes | `count:uvarint`, then `count × Event` (§7). |
| `0x80` | SDK_STATS | no | One `Map` of SDK queue counters: `dropped`, `queue_len`, `retries`, `oldest_ms` (ints). |
| `0x81` | IDENTITY | no | `count:uvarint`, then `count × (app_user:index into STRINGS, token_len:uvarint, token:bytes(token_len))`. |
| `0x82–0xFF` | extension | no | Unknown: skipped by `len`. |
| `0x00`, `0x06–0x7F` | reserved | — | `unsupported_section`. |

A missing required section, a repeated or out-of-order section, or any count that cannot fit in the bytes left (every element is at least 1 byte; uuids 16, map entries 2) is `invalid_frame`.

**Table limits.** Beyond fitting in the body, these keep a decoder's allocation a small multiple of `body_len`. Past any of them the batch is `invalid_frame`, and a decoder checks each before it allocates for the table:

| Table | Limit |
|---|---|
| EVENTS count | equals the frame's `event_count` (1..1000), checked when the section header is read |
| STRINGS count | ≤ 65,536 |
| CONTEXTS count | ≤ `event_count` |
| IDENTITY count | ≤ `event_count` (hence ≤ 1000) |
| IDENTITY `token_len` | ≤ 4096 |

**IDENTITY.** Each entry carries a Ket user token (a short-lived HS256 JWS minted by the customer backend) for one `app_user_id`. A token is ASCII (a JWS compact serialization is base64url and dots): a decoder rejects a token with a byte over `0x7F` as `invalid_frame`. The edge verifies each token once per batch and marks every event whose `app_user` matches as `identity_verified`. The decoder returns the entries unverified. A server that does not know the section skips it and treats the batch as unverified, which is the safe default.

**SDK_STATS** feeds the `ket_ingest_sdk_dropped_total` metric. It is parsed like any `Map`, so malformed content fails the batch.

## 5. Values

```
Value := tag:u8  payload
Map   := count:uvarint  count × (key:index into STRINGS, Value)
```

| Tag | Type | Payload | JSON projection |
|---|---|---|---|
| `0x00` | null | — | `null` |
| `0x01` / `0x02` | false / true | — | `false` / `true` |
| `0x03` | int | `svarint` | integer |
| `0x04` | float | f64, 8 bytes LE | number (shortest round-trip form); NaN and ±Infinity → `null` with warning `non_finite_float` |
| `0x05` | string ref | index into STRINGS | string |
| `0x06` | inline string | `len:uvarint`, utf8 (MUST be valid UTF-8) | string |
| `0x07` | array | `n:uvarint`, `n × Value` | array |
| `0x08` | object | `Map` | object |
| `0x09` | timestamp | `svarint` ms relative to `base_ts` | string `YYYY-MM-DDTHH:MM:SS.mmmZ` (UTC, always 3 fraction digits); a time outside years 0000–9999 → `null` with warning `timestamp_out_of_range` |
| `0x0A` | uuid ref | index into UUIDS | lowercase canonical uuid string |
| `0x0B–0xFF` | reserved | — | `unsupported_value` |

**Typed schema fields** (§6) use the type numbers `0x03`–`0x0A` and write the payload without a tag byte, plus two field-only types: `0x10` bool (one byte, `00` false or `01` true; any other byte is `invalid_frame`) and `0xFF` any (a tagged `Value` follows). Field types `0x00`–`0x02`, `0x0B`–`0x0F` and `0x11`–`0xFE` are `unsupported_value`. Null is never a typed field: the encoder clears the field's presence bit instead.

**Depth.** A top-level map (event properties, `extra`, `set`, `set_once`, a context, SDK_STATS) is level 0. At most 8 arrays or objects may nest below it. A ninth level is `invalid_frame`. (Encoders replace deeper subtrees with their JSON text, SDK_SPEC.md §3.2.)

**Keys.** In a top-level map a repeated key keeps its first value; later writes of it are dropped. Nested objects keep every entry as written, so encoders MUST NOT repeat keys inside one object.

## 6. Schemas

```
Schema := name:index into STRINGS  nf:uvarint (≤ 64)  nf × (key:index into STRINGS, type:u8)
```

A schema names an event and the layout of its typed fields. Several schemas may share a name. `nf` over 64 is `invalid_frame`.

## 7. Event record

```
Event :=
  head:u8        bit0 HAS_UUID, bit1 HAS_EXTRA, bit2 HAS_SET, bit3 HAS_SET_ONCE,
                 bit4 HAS_UNSET, bit5 HAS_GROUPS; bits 6–7 MUST be 0
  schema:index   into SCHEMAS (the event name and field layout)
  ts_delta:uvarint   ms after base_ts; base_ts + ts_delta MUST fit in u64
  anon:ref       STRINGS: anonymous_id
  app_user:ref   STRINGS: app_user_id
  session:ref    UUIDS: session_id
  context:ref    CONTEXTS
  consent:u16le  consent bitmask at capture time (always present)
  [uuid:index]   iff HAS_UUID: into UUIDS; else derived (§8)
  presence:bytes(ceil(nf / 8))   bit i (LSB first within byte i / 8) set ⇒ field i present
  values         each present field in order, as its typed payload
  [extra:Map]    iff HAS_EXTRA: properties outside the schema
  [set:Map] [set_once:Map]       iff HAS_SET / HAS_SET_ONCE
  [unset: n:uvarint, n × key:index into STRINGS]          iff HAS_UNSET
  [groups: n:uvarint, n × (type:index, key:index)]        iff HAS_GROUPS, STRINGS
```

Presence bits past `nf` are ignored. Any trailing byte after the last event is `invalid_frame`.

**Consent bits** (bit meanings owned by docs/plan/06 §5.3.1): bit0 analytics, bit1 marketing, bit2 personalization, bit3 replay, bit4 ai_logging, bits 5–13 reserved (0), bit14 PRESENT (the SDK recorded a consent state; 0 means none, and the edge derives it from the environment's consent mode), bit15 cookieless (the SDK keeps no persistent identifiers). Consent is per event, so a change mid-batch applies exactly from the next event. The edge re-enforces it and stores it in `events.consent`.

**Properties.** An event's `properties` are, in this write order: the present schema fields, then `extra`, then the entries of its context whose keys are not already set. First write wins (§5), so event keys shadow context keys. A context's own repeated keys keep their first value.

**Distinct id.** An event with neither `anon` nor `app_user` is skipped with warning `missing_distinct_id`; it still counts for `event_count` and keeps its index for uuid derivation.

## 8. Idempotency

`batch_id` identifies a send unit. An SDK persists the encoded frame and retries it byte-identically; only `sent_at_ms` and the `RETRY` flag change, both outside the compressed body. The server dedups on `batch_id` before decompressing.

An event uuid that is not explicit is derived from the event time `T = base_ts + ts_delta` (u64, client clock), the batch id bytes `B` and the event's 0-based index `i` in EVENTS:

```
u[0..5]  = T as 48-bit big-endian (the low 48 bits)
u[6]     = 0x70 | (B[6] & 0x0F)        version 7
u[7]     = B[7]
u[8]     = 0x80 | (B[8] & 0x3F)        RFC 9562 variant
u[9..15] = B[9..15] XOR (i as 56-bit big-endian)
```

The result is unique within a batch, stable across retries and a valid UUIDv7. SDKs that persist events one by one and may re-batch them MUST send explicit uuids (`HAS_UUID`).

## 9. Decoder output and limits

The decoder returns, per batch: `base_ts`, the contexts as JSON objects, the events, the IDENTITY entries, the SDK_STATS map and warning counts. Per event: name, `ts` (`base_ts + ts_delta`, uncorrected), `anonymous_id`, `app_user_id`, `session_id`, context index, `consent`, uuid, and `properties`, `set`, `set_once` as JSON text, `unset` and `groups` (a list of `(type, key)`, in order). This is the logical event of 02 §2.1; it equals what the JSON endpoint produces for the same events.

**Edge value limits.** The server's decoder also applies the 02 §2.2 value limits as the JSON endpoint does, as warnings and never a batch failure: a string value over 64 KiB is cut at a UTF-8 boundary (`string_truncated`), a key over 200 bytes is dropped with its value, at any depth (`key_too_long`), and a top-level map keeps its first 512 keys (`properties_truncated`, once per map). These are server policy, not wire rules: a conforming decoder need not apply them and no vector depends on them. Depth (§5) and the output budget below stay wire rules: conforming encoders stringify deeper subtrees and drop events over 256 KiB (SDK_SPEC.md §2, §3.2), so only a non-conforming encoder ever sees those `invalid_frame`s.

**Output budget.** Repeated string refs make the output larger than the body by design. The JSON written for one event (properties + set + set_once), and for one context, MUST NOT exceed 256 KiB, and everything a batch writes MUST NOT exceed 64 × `body_len`. Past either, the whole batch is `invalid_frame`. SDKs drop events over 256 KiB before batching (SDK_SPEC.md §2). (The server first decodes a small batch on a normal scheduler with an 8 × `body_len` budget and retries once on a dirty scheduler with the full 64 ×; this is not observable except in latency.)

**Errors** (`Ket.Wire` atoms) and the response the edge sends (02 §5.3):

| Error | HTTP | SDK action |
|---|---|---|
| `invalid_frame`, `unsupported_section`, `unsupported_value`, `batch_too_large` | 400 | drop the batch |
| `unsupported_wire_version` | 400 | switch this client to JSON until the next capabilities refresh |
| `body_too_large` | 413 `payload_too_large` | split the batch |
| `unsupported_codec`, `unsupported_dict` | 415 | re-encode with codec 0 or 1, without a dictionary |

**Warnings** (`non_finite_float`, `timestamp_out_of_range`, `missing_distinct_id`) never fail a batch; they become ingestion warnings.

## 10. Versioning

- Additive changes (a new skippable section, a new key in a Map) need no version bump.
- A new value tag, a new critical section or a new head bit means KPK v2. The server supports versions N and N−1 for at least 12 months.
- `GET /i/v1/capabilities` lists the supported `kpk_versions`, `codecs` and `dict_ids`.

## 11. Worked example

Vector [`0001-basic`](vectors/0001-basic.json): a `$pageview` and a `signup_clicked` from one anonymous user in one session with one context, encoded by the canonical encoder (SDK_SPEC.md §3). 222 bytes; the equivalent minified JSON batch is about 540.

```
Header (36 B)
4b 50 4b | 01 | 00 | 00 | 02 00 | 01 9a a0 f1 2c 3d 7a 11 9b 22 33 44 55 66 77 88
 magic    ver codec flags count   batch_id
82 21 66 f8 a1 01 00 00 | ba 00 00 00
 sent_at_ms=1795168805250  body_len=186

Body (186 B)
00 0d 66 f8 a1 01 00 00                 base_ts = 1795168800000 (2026-11-20T10:00:00.000Z)
01 6b 0c                                STRINGS, 107 B, 12 entries:
   s0 "$pageview" s1 "$current_url" s2 "anon_7f3a" s3 "$os" s4 "macOS" s5 "$lib" s6 "web"
   s7 "https://ket.dev/pricing" s8 "signup_clicked" s9 "plan" s10 "seats" s11 "pro"
02 11 01 01 9a a0 f1 2c 3d 7e 4f 8a 5b 6c 7d 8e 9f a0 b1      UUIDS: [session]
03 08 01 02 03 05 04 05 05 06           CONTEXTS: [{s3: ref s4, s5: ref s6}]
04 0b 02 00 01 01 05 08 02 09 05 0a 03  SCHEMAS: [s0 {s1: strref}], [s8 {s9: strref, s10: int}]
05 19 02                                EVENTS, 25 B, 2 events:
   00 00 00 03 00 01 01 01 40 01 07     e0: head 0, schema 0, Δ0, anon s2, no app user, session u0,
                                            context c0, consent 0x4001, presence 1, url = s7
   00 01 dc 0b 03 00 01 01 01 40 03 0b 06
                                        e1: schema 1, Δ1500, …, presence 3, plan = s11, seats = 3
```

Consent `0x4001` is PRESENT | analytics. The derived uuids are `01a1f866-0d00-7a11-9b22-334455667788` and `01a1f866-12dc-7a11-9b22-334455667789`.

The plan's hand-built example (02 §4.11, with `seats` in `extra` and another table order) is vector [`0100-plan-example`](vectors/0100-plan-example.json). Both decode to the same events: decoders accept any table order and any valid split between schema fields and `extra`.
