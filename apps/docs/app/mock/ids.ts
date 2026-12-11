// Deterministic randomness and TypeIDs for the mock (30 §8.3): ids look like Ket's (`<prefix>_<26 chars of
// lowercase Crockford base32>` of a UUIDv7, 01 §4.2) and come from a seeded generator, so a fresh tab and a test
// see the same values.

const ALPHABET = "0123456789abcdefghjkmnpqrstvwxyz";

/** 32-bit FNV-1a of a string (seeds). */
export function hash(s: string): number {
  let h = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return h >>> 0;
}

/** mulberry32: a small seeded PRNG giving floats in [0, 1). */
export function prng(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** The 26-character suffix of 16 bytes (TypeID: 130 bits, the first character carries 2 bits). */
export function encode(bytes: Uint8Array): string {
  let n = 0n;
  for (const b of bytes) n = (n << 8n) | BigInt(b);
  let out = "";
  for (let i = 25; i >= 0; i--) out += ALPHABET[Number((n >> BigInt(i * 5)) & 31n)];
  return out;
}

/** A UUIDv7 (48-bit ms time, version 7, RFC variant) from `ms` and the generator. */
export function uuid7(ms: number, rand: () => number): Uint8Array {
  const b = new Uint8Array(16);
  let t = Math.max(0, Math.floor(ms));
  for (let i = 5; i >= 0; i--) {
    b[i] = t % 256;
    t = Math.floor(t / 256);
  }
  for (let i = 6; i < 16; i++) b[i] = Math.floor(rand() * 256);
  b[6] = (b[6] & 0x0f) | 0x70;
  b[8] = (b[8] & 0x3f) | 0x80;
  return b;
}

export const typeId = (prefix: string, ms: number, rand: () => number) =>
  `${prefix}_${encode(uuid7(ms, rand))}`;

/** Whether `s` is a TypeID (any prefix, or `prefix`). */
export function isTypeId(s: unknown, prefix?: string): s is string {
  if (typeof s !== "string") return false;
  const m = /^([a-z]{2,8})_([0-7][0-9a-hjkmnp-tv-z]{25})$/.exec(s);
  return m !== null && (prefix === undefined || m[1] === prefix);
}

export const prefixOf = (id: string) => id.slice(0, id.indexOf("_"));
