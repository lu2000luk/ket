// Bucketing hash (05 §4.1): MurmurHash3 x86_32, seed 0, over UTF-8; vectors in packages/flag-vectors/hash.json.
const utf8 = new TextEncoder();

const scramble = (k: number): number => {
  k = Math.imul(k, 0xcc9e2d51);
  return Math.imul((k << 15) | (k >>> 17), 0x1b873593);
};

/** MurmurHash3 x86_32 (unsigned 32-bit). */
export function murmur3(input: string | Uint8Array, seed = 0): number {
  const data = typeof input === "string" ? utf8.encode(input) : input;
  const len = data.length;
  const tail = len & ~3;
  let h = seed | 0;
  for (let i = 0; i < tail; i += 4) {
    h ^= scramble(data[i] | (data[i + 1] << 8) | (data[i + 2] << 16) | (data[i + 3] << 24));
    h = (h << 13) | (h >>> 19);
    h = (Math.imul(h, 5) + 0xe6546b64) | 0;
  }
  const rest = len & 3;
  if (rest) {
    let k = data[tail];
    if (rest > 1) k |= data[tail + 1] << 8;
    if (rest > 2) k |= data[tail + 2] << 16;
    h ^= scramble(k);
  }
  h ^= len;
  h ^= h >>> 16;
  h = Math.imul(h, 0x85ebca6b);
  h ^= h >>> 13;
  h = Math.imul(h, 0xc2b2ae35);
  h ^= h >>> 16;
  return h >>> 0;
}

/** `purpose`: "r" rollout, "v" variant, "l" layer, "b" KEX bucket(). Returns 0..99999. */
export function bucket(salt: string, purpose: string, unit: string): number {
  // h * 100000 < 2^49, exact in a double
  return Math.floor((murmur3(`ket1.${salt}.${purpose}.${unit}`) * 100000) / 4294967296);
}
