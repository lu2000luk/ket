/**
 * KPK v1 encoder (SPEC.md), used by the Ket JS SDKs. Zero dependencies; every export is
 * tree-shakeable. `encodeBody` is the canonical encoder of SDK_SPEC.md §3: its codec-0 output
 * is byte-identical to the golden vectors.
 */

export type Codec = 0 | 1 | 2 | 3;
export const CODEC_NONE = 0;
export const CODEC_DEFLATE_RAW = 1;
export const CODEC_GZIP = 2;
export const CODEC_ZSTD = 3;

/** Per-event `consent` bits (SPEC.md §7). */
export const CONSENT_ANALYTICS = 0x0001;
export const CONSENT_MARKETING = 0x0002;
export const CONSENT_PERSONALIZATION = 0x0004;
export const CONSENT_REPLAY = 0x0008;
export const CONSENT_AI_LOGGING = 0x0010;
export const CONSENT_PRESENT = 0x4000;
export const CONSENT_COOKIELESS = 0x8000;

export type Props = Record<string, unknown>;

/** A logical event, in the field names of the JSON batch shape (02 §5.2). */
export interface KpkEvent {
  event: string;
  /** Epoch ms (integer, client clock). */
  ts: number;
  /** Explicit uuid (SDKs that persist events one by one); else the server derives it. */
  uuid?: string | null;
  anonymous_id?: string | null;
  app_user_id?: string | null;
  /** Canonical uuid string (the SDK strips `ses_`). */
  session_id?: string | null;
  context?: Props | null;
  /** u16 consent bitmask at capture time; 0 = no recorded state. */
  consent?: number;
  properties?: Props | null;
  set?: Props | null;
  set_once?: Props | null;
  unset?: string[] | null;
  groups?: Record<string, string> | null;
}

export interface KpkBatch {
  events: KpkEvent[];
  /** `0x81 IDENTITY`: a Ket user token per identified user in the batch. */
  identity?: { app_user_id: string; token: string }[];
  /** `0x80 SDK_STATS`, e.g. `{ dropped, queue_len, retries, oldest_ms }`. */
  sdk_stats?: Record<string, number>;
}

export interface FrameOptions {
  /** UUIDv7, generated once per batch and kept on every retry. */
  batchId: string;
  /** Client wall clock at this send attempt (epoch ms). */
  sentAt: number;
  /** `batch.events.length`, 1..1000. */
  eventCount: number;
  codec?: Codec;
  /** The body compressed with `codec`; required unless the codec is 0 (which sends the body). */
  data?: Uint8Array;
  /** Append a CRC-32C of the uncompressed body. */
  crc?: boolean;
  retry?: boolean;
}

const NULL = 0x00;
const FALSE = 0x01;
const TRUE = 0x02;
const INT = 0x03;
const FLOAT = 0x04;
const STR = 0x05;
const INLINE = 0x06;
const ARRAY = 0x07;
const OBJECT = 0x08;
const TS = 0x09;
const UUID = 0x0a;
const BOOL = 0x10;

const MAX_FIELDS = 64;
const MAX_SCHEMAS = 64;
const MAX_DEPTH = 8;
const INLINE_OVER = 256;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const TS_RE = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/;
const I64_MIN = -0x8000000000000000n;
const I64_MAX = 0x7fffffffffffffffn;
const te = new TextEncoder();
// Lone surrogates become U+FFFD before anything is interned or encoded (SDK_SPEC.md §3.2).
const LONE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g;
const wf = (s: string) => s.replace(LONE, "�");
/** Values the encoder could not represent and left out; reset by every `encodeBody` call. */
let dropped = 0;

type Out = number[];
// biome-ignore lint/suspicious/noExplicitAny: the payload's type follows the tag
type Norm = [tag: number, v: any];

const push = (o: Out, b: ArrayLike<number>) => {
  for (let i = 0; i < b.length; i++) o.push(b[i]);
};

const uv = (o: Out, n: number) => {
  while (n > 127) {
    o.push((n % 128) + 128);
    n = Math.floor(n / 128);
  }
  o.push(n);
};

const sv = (o: Out, n: number | bigint) => {
  // Zigzag doubles the magnitude: past 2^51 the float math is no longer exact, so use BigInt.
  if (typeof n === "number" && Math.abs(n) <= 2 ** 51) return uv(o, n < 0 ? -2 * n - 1 : 2 * n);
  n = BigInt(n);
  if (n < I64_MIN || n > I64_MAX) throw new RangeError("KPK int out of i64 range");
  let z = n < 0n ? -2n * n - 1n : 2n * n;
  while (z > 127n) {
    o.push(Number(z & 127n) | 128);
    z >>= 7n;
  }
  o.push(Number(z));
};

const u64 = (o: Out, n: number) => {
  for (let i = 0; i < 8; i++) {
    o.push(n % 256);
    n = Math.floor(n / 256);
  }
};

/** A value's tag and payload under JSON.stringify semantics (SDK_SPEC.md §3.2). */
const norm = (v: unknown, depth: number): Norm | undefined => {
  try {
    return norm1(v, depth);
  } catch {
    // A throwing `toJSON` or getter, a cyclic structure, a bigint inside a depth-8 JSON text.
    dropped++;
    return undefined;
  }
};

const norm1 = (v: unknown, depth: number): Norm | undefined => {
  if (v !== null && typeof v === "object" && typeof (v as Date).toJSON === "function")
    v = (v as Date).toJSON();
  switch (typeof v) {
    case "boolean":
      return [v ? TRUE : FALSE, v];
    case "number":
      return [Number.isSafeInteger(v) ? INT : Number.isFinite(v) ? FLOAT : NULL, v];
    case "bigint":
      return [INT, v];
    case "string": {
      const w = wf(v);
      if (w.length === 36 && UUID_RE.test(w)) return [UUID, w];
      if (w.length === 24 && TS_RE.test(w)) {
        const t = Date.parse(w);
        if (!Number.isNaN(t) && new Date(t).toISOString() === w) return [TS, t];
      }
      if (w.length > INLINE_OVER / 3) {
        const b = te.encode(w);
        if (b.length > INLINE_OVER) return [INLINE, b];
      }
      return [STR, w];
    }
    case "object":
      if (v === null) return [NULL, v];
      if (depth >= MAX_DEPTH) return norm1(JSON.stringify(v), depth);
      return [Array.isArray(v) ? ARRAY : OBJECT, v];
  }
  return undefined;
};

const entries = (obj: Props, depth: number): [string, Norm][] => {
  const out: [string, Norm][] = [];
  const seen = new Set<string>();
  for (const key of Object.keys(obj)) {
    const k = wf(key);
    if (seen.has(k)) continue; // two keys equal after U+FFFD replacement: the first wins
    const n = norm(obj[key], depth);
    if (n) {
      seen.add(k);
      out.push([k, n]);
    }
  }
  return out;
};

export const uuidBytes = (s: string): Uint8Array => {
  const h = s.toLowerCase();
  if (!UUID_RE.test(h)) throw new TypeError(`KPK: not a uuid: ${s}`);
  const b = new Uint8Array(16);
  const hex = h.replace(/-/g, "");
  for (let i = 0; i < 16; i++) b[i] = parseInt(hex.slice(2 * i, 2 * i + 2), 16);
  return b;
};

type Table<K> = { map: Map<K, number>; list: K[] };
const table = <K>(): Table<K> => ({ map: new Map(), list: [] });
const intern = <K>(t: Table<K>, k: K): number => {
  let i = t.map.get(k);
  if (i === undefined) {
    i = t.list.length;
    t.map.set(k, i);
    t.list.push(k);
  }
  return i;
};

const section = (o: Out, type: number, payload: Out) => {
  o.push(type);
  uv(o, payload.length);
  push(o, payload);
};

/** What `encodeBody` left out because it could not be represented (SDK_SPEC.md §3.2). */
export interface EncodeReport {
  /** Property values dropped (cyclic, a throwing `toJSON`, a bigint inside a depth-8 JSON text). */
  dropped_values: number;
}

/**
 * The uncompressed KPK body (SPEC.md §4), canonical encoding (SDK_SPEC.md §3). It throws only for
 * a malformed event (bad `ts`, uuid or consent, an int outside i64); a value it cannot encode is
 * dropped, and counted in `report.dropped_values` for the SDK's `SDK_STATS` and debug log.
 */
export function encodeBody(batch: KpkBatch, report?: EncodeReport): Uint8Array {
  dropped = 0;
  const { events } = batch;
  let base = Infinity;
  for (const e of events) {
    if (!Number.isSafeInteger(e.ts) || e.ts < 0) throw new RangeError("KPK: bad ts");
    base = Math.min(base, e.ts);
  }
  const strs = table<string>();
  const uuids = table<string>();
  const ctxs = table<string>();
  const ctxBytes: Out[] = [];
  const schemas = table<string>();
  const schemaBytes: Out[] = [];
  const str = (s: string) => intern(strs, wf(s));
  // Validated when the UUIDS section is written.
  const uuid = (s: string) => intern(uuids, s.toLowerCase());

  const payload = (o: Out, [tag, v]: Norm, depth: number) => {
    switch (tag) {
      case INT:
        return sv(o, v);
      case FLOAT: {
        const f = new DataView(new ArrayBuffer(8));
        f.setFloat64(0, v, true);
        return push(o, new Uint8Array(f.buffer));
      }
      case STR:
        return uv(o, str(v));
      case INLINE:
        uv(o, v.length);
        return push(o, v);
      case ARRAY: {
        const items = Array.from(v as unknown[], (x): Norm => norm(x, depth + 1) ?? [NULL, null]);
        uv(o, items.length);
        for (const n of items) {
          o.push(n[0]);
          payload(o, n, depth + 1);
        }
        return;
      }
      case OBJECT:
        return map(o, entries(v, depth + 1), depth + 1);
      case TS:
        return sv(o, v - base);
      case UUID:
        return uv(o, uuid(v));
      case BOOL:
        return o.push(v ? 1 : 0);
    }
  };
  const map = (o: Out, es: [string, Norm][], depth: number) => {
    uv(o, es.length);
    for (const [k, n] of es) {
      uv(o, str(k));
      o.push(n[0]);
      payload(o, n, depth);
    }
  };
  const optStr = (o: Out, s: string | null | undefined) => uv(o, s == null ? 0 : str(s) + 1);

  const ev: Out = [];
  for (const e of events) {
    const name = wf(e.event);
    const props = e.properties ? entries(e.properties, 0) : [];
    let fields: [string, Norm][] = [];
    let extra: [string, Norm][] = [];
    for (const p of props)
      (p[1][0] !== NULL && fields.length < MAX_FIELDS ? fields : extra).push(p);
    const type = (n: Norm) => (n[0] === TRUE || n[0] === FALSE ? BOOL : n[0]);
    const key = (fs: [string, Norm][]) =>
      JSON.stringify([name, ...fs.map((f) => [f[0], type(f[1])])]);
    let sk = key(fields);
    if (!schemas.map.has(sk) && schemas.list.length >= MAX_SCHEMAS) {
      fields = [];
      extra = props;
      sk = key(fields);
    }
    if (!schemas.map.has(sk)) {
      const s: Out = [];
      uv(s, str(name));
      uv(s, fields.length);
      for (const [k, n] of fields) {
        uv(s, str(k));
        s.push(type(n));
      }
      schemaBytes.push(s);
    }
    const schema = intern(schemas, sk);

    ev.push(
      (e.uuid != null ? 1 : 0) |
        (extra.length ? 2 : 0) |
        (e.set != null ? 4 : 0) |
        (e.set_once != null ? 8 : 0) |
        (e.unset != null ? 16 : 0) |
        (e.groups != null ? 32 : 0),
    );
    uv(ev, schema);
    uv(ev, e.ts - base);
    optStr(ev, e.anonymous_id);
    optStr(ev, e.app_user_id);
    uv(ev, e.session_id == null ? 0 : uuid(e.session_id) + 1);
    if (e.context == null) ev.push(0);
    else {
      const c: Out = [];
      map(c, entries(e.context, 0), 0);
      const ck = c.join();
      if (!ctxs.map.has(ck)) ctxBytes.push(c);
      uv(ev, intern(ctxs, ck) + 1);
    }
    const consent = e.consent ?? 0;
    ev.push(consent & 255, (consent >> 8) & 255);
    if (e.uuid != null) uv(ev, uuid(e.uuid));
    for (let i = 0; i < fields.length; i += 8) ev.push((1 << Math.min(fields.length - i, 8)) - 1);
    for (const [, n] of fields) payload(ev, [type(n), n[1]], 0);
    if (extra.length) map(ev, extra, 0);
    if (e.set != null) map(ev, entries(e.set, 0), 0);
    if (e.set_once != null) map(ev, entries(e.set_once, 0), 0);
    if (e.unset != null) {
      uv(ev, e.unset.length);
      for (const k of e.unset) uv(ev, str(k));
    }
    if (e.groups != null) {
      const gs = Object.entries(e.groups);
      uv(ev, gs.length);
      for (const [t, k] of gs) {
        uv(ev, str(t));
        uv(ev, str(k));
      }
    }
  }

  const stats: Out = [];
  if (batch.sdk_stats) map(stats, entries(batch.sdk_stats, 0), 0);
  const ids: Out = [];
  if (batch.identity?.length) {
    uv(ids, batch.identity.length);
    for (const { app_user_id, token } of batch.identity) {
      uv(ids, str(app_user_id));
      const t = te.encode(token);
      uv(ids, t.length);
      push(ids, t);
    }
  }

  const body: Out = [];
  u64(body, events.length ? base : 0);
  const s: Out = [];
  uv(s, strs.list.length);
  for (const x of strs.list) {
    const b = te.encode(x);
    uv(s, b.length);
    push(s, b);
  }
  section(body, 0x01, s);
  if (uuids.list.length) {
    const u: Out = [];
    uv(u, uuids.list.length);
    for (const x of uuids.list) push(u, uuidBytes(x));
    section(body, 0x02, u);
  }
  const list = (type: number, items: Out[]) => {
    const p: Out = [];
    uv(p, items.length);
    for (const x of items) push(p, x);
    section(body, type, p);
  };
  if (ctxBytes.length) list(0x03, ctxBytes);
  list(0x04, schemaBytes);
  const evs: Out = [];
  uv(evs, events.length);
  push(evs, ev);
  section(body, 0x05, evs);
  if (batch.sdk_stats) section(body, 0x80, stats);
  if (ids.length) section(body, 0x81, ids);
  if (report) report.dropped_values = dropped;
  return Uint8Array.from(body);
}

const setU64 = (v: DataView, at: number, n: number) => {
  v.setUint32(at, n % 2 ** 32, true);
  v.setUint32(at + 4, Math.floor(n / 2 ** 32), true);
};

/**
 * The frame (SPEC.md §3): header plus `data` (the body, or the body compressed with `codec`).
 * `eventCount` MUST equal the number of events `body` was encoded from (`batch.events.length`);
 * this function has only the bytes and cannot check it, the server answers `invalid_frame`.
 * Codec 0 always sends `body` itself.
 */
export function encodeFrame(body: Uint8Array, o: FrameOptions): Uint8Array {
  if (!(o.eventCount >= 1 && o.eventCount <= 1000)) throw new RangeError("KPK: 1..1000 events");
  if (body.length > 4 * 1024 * 1024) throw new RangeError("KPK: body over 4 MiB");
  const codec = o.codec ?? 0;
  if (!(codec >= 0 && codec <= 3 && Number.isInteger(codec)))
    throw new RangeError("KPK: bad codec");
  // The caller compresses (the platform's compressor differs): a codec needs its data.
  if (codec !== 0 && !o.data) throw new TypeError("KPK: codec without compressed data");
  const data = codec === 0 ? body : (o.data as Uint8Array);
  const at = o.crc ? 40 : 36;
  const f = new Uint8Array(at + data.length);
  const v = new DataView(f.buffer);
  f.set([0x4b, 0x50, 0x4b, 1, codec, (o.crc ? 2 : 0) | (o.retry ? 4 : 0)]);
  v.setUint16(6, o.eventCount, true);
  f.set(uuidBytes(o.batchId), 8);
  setU64(v, 24, o.sentAt);
  v.setUint32(32, body.length, true);
  if (o.crc) v.setUint32(36, crc32c(body), true);
  f.set(data, at);
  return f;
}

/** Prepares a persisted frame for a resend in place: new `sent_at_ms`, `RETRY` set (SPEC.md §8). */
export function markRetry(frame: Uint8Array, sentAt: number): void {
  frame[5] |= 4;
  setU64(new DataView(frame.buffer, frame.byteOffset, frame.byteLength), 24, sentAt);
}

let crcTable: Int32Array | undefined;

/** CRC-32C (Castagnoli), as the `CRC` frame flag uses. */
export function crc32c(data: Uint8Array): number {
  if (!crcTable) {
    crcTable = new Int32Array(256);
    for (let i = 0; i < 256; i++) {
      let c = i;
      for (let k = 0; k < 8; k++) c = c & 1 ? (c >>> 1) ^ 0x82f63b78 : c >>> 1;
      crcTable[i] = c;
    }
  }
  let c = -1;
  for (let i = 0; i < data.length; i++) c = crcTable[(c ^ data[i]) & 255] ^ (c >>> 8);
  return ~c >>> 0;
}

/** Compresses a body with the platform's CompressionStream (codec 1 or 2; zstd is Node-only). */
export async function compress(
  body: Uint8Array,
  format: "deflate-raw" | "gzip",
): Promise<Uint8Array> {
  const stream = new Blob([body as Uint8Array<ArrayBuffer>])
    .stream()
    .pipeThrough(new CompressionStream(format));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}
