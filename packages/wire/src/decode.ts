/**
 * KPK v1 reference decoder (SPEC.md), for tests and differential fuzzing only: it mirrors the
 * `ket_wire` NIF and `Ket.Wire.decode/1`, including their check order, and returns the shape of
 * a golden vector's `expected` (SDK_SPEC.md §5). Clarity over speed.
 */

import { crc32c } from "./index.ts";

export type Json = null | boolean | number | bigint | string | Json[] | { [k: string]: Json };

export interface DecodedEvent {
  event: string;
  ts: number;
  uuid: string;
  anonymous_id: string | null;
  app_user_id: string | null;
  session_id: string | null;
  /** Index into `contexts`, already merged under `properties`. */
  context: number | null;
  consent: number;
  properties: { [k: string]: Json };
  set: { [k: string]: Json } | null;
  set_once: { [k: string]: Json } | null;
  unset: string[];
  groups: [string, string][];
}

export interface Decoded {
  batch_id: string;
  sent_at_ms: number;
  retry: boolean;
  base_ts: number;
  contexts: { [k: string]: Json }[];
  events: DecodedEvent[];
  identity: { app_user_id: string; token: string }[];
  sdk_stats: { [k: string]: Json } | null;
  warnings: Record<string, number>;
}

export class KpkError extends Error {
  code: string;
  constructor(code: string) {
    super(code);
    this.code = code;
  }
}

/**
 * Decompresses `data` to exactly `bodyLen` bytes or throws (codecs 1–3). It MUST also throw when
 * the compressed stream does not end at the last byte of `data` (trailing bytes, a further gzip
 * member or zstd frame, SPEC.md §3); `scripts/decompress.ts` is the strict implementation.
 */
export type Decompress = (codec: number, data: Uint8Array, bodyLen: number) => Uint8Array;

const MAX_EVENT_JSON = 256 * 1024;
const I64_MAX = 0x7fffffffffffffffn;
const OUTPUT_PER_BODY_BYTE = 64;
// SPEC.md §4: table caps.
const MAX_STRINGS = 65536;
const MAX_TOKEN = 4096;
const MAX_EVENTS = 1000;
const fail = (code = "invalid_frame"): never => {
  throw new KpkError(code);
};
const utf8 = new TextDecoder("utf-8", { fatal: true });
const text = (b: Uint8Array) => {
  try {
    return utf8.decode(b);
  } catch {
    return fail();
  }
};
const num = (n: bigint): number | bigint =>
  n >= BigInt(Number.MIN_SAFE_INTEGER) && n <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(n) : n;
const hex = (b: Uint8Array) => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
export const uuidString = (b: Uint8Array) =>
  hex(b).replace(/^(.{8})(.{4})(.{4})(.{4})/, "$1-$2-$3-$4-");
const put = (o: { [k: string]: Json }, k: string, v: Json) =>
  Object.defineProperty(o, k, { value: v, enumerable: true, writable: true, configurable: true });
const jsonLen = (v: unknown) =>
  new TextEncoder().encode(
    JSON.stringify(v, (_, x) => (typeof x === "bigint" ? Number(x) : x)) ?? "",
  ).length;

class Reader {
  b: Uint8Array;
  p = 0;
  constructor(b: Uint8Array) {
    this.b = b;
  }
  get left() {
    return this.b.length - this.p;
  }
  u8() {
    if (this.p >= this.b.length) fail();
    return this.b[this.p++];
  }
  bytes(n: number) {
    if (n > this.left) fail();
    this.p += n;
    return this.b.subarray(this.p - n, this.p);
  }
  le(n: number) {
    let v = 0n;
    const b = this.bytes(n);
    for (let i = n - 1; i >= 0; i--) v = (v << 8n) | BigInt(b[i]);
    return v;
  }
  uvarint() {
    let v = 0n;
    for (let shift = 0n; shift < 70n; shift += 7n) {
      const b = this.u8();
      if (shift === 63n && b > 1) fail();
      v |= BigInt(b & 0x7f) << shift;
      if (!(b & 0x80)) return v;
    }
    return fail();
  }
  svarint() {
    const u = this.uvarint();
    return (u >> 1n) ^ -(u & 1n);
  }
  index() {
    const n = this.uvarint();
    if (n > BigInt(Number.MAX_SAFE_INTEGER)) fail();
    return Number(n);
  }
  count(minSize: number) {
    const n = this.index();
    if (n * minSize > this.left) fail();
    return n;
  }
  optRef(len: number) {
    const k = this.index();
    if (k > len) fail();
    return k === 0 ? null : k - 1;
  }
}

/** 02 §4.9: a UUIDv7 from the event time, the batch id and the event index. */
export function deriveUuid(ts: bigint, batchId: Uint8Array, index: number): string {
  const u = batchId.slice();
  for (let i = 0; i < 6; i++) u[i] = Number((ts >> BigInt(8 * (5 - i))) & 255n);
  u[6] = 0x70 | (batchId[6] & 0x0f);
  u[8] = 0x80 | (batchId[8] & 0x3f);
  for (let i = 0; i < 7; i++) u[9 + i] ^= Number((BigInt(index) >> BigInt(8 * (6 - i))) & 255n);
  return uuidString(u);
}

const rfc3339 = (ms: bigint) =>
  ms < -62167219200000n || ms > 253402300799999n ? null : new Date(Number(ms)).toISOString();

export function decodeFrame(frame: Uint8Array, decompress?: Decompress): Decoded {
  if (frame.length >= 4 && hex(frame.subarray(0, 3)) === "4b504b" && frame[3] !== 1)
    fail("unsupported_wire_version");
  const r = new Reader(frame);
  if (frame.length < 36 || hex(r.bytes(4)) !== "4b504b01") fail();
  const codec = r.u8();
  const flags = r.u8();
  const count = Number(r.le(2));
  const batchId = r.bytes(16);
  const sentAt = r.le(8);
  const bodyLen = Number(r.le(4));
  if (flags & 0xf8) fail();
  if (flags & 0x01) fail("unsupported_dict");
  const crc = flags & 0x02 ? Number(r.le(4)) : null;
  if (count === 0) fail();
  if (count > 1000) fail("batch_too_large");
  if (bodyLen > 4 * 1024 * 1024) fail("body_too_large");
  const data = r.bytes(r.left);
  let body: Uint8Array = data;
  if (codec === 0) {
    if (data.length !== bodyLen) fail();
  } else if (codec <= 3) {
    if (!decompress) return fail("unsupported_codec");
    try {
      body = decompress(codec, data, bodyLen);
    } catch {
      fail();
    }
    if (body.length !== bodyLen) fail();
  } else fail("unsupported_codec");
  if (crc !== null && crc !== crc32c(body)) fail();
  const d = decodeBody(body, batchId, count);
  return {
    batch_id: uuidString(batchId),
    sent_at_ms: num(sentAt) as number,
    retry: (flags & 0x04) !== 0,
    base_ts: d.base_ts,
    contexts: d.contexts,
    events: d.events,
    identity: d.identity,
    sdk_stats: d.sdk_stats,
    warnings: d.warnings,
  };
}

const FIELD_TYPES = new Set([3, 4, 5, 6, 7, 8, 9, 10, 0x10, 0xff]);

/**
 * The body (SPEC.md §4–§7). `expectedEvents` is the frame header's `event_count`: the EVENTS count
 * must equal it, and CONTEXTS may hold at most that many entries (1000 without a header).
 */
export function decodeBody(body: Uint8Array, batchId: Uint8Array, expectedEvents?: number) {
  const r = new Reader(body);
  const baseTs = r.le(8);
  const warnings: Record<string, number> = {};
  const warn = (k: string) => {
    warnings[k] = (warnings[k] ?? 0) + 1;
  };
  let budget = body.length * OUTPUT_PER_BODY_BYTE;
  const charge = (n: number, cap = MAX_EVENT_JSON) => {
    if (n > cap || n > budget) fail();
    budget -= n;
  };
  let strings: string[] | null = null;
  let uuids: Uint8Array[] = [];
  let contexts: { [k: string]: Json }[] = [];
  const schemas: { name: string; fields: [string, number][] }[] = [];
  let events: Reader | null = null;
  let eventCount = 0;
  const identity: { app_user_id: string; token: string }[] = [];
  let sdkStats: { [k: string]: Json } | null = null;
  let last = -1;
  let required = 0;

  const str = (i: number) => (strings && i < strings.length ? strings[i] : fail());
  const value = (p: Reader, depth: number): Json => {
    const tag = p.u8();
    return tag <= 0x0a ? typed(tag, p, depth) : fail("unsupported_value");
  };
  const nest = (depth: number) => (depth < 8 ? depth + 1 : fail());
  const typed = (ty: number, p: Reader, depth: number): Json => {
    switch (ty) {
      case 0x00:
        return null;
      case 0x01:
        return false;
      case 0x02:
        return true;
      case 0x10: {
        const b = p.u8();
        return b === 0 ? false : b === 1 ? true : fail();
      }
      case 0x03:
        return num(p.svarint());
      case 0x04: {
        const b = p.bytes(8);
        const f = new DataView(b.buffer, b.byteOffset, 8).getFloat64(0, true);
        if (Number.isFinite(f)) return f;
        warn("non_finite_float");
        return null;
      }
      case 0x05:
        return str(p.index());
      case 0x06:
        return text(p.bytes(p.index()));
      case 0x07: {
        const d = nest(depth);
        return Array.from({ length: p.count(1) }, () => value(p, d));
      }
      case 0x08: {
        const d = nest(depth);
        const o: { [k: string]: Json } = {};
        for (let n = p.count(2); n > 0; n--) put(o, str(p.index()), value(p, d));
        return o;
      }
      case 0x09: {
        const d = p.svarint();
        const ts = baseTs > I64_MAX ? null : rfc3339(baseTs + d);
        if (ts === null) warn("timestamp_out_of_range");
        return ts;
      }
      case 0x0a: {
        const i = p.index();
        return i < uuids.length ? uuidString(uuids[i]) : fail();
      }
      case 0xff:
        return value(p, depth);
    }
    return fail("unsupported_value");
  };
  /** A top-level map: the first write of a key wins. */
  const members = (p: Reader, o: { [k: string]: Json }) => {
    for (let n = p.count(2); n > 0; n--) {
      const k = str(p.index());
      const v = value(p, 0);
      if (!Object.hasOwn(o, k)) put(o, k, v);
    }
    return o;
  };

  while (r.left > 0) {
    const ty = r.u8();
    const p = new Reader(r.bytes(r.index()));
    if (ty <= last) fail();
    last = ty;
    if (ty === 0x01) {
      const n = p.count(1);
      if (n > MAX_STRINGS) fail();
      strings = Array.from({ length: n }, () => text(p.bytes(p.index())));
      required |= 1;
    } else if (ty === 0x02) {
      uuids = Array.from({ length: p.count(16) }, () => p.bytes(16));
    } else if (ty === 0x03) {
      const n = p.count(1);
      if (n > (expectedEvents ?? MAX_EVENTS)) fail();
      contexts = Array.from({ length: n }, () => members(p, {}));
      for (const c of contexts) charge(jsonLen(c));
    } else if (ty === 0x04) {
      for (let n = p.count(2); n > 0; n--) {
        const name = str(p.index());
        const nf = p.index();
        if (nf > 64) fail();
        const fields: [string, number][] = [];
        for (let i = 0; i < nf; i++) {
          const k = str(p.index());
          const t = p.u8();
          if (!FIELD_TYPES.has(t)) fail("unsupported_value");
          fields.push([k, t]);
        }
        schemas.push({ name, fields });
      }
      required |= 2;
    } else if (ty === 0x05) {
      eventCount = p.count(1);
      if (expectedEvents !== undefined && eventCount !== expectedEvents) fail();
      events = p;
      continue;
    } else if (ty === 0x80) {
      sdkStats = typed(0x08, p, 0) as { [k: string]: Json };
      charge(jsonLen(sdkStats));
    } else if (ty === 0x81) {
      const n = p.count(2);
      // EVENTS sorts before IDENTITY: at most one entry per event.
      if (!events || n > eventCount) fail();
      for (let i = 0; i < n; i++) {
        const app_user_id = str(p.index());
        const token = p.bytes(p.index());
        if (token.length > MAX_TOKEN || token.some((b) => b > 0x7f)) fail();
        identity.push({ app_user_id, token: String.fromCharCode(...token) });
      }
    } else if (ty >= 0x82) {
      continue;
    } else fail("unsupported_section");
    if (p.left) fail();
  }
  if (!events || required !== 3 || contexts.length > eventCount) return fail();
  const ev = events;
  // The NIF renders each context once more for the batch's `contexts` list.
  for (const c of contexts) charge(jsonLen(c));

  const out: DecodedEvent[] = [];
  for (let index = 0; index < eventCount; index++) {
    const head = ev.u8();
    if (head & 0xc0) fail();
    const si = ev.index();
    const schema = si < schemas.length ? schemas[si] : fail();
    const ts = baseTs + ev.uvarint();
    if (ts > 0xffffffffffffffffn) fail();
    const nStr = strings?.length ?? 0;
    const anon = ev.optRef(nStr);
    const app = ev.optRef(nStr);
    const ses = ev.optRef(uuids.length);
    const ctx = ev.optRef(contexts.length);
    const consent = Number(ev.le(2));
    let uuid: string;
    if (head & 1) {
      const i = ev.index();
      uuid = i < uuids.length ? uuidString(uuids[i]) : fail();
    } else uuid = deriveUuid(ts, batchId, index);
    const presence = ev.bytes(Math.ceil(schema.fields.length / 8));
    const props: { [k: string]: Json } = {};
    schema.fields.forEach(([k, t], i) => {
      if ((presence[i >> 3] >> (i & 7)) & 1) {
        const v = typed(t, ev, 0);
        if (!Object.hasOwn(props, k)) put(props, k, v);
      }
    });
    if (head & 2) members(ev, props);
    if (ctx !== null)
      for (const [k, v] of Object.entries(contexts[ctx]))
        if (!Object.hasOwn(props, k)) put(props, k, v);
    const set = head & 4 ? members(ev, {}) : null;
    const setOnce = head & 8 ? members(ev, {}) : null;
    charge(jsonLen(props) + (set ? jsonLen(set) : 0) + (setOnce ? jsonLen(setOnce) : 0));
    const unset = head & 16 ? Array.from({ length: ev.count(1) }, () => str(ev.index())) : [];
    const groups: [string, string][] =
      head & 32
        ? Array.from({ length: ev.count(2) }, () => [str(ev.index()), str(ev.index())])
        : [];
    if (anon === null && app === null) {
      warn("missing_distinct_id");
      continue;
    }
    out.push({
      event: schema.name,
      ts: num(ts) as number,
      uuid,
      anonymous_id: anon === null ? null : str(anon),
      app_user_id: app === null ? null : str(app),
      session_id: ses === null ? null : uuidString(uuids[ses]),
      context: ctx,
      consent,
      properties: props,
      set,
      set_once: setOnce,
      unset,
      groups,
    });
  }
  if (ev.left) fail();
  return {
    base_ts: num(baseTs) as number,
    event_count: eventCount,
    contexts,
    events: out,
    identity,
    sdk_stats: sdkStats,
    warnings,
  };
}
