import type { Props } from "@ket/wire";

/** The browser SDK version (`$lib_version`, the crash envelope `sdk.version`). */
export const LIB_VERSION = "0.1.0";
export const DAY = 86_400_000;
const te = new TextEncoder();
export const byteLen = (s: string) => te.encode(s).length;

const rnd = (n: number): Uint8Array => {
  const b = new Uint8Array(n);
  const c = globalThis.crypto;
  if (c?.getRandomValues) c.getRandomValues(b);
  else for (let i = 0; i < n; i++) b[i] = Math.floor(Math.random() * 256);
  return b;
};

const hex = (b: Uint8Array) => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
const dashed = (h: string) =>
  `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;

/** UUIDv7: 48-bit ms timestamp, then random bits. */
export function uuidv7(ms: number = Date.now()): string {
  const b = rnd(16);
  for (let i = 0; i < 6; i++) b[i] = Math.floor(ms / 2 ** (8 * (5 - i))) & 255;
  b[6] = 0x70 | (b[6] & 0x0f);
  b[8] = 0x80 | (b[8] & 0x3f);
  return dashed(hex(b));
}

/** `anon_` + 32 random hex chars. */
export const newAnonymousId = () => `anon_${hex(rnd(16))}`;

const B32 = "0123456789abcdefghjkmnpqrstvwxyz";
/** Display form of a session uuid: `ses_` + 26 Crockford base32 chars (02 §2.1). */
export function sesForm(uuid: string): string {
  let n = BigInt(`0x${uuid.replace(/-/g, "")}`);
  let out = "";
  for (let i = 0; i < 26; i++, n >>= 5n) out = B32[Number(n & 31n)] + out;
  return `ses_${out}`;
}

/** 02 §4.9: the uuid the server derives for event `index` of batch `batchId`. */
export function deriveUuid(ts: number, batchId: string, index: number): string {
  const h = batchId.replace(/-/g, "");
  const u = Array.from({ length: 16 }, (_, i) => Number.parseInt(h.slice(2 * i, 2 * i + 2), 16));
  for (let i = 0; i < 6; i++) u[i] = Math.floor(ts / 2 ** (8 * (5 - i))) & 255;
  u[6] = 0x70 | (u[6] & 0x0f);
  u[8] = 0x80 | (u[8] & 0x3f);
  for (let i = 0; i < 7; i++) u[9 + i] ^= Math.floor(index / 2 ** (8 * (6 - i))) & 255;
  return dashed(hex(Uint8Array.from(u)));
}

/** FNV-1a, to namespace storage keys per project key. */
export function hash(s: string): string {
  let h = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) h = Math.imul(h ^ s.charCodeAt(i), 0x01000193);
  return (h >>> 0).toString(36);
}

export const clamp = (n: number, lo: number, hi: number) => Math.min(hi, Math.max(lo, n));

/** localStorage-like access that never throws (private windows, blocked storage). */
export function storage(kind: "localStorage" | "sessionStorage") {
  const get = (k: string): string | null => {
    try {
      return globalThis[kind]?.getItem(k) ?? null;
    } catch {
      return null;
    }
  };
  const set = (k: string, v: string | null) => {
    try {
      if (v === null) globalThis[kind]?.removeItem(k);
      else globalThis[kind]?.setItem(k, v);
      return true;
    } catch {
      return false;
    }
  };
  return { get, set };
}

export const isObj = (v: unknown): v is Props =>
  v !== null && typeof v === "object" && !Array.isArray(v);

export const b64 = (b: Uint8Array): string => {
  let s = "";
  for (let i = 0; i < b.length; i += 8192) s += String.fromCharCode(...b.subarray(i, i + 8192));
  return btoa(s);
};
export const unb64 = (s: string): Uint8Array => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

/** An abort signal for a request that must not hang (and hold the send lock) forever. */
export const timeoutSignal = (ms = 30_000): AbortSignal | undefined =>
  typeof AbortSignal !== "undefined" && "timeout" in AbortSignal
    ? AbortSignal.timeout(ms)
    : undefined;

/** Rejects when `p` has not settled within `ms`. */
export const within = <T>(p: Promise<T>, ms: number): Promise<T> =>
  new Promise<T>((res, rej) => {
    const t = setTimeout(() => rej(new Error("timed out")), ms);
    (t as { unref?: () => void }).unref?.();
    p.then(res, rej).finally(() => clearTimeout(t));
  });

/** setTimeout that does not keep a Node process alive. */
export const tm = (fn: () => void, ms: number) => {
  const t = setTimeout(fn, ms);
  (t as { unref?: () => void }).unref?.();
  return t;
};

/** The global key under which `@ket/otel` (or any tracer) registers `() => {traceparent, tracestate}`. */
export const TRACE_HEADERS = Symbol.for("ket.trace.headers");

/**
 * 21 §6.5: the active span's `traceparent` / `tracestate` for a synchronous Ket call made now, from the provider
 * registered under `TRACE_HEADERS`; `{}` without one. Batched ingest flushes never carry them.
 */
export const traceHeaders = (): Record<string, string> => {
  try {
    const f = (globalThis as Record<symbol, unknown>)[TRACE_HEADERS];
    return typeof f === "function" ? ((f() as Record<string, string> | undefined) ?? {}) : {};
  } catch {
    return {};
  }
};
