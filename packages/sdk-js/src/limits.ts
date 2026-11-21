import type { KpkEvent, Props } from "@ket/wire";
import { byteLen, isObj } from "./util.ts";

// SDK_SPEC.md §2 / 02 §2.2: bad events never reach the network.
const MAX_NAME = 200;
const MAX_STR = 64 * 1024;
const MAX_PROPS = 512;
const MAX_EVENT = 256 * 1024;
const MAX_DEPTH = 8;

export interface Counters {
  dropped: number;
  retries: number;
  dropped_values: number;
}

type Log = (...a: unknown[]) => void;

const truncate = (s: string) => {
  if (s.length <= MAX_STR / 3 || byteLen(s) <= MAX_STR) return s;
  let n = Math.min(s.length, MAX_STR);
  while (byteLen(s.slice(0, n)) > MAX_STR) n = Math.floor(n * 0.9);
  return s.slice(0, n);
};

/** JSON-safe deep copy under JSON.stringify semantics, with the string/key/depth limits applied. */
function plain(v: unknown, depth: number, c: Counters, log: Log): unknown {
  try {
    if (v !== null && typeof v === "object" && typeof (v as Date).toJSON === "function")
      v = (v as Date).toJSON();
    switch (typeof v) {
      case "string":
        return truncate(v);
      case "number":
        return Number.isFinite(v) ? v : null;
      case "bigint":
        return v >= BigInt(Number.MIN_SAFE_INTEGER) && v <= BigInt(Number.MAX_SAFE_INTEGER)
          ? Number(v)
          : v.toString();
      case "boolean":
        return v;
      case "object": {
        if (v === null) return null;
        if (depth >= MAX_DEPTH) return truncate(JSON.stringify(v));
        if (Array.isArray(v)) return v.map((x) => plain(x, depth + 1, c, log) ?? null);
        return map(v as Props, depth + 1, c, log);
      }
    }
    return undefined;
  } catch {
    c.dropped_values++;
    log("dropped an unserializable value");
    return undefined;
  }
}

function map(o: Props, depth: number, c: Counters, log: Log, top = false): Props {
  const out: Props = {};
  let n = 0;
  for (const k of Object.keys(o)) {
    if (byteLen(k) > MAX_NAME) {
      log("property key over 200 bytes dropped");
      continue;
    }
    if (top && n >= MAX_PROPS) {
      log("more than 512 properties: extra keys dropped");
      break;
    }
    let raw: unknown;
    try {
      raw = o[k];
    } catch {
      c.dropped_values++;
      continue;
    }
    const v = plain(raw, depth, c, log);
    if (v !== undefined) {
      out[k] = v;
      n++;
    }
  }
  return out;
}

const idOk = (s: unknown): s is string | null | undefined =>
  s == null || (typeof s === "string" && s.length > 0 && byteLen(s) <= MAX_NAME);

/** Applies the client-side limits; null when the event must be dropped. */
export function sanitize(e: KpkEvent, c: Counters, log: Log): KpkEvent | null {
  if (typeof e.event !== "string" || !e.event || byteLen(e.event) > MAX_NAME) {
    log("event dropped: bad name");
    return null;
  }
  if (!idOk(e.anonymous_id) || !idOk(e.app_user_id) || (!e.anonymous_id && !e.app_user_id)) {
    log("event dropped: missing or oversized distinct id");
    return null;
  }
  if (!Number.isSafeInteger(e.ts) || e.ts < 0) {
    log("event dropped: bad ts");
    return null;
  }
  const out: KpkEvent = { ...e };
  for (const f of ["context", "properties", "set", "set_once"] as const) {
    const m = e[f];
    out[f] = isObj(m) ? map(m, 0, c, log, f !== "context") : m == null ? m : null;
  }
  if (e.unset) out.unset = e.unset.filter((k) => typeof k === "string" && byteLen(k) <= MAX_NAME);
  let size: number;
  try {
    size = byteLen(JSON.stringify(out));
  } catch {
    return out;
  }
  if (size > MAX_EVENT) {
    log("event dropped: over 256 KiB");
    return null;
  }
  return out;
}
