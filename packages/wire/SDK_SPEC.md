# Ket SDK contract (normative)

Every Ket SDK (browser, Node, React Native, Android, iOS, Flutter, Go, Python, Elixir, JVM) follows this document. It expands `docs/plan/02-ingestion-and-data-model.md` §14.2 and §4.13. The byte format is [SPEC.md](SPEC.md); the shared test data is [`vectors/`](vectors) (§5).

MUST, SHOULD and MAY are used as in RFC 2119.

## 1. API surface

Names are camelCase in JS and idiomatic elsewhere.

- `init(key, { host, … })`. `host` is required in every SDK: there is no default Ket domain (OD-75). One host serves `/i` (ingest), `/c` (computed data) and `/ai` (AI proxy).
- Capture: `track`, `identify`, `alias`, `group`, `page` / `screen`, `setUserProperties`, `register` / `unregister` (super properties), `reset`.
- Consent: `optIn`, `optOut`, `hasOptedOut`, and per purpose (06 §5.3.2) `setConsent` / `consent.set(purposes, meta)`, `grantAll`, `denyAll`, the current state per purpose and a change listener. Every decision sends a `$consent` event (properties `purposes` {purpose: "granted" | "denied"}, `policy_version`, `banner_version`, `source`, `gpc`, `tcf`) even while analytics is denied (client SDKs then send it alone through `POST /i/v1/e`); revoking analytics deletes the stored identity, queue and session. Server SDKs take a per-event `consent` purposes map (sent as PRESENT plus the granted bits).
- Lifecycle: `flush`, `shutdown`, `debug(true)`.
- Other planes: `flags.*`, `computed.get`, `computed.subscribe`, `feedback.submit`, `ai.trackInteraction`, `captureException`.
- `beforeSend(event) => event | null` runs last, for redaction. Property sanitizers run before the event is persisted.

Call to event mapping (02 §2.1):

| Call | `event` | Payload |
|---|---|---|
| `track(name, props)` | `name` | `properties = props` |
| `identify(appUserId, set?, setOnce?)` | `$identify` | `app_user_id`; the previous `anonymous_id` is kept; `set` / `set_once` |
| `alias(newId, previousId)` | `$create_alias` | `properties.$previous_id` |
| `group(type, key, props)` | `$groupidentify` | `properties.$group_type`, `$group_key`, `set = props` |
| `page(props)` | `$pageview` | `$current_url`, `$title`, `$referrer` |
| `screen(name, props)` | `$screen` | `$screen_name` |
| `setUserProperties(set, setOnce, unset)` | `$set` | `set`, `set_once`, `unset` |

Names starting with `$` are reserved for built-in events.

## 2. The logical event and client-side limits

An SDK builds events in the JSON batch shape (02 §5.2), field names in snake_case: `event`, `ts` (epoch ms), `uuid?`, `anonymous_id`, `app_user_id`, `session_id` (canonical uuid; the `ses_` form is for display), `context`, `consent`, `properties`, `set`, `set_once`, `unset`, `groups` (type → key). The same object feeds the KPK encoder and the JSON fallback (`wire: "json"`).

At least one of `anonymous_id` or `app_user_id` MUST be set. Before an event is persisted the SDK applies the 02 §2.2 limits, so bad events never reach the network:

| Limit | Value | SDK action |
|---|---|---|
| Event name, distinct id, property key | 200 B UTF-8 | event dropped (name or id) / key dropped |
| String value | 64 KiB | truncated |
| Properties per event | 512 | extra keys dropped |
| Nesting depth | 8 below a top-level map | deeper subtree replaced by its JSON text (the encoder does this) |
| One event, encoded as JSON | 256 KiB | event dropped (the server rejects the whole batch otherwise, SPEC.md §9) |
| Events per batch | 1000 | split |
| Compressed body | 1 MiB; uncompressed 4 MiB | split |
| STRINGS entries per batch | 65,536 (SPEC.md §4) | split |
| IDENTITY token | 4096 bytes, ASCII (a JWT) | no entry; the user's events stay unverified |

Keys MUST NOT repeat inside one object. Dropped events count in `SDK_STATS.dropped`; every drop or truncation is logged in debug mode.

**Consent** (`consent` u16, SPEC.md §7). The SDK writes the consent state at capture time into every event: bit14 PRESENT once the user or the app has made a choice (0 with no recorded state), the purpose bits (analytics, marketing, personalization, replay, ai_logging), and bit15 when `cookieless` is on. A change applies from the next captured event. The SDK does not drop events for consent; the edge enforces it.

**Identity.** When the customer backend supplies a Ket user token for the current `app_user_id`, the SDK adds one `IDENTITY` entry per distinct identified user in the batch. Without one, events are stored as unverified.

## 3. Canonical encoder

KPK allows many valid encodings of the same events. For conformance (§5) every SDK encoder MUST produce the canonical encoding below, byte for byte. `@ket/wire`'s `encodeBody` is the reference implementation.

### 3.1 Tables

Strings, uuids, contexts and schemas are interned in first-use order while the events are encoded, in this order per event:

1. The schema (§3.3): if new, its name, then each field key.
2. `anonymous_id`, `app_user_id` (STRINGS), `session_id` (UUIDS).
3. The context (§3.4): if new, each entry's key then value.
4. An explicit `uuid` (UUIDS).
5. The field values in order, then `extra`, `set`, `set_once` (each entry's key then value, depth first), the `unset` keys, the `groups` pairs (type, then key).

After the last event: the `sdk_stats` keys, then each IDENTITY `app_user_id`.

UUIDS hold session ids, explicit event uuids and uuid values in one table, deduplicated on the lowercase string. STRINGS hold every key, name, id and table string value, deduplicated by exact string.

### 3.2 Values

Values are mapped under `JSON.stringify` semantics, so a decoded KPK event equals the same event sent as JSON:

| Input | Encoded as |
|---|---|
| object with `toJSON` (Date, …) | the result of `toJSON()`, then mapped again |
| `null`; NaN or ±Infinity | null (`0x00`) |
| boolean | false / true (`0x01` / `0x02`) |
| integer within ±(2^53 − 1), or a 64-bit integer type (JS `bigint`) | int (`0x03`); outside i64 is an error. Negative zero (`-0`, `-0.0`) is the int 0 (`JSON.stringify(-0)` is `0`) |
| any other number | float (`0x04`) |
| string matching `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$` (lowercase only) | uuid ref (`0x0A`) |
| string matching `^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$` that is a real date (re-formatting its time gives the same string) | timestamp (`0x09`) |
| other string, UTF-8 longer than 256 bytes | inline string (`0x06`) |
| a value that cannot be encoded: a cyclic structure, a throwing `toJSON` or getter, a `bigint` inside a depth-8 JSON text | dropped: the property is omitted (an array item becomes null) and counted, see below |
| other string | string ref (`0x05`) |
| array | array (`0x07`); `undefined` / function items become null |
| other object | object (`0x08`); entries in their iteration order, `undefined` / function values skipped |
| array or object at depth 8 or deeper (top-level map values are depth 0) | its `JSON.stringify` text, mapped as a string |

Every string (names, ids, keys, values, tokens) is made well-formed before it is interned or encoded: each lone UTF-16 surrogate becomes U+FFFD, in every SDK whose strings can hold one. Two keys of one object that are equal after that keep the first.

The encoder never throws for a value it cannot represent: it drops the property and counts it (`@ket/wire`: `encodeBody(batch, report)` fills `report.dropped_values`). The SDK logs each drop in debug mode and sends the count as `SDK_STATS.dropped_values` (a key older servers ignore). It throws only for a malformed event (`ts` not a non-negative integer, a bad uuid, an int outside i64), which the SDK rejects at capture time. Events are dropped by the SDK before batching (§2), never by the encoder.

Uuid and timestamp detection is lossless: their JSON projection is the same string. Languages with native uuid and instant types map those directly to `0x0A` and `0x09`. Integral floats (`2.0`) and integers are indistinguishable in JS, so vectors contain neither integral floats nor integer literals outside i64.

Map entries keep the input order. Languages whose maps are unordered MUST keep insertion order (vectors are written with the intended order and contain no integer-like keys). In JS, `Object.keys` lists array-index-like keys (`"1"`, `"42"`) first in ascending order, before the other keys in insertion order; the JS encoder writes that order, so a property set with such keys encodes to different bytes than the same set in another SDK. The decoded event is the same JSON object either way (key order is not significant); only the bytes differ, which is why vectors avoid such keys.

### 3.3 Schemas and extra

For each event, the top-level `properties` entries (after §3.2, `undefined` values skipped) are split in input order: the first 64 entries whose value is not null are schema **fields**; null entries and entries past the 64th go to `extra`. A field's type is its tag, with false/true written as `0x10` (bool). The schema is the tuple (event name, field keys and types in order); an existing equal schema is reused.

The batch holds at most 64 such schemas. An event whose schema is new when 64 already exist uses the zero-field schema of its name instead (created if needed, and allowed past 64) and writes all its properties to `extra` in input order.

Every field of a canonical schema is present, so presence bytes are all ones (`0xFF` per full byte, then `(1 << (nf mod 8)) − 1`).

### 3.3.1 Byte-level canon

- Every `uvarint` and `svarint` is minimal (no `80 00` style padding; decoders accept it, SPEC.md §2).
- IDENTITY entries are written in the order the SDK was given them (the order of first use in the batch), at most one per `app_user_id`, and only for users that have an event in the batch.
- Strings are well-formed (§3.2) before they are compared or written, and uuids are lowercased.
- A zigzag value outside ±2^51 is computed in 64-bit integer arithmetic. A JS encoder must not use float math there: `-(2^52 + 1)` once decoded as `+2^52` (vector `0014`).

### 3.4 Contexts

A context is encoded as a Map of its entries (§3.2, depth 0). Two contexts are the same table entry iff their encoded bytes are equal. An event without a context writes ref 0.

### 3.5 Event record and body

- `head`: `HAS_UUID` iff `uuid` is set, `HAS_EXTRA` iff `extra` is non-empty, `HAS_SET` / `HAS_SET_ONCE` / `HAS_UNSET` / `HAS_GROUPS` iff the field is present (not null or undefined), even when empty.
- `ts_delta` = `ts − base_ts`; `base_ts` = the smallest `ts`. `ts` MUST be a non-negative integer.
- `consent` = the event's value, 0 when absent.
- Sections in order: STRINGS; UUIDS and CONTEXTS only when non-empty; SCHEMAS; EVENTS; SDK_STATS iff the batch carries stats; IDENTITY iff it has at least one entry.

### 3.6 Frame

`event_count` = the number of events, `body_len` = the uncompressed body length, flags `CRC` only when asked for (server SDKs MAY set it; TLS already checksums), `RETRY` on resends. The header is byte-for-byte determined by these fields, whatever the compressor.

Codec choice: the browser uses deflate-raw via `CompressionStream` (codec 1), server SDKs zstd (codec 3) or deflate-raw, and any SDK MAY send codec 0 for bodies under 4 KiB (uncompressed KPK is already smaller than gzipped JSON). On a 415 the SDK re-encodes with codec 0 or 1.

## 4. Queue, transport and retry

These rules are mandatory (02 §4.13).

- **Persist on capture.** `track` writes to a durable queue: IndexedDB with a localStorage fallback in the browser, SQLite or an append-only file on mobile, memory on servers (a file optionally).
- **Batch triggers.** 20 events or 10 s (browser), 50 events or 30 s (mobile), 500 events or 1 s (server); also `flush()` and page hide / app background. Timers pause while offline (browser `navigator.onLine`, mobile reachability).
- **Freeze the batch.** Once formed, a batch is encoded, given a UUIDv7 `batch_id`, and persisted as frame bytes. It is never re-batched. A retry patches only `sent_at_ms` and the `RETRY` flag in place (`markRetry`), never recompresses.
- **Keep the events with the frame.** The SDK persists the logical events (§2) of a frozen batch next to its frame, or can re-derive them from it, until the batch is acknowledged or dropped. The responses below need them: a 413 split, a 415 re-encode and a 400 `unsupported_wire_version` fallback to JSON all rebuild the batch. A re-encode or a JSON fallback keeps the original `batch_id` and writes every event's derived uuid (SPEC.md §8, from the original `batch_id` and the event's index) as an explicit `uuid`, so the server dedups it against a send that already got through.
- **Atomic freeze (browser).** Moving events from the queue into a frame, and deleting them from the queue, happens in one IndexedDB transaction: a crash leaves each event in the queue or in the frame, never in both and never in neither. With the localStorage or memory fallback no such transaction exists, so explicit uuids are mandatory there (next rule).
- **One sender per origin (browser).** Tabs share the queue, so one tab sends at a time: take a Web Locks API lock (`navigator.locks.request`, named per key, `ifAvailable`) around the send loop, and let the holder drain every tab's frames. Without Web Locks each tab sends only its own queue, with explicit uuids.
- **Explicit uuids.** SDKs that persist events one by one and may re-batch them after a crash (mobile), and the browser SDK on its localStorage, memory or no-Web-Locks fallbacks, MUST set `uuid` on every event. Otherwise the browser SDK relies on derived uuids.
- **One request in flight** per SDK instance (ordering and battery); server SDKs up to 4.
- **Retry** with full-jitter exponential backoff, base 1 s, cap 5 min, honoring `Retry-After`, while the batch is younger than 7 days; then drop it and count its events in `SDK_STATS.dropped`. Retryable: 404, 405, 408, 421, 429, every 5xx and network errors (a misrouted proxy or a deploy in progress can answer 404, 405 or 421 for a while). Every other 4xx drops the batch. A batch that keeps failing blocks the ones behind it (head-of-line order: one request in flight, oldest first), and the 7-day cap still applies to it.
- **Responses** (02 §5.3):

| Status | Action |
|---|---|
| 200 | done (also when `duplicate: true`); a changed `cfg_version` triggers a flag refetch |
| 404, 405, 408, 421, 429, 5xx, network error | retry |
| 413 | a batch of 2 or more events: split in two, each half gets a new `batch_id` and explicit uuids (the original derived ones), so dedup holds. A single event: drop it and count it in `SDK_STATS.dropped` (no loop) |
| 415 | re-encode with codec 0 or 1 (same `batch_id`, explicit uuids) |
| 400 `unsupported_wire_version` | switch to JSON until the next `GET /i/v1/capabilities` refresh; this batch is resent as JSON (same `batch_id`, explicit uuids) |
| other 400 / 4xx | drop, log, and count in `SDK_STATS.dropped` |
| 401 / 403 | pause sending for 1 h |

- **Caps.** 10k events / 5 MB persisted (browser), 50k / 20 MB (mobile). On overflow drop the oldest and count them.
- **Page unload.** `fetch(…, { keepalive: true })` has a 64 KiB in-flight cap, so beacon batches are capped at 60 KB compressed; `navigator.sendBeacon` (key in `?k=`) is the fallback. Unsent batches stay persisted for the next load.
- **Auth.** `Authorization: Bearer ket_pk_…`, or `?k=ket_pk_…` for `sendBeacon`. `Content-Type: application/vnd.ket.kpk`; no `Content-Encoding`.
- **SDK_STATS** carries `dropped`, `retries` (and `dropped_values`, §3.2) as deltas, never running totals: what accumulated since the previous frame was frozen, which with one request in flight is since the last acknowledged frame. The delta is part of the frame's bytes, so a retry repeats it unchanged and the server, deduping on `batch_id`, counts it once; a frame dropped without an acknowledgment gives its delta back to the counters. `queue_len` and `oldest_ms` (age of the oldest queued event) are gauges read when the frame is frozen. An SDK SHOULD attach SDK_STATS whenever a counter is non-zero.

## 5. Conformance and golden vectors

Every SDK runs the vectors in CI: it encodes every `encode` vector and compares the frame with its `.kpk` byte for byte, and, where it has a decoder (test-only), decodes every `.kpk` and compares with `expected` or `error`. It also runs the behavioral suite against the mock edge (`bench/mock-edge`): retry on 503, split on 413, stop on 401, `Retry-After`, dedup across retries (byte-identical body), offline persistence across a restart.

### 5.1 Vector files

Each vector is a pair `NNNN-name.json` + `NNNN-name.kpk` (the raw frame). `0001`–`0099` are encode vectors, `0100`–`0199` decode-only, `0200`+ reject; crashes found by fuzzing become regression vectors in `vectors/fuzz/`. The JSON has:

| Key | In | Meaning |
|---|---|---|
| `name`, `description` | all | |
| `kind` | all | `encode`, `decode` or `reject` |
| `frame` | encode | `codec`, `batch_id`, `sent_at_ms`, `crc`, `retry`: the frame options |
| `input` | encode | `{ events: [event…], identity?: [{app_user_id, token}], sdk_stats?: {…} }`, events as in §2 |
| `expected` | encode, decode | the decoded batch (below) |
| `error` | reject | the error code (SPEC.md §9) |

`expected` = `{ batch_id, sent_at_ms, retry, base_ts, contexts: [object…], events: [event…], identity: [{app_user_id, token}], sdk_stats: object | null, warnings: {code: count} }`, each event `{ event, ts, uuid, anonymous_id, app_user_id, session_id, context: index | null, consent, properties, set, set_once, unset: [key…], groups: [[type, key]…] }` with `null` for absent values. `properties` include the merged context. Compare `properties`, `set` and `set_once` as JSON values, not text (key order and float formatting are free).

Numbers: an integer literal is an int and MAY exceed 2^53 (parse it as i64; the JS tests use `JSON.parse` source access to get a `bigint`); a literal with `.` or an exponent is a float.

To check an encode vector with a compressed codec, decompress the `.kpk` data (after the 36- or 40-byte header) and compare it with the encoder's body; the frame itself is then compared with the stored compressed data in place of the SDK's own compressor output, because compressors differ.

### 5.2 Running them

- `@ket/wire`: `pnpm --filter @ket/wire test` (encoder and reference decoder).
- Server: `mix test test/ket/wire_test.exs` (the NIF; on Windows `MIX_ENV=test scripts/dmix test test/ket/wire_test.exs`).
- Regenerate after a format or encoder change: `pnpm --filter @ket/wire gen-vectors`, then review the diff. Encode vectors come from the canonical encoder, decode and reject vectors from `scripts/gen_vectors.ts`, and every `expected` is the reference decoder's output, cross-checked by the NIF suite.

### 5.3 `@ket/wire` API

```ts
encodeBody(batch: KpkBatch, report?: EncodeReport): Uint8Array // canonical body, §3; report.dropped_values
encodeFrame(body: Uint8Array, o: FrameOptions): Uint8Array  // header + body (codec 0) or o.data (codecs 1-3, required)
markRetry(frame: Uint8Array, sentAt: number): void          // in place: sent_at_ms, RETRY
compress(body, "deflate-raw" | "gzip"): Promise<Uint8Array> // CompressionStream
crc32c(data: Uint8Array): number
uuidBytes(uuid: string): Uint8Array
CODEC_*, CONSENT_* constants; types KpkEvent, KpkBatch, FrameOptions, Codec, Props
// test-only, "@ket/wire/decode":
decodeFrame(frame, decompress?): Decoded                    // throws KpkError { code }
                                                            // decompress must be strict: scripts/decompress.ts
decodeBody(body, batchId, expectedEvents?), deriveUuid(ts, batchId, index), uuidString(bytes)
```

## 6. Decoder rulings SDKs can rely on

These close the points 02 §4 leaves open (spike S4) and are enforced by the vectors:

1. Depth: top-level maps are level 0; at most 8 nested arrays or objects below them; deeper is `invalid_frame` (`0103`, `0241`).
2. Schema field types are `0x03`–`0x0A`, `0x10` and `0xFF`; null, false and true are not field types (`0237`).
3. In a top-level map the first write of a key wins; the write order is schema fields, `extra`, then context (`0101`, `0104`).
4. Presence bits past `nf` are ignored; section type `0x00` is reserved-critical (`0101`, `0231`).
5. Timestamps outside years 0000–9999 and non-finite floats become `null` with a warning (`0102`).
6. An event with no distinct id is skipped with a warning and keeps its index for uuid derivation (`0013`).
7. Output budget: 256 KiB of JSON per event or context and 64 × `body_len` per batch, else `invalid_frame` (`0249`).
8. Malformed `SDK_STATS` or `IDENTITY` fails the batch like any other section (`0247`, `0250`–`0254`).
9. A compressed stream must end exactly at the end of the data and yield exactly `body_len` bytes: trailing bytes, a second gzip member or zstd frame (even an empty one) and a short stream are `invalid_frame` (`0290`–`0301`).
10. Table limits: STRINGS ≤ 65,536, CONTEXTS and IDENTITY ≤ `event_count`, IDENTITY token ≤ 4096 bytes and ASCII, EVENTS count = the header's `event_count` (`0210`, `0281`–`0286`).
