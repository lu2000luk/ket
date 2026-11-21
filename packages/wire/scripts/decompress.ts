// node:zlib decompressors for the vector generator and tests, strict as SPEC.md §3 requires:
// stop at body_len (bomb guard), and the compressed stream must end at the last input byte (no
// trailing bytes, no further gzip member or zstd frame). Node itself ignores or concatenates those.
import { gunzipSync, inflateRawSync, zstdDecompressSync } from "node:zlib";

const bad = (why: string): never => {
  throw new Error(`KPK: ${why}`);
};

/** Raw deflate: `bytesWritten` of the engine is the input consumed up to the end of the stream. */
const rawEnd = (data: Uint8Array, o: { maxOutputLength: number }) => {
  const r = inflateRawSync(data, { ...o, info: true }) as unknown as {
    engine: { bytesWritten: number };
  };
  return r.engine.bytesWritten;
};

/** Length of a gzip member's header (RFC 1952 §2.3). */
const gzipHeader = (d: Uint8Array) => {
  if (d.length < 18 || d[0] !== 0x1f || d[1] !== 0x8b || d[2] !== 8) bad("not gzip");
  const flg = d[3];
  let p = 10;
  if (flg & 4) p += 2 + (d[p] | (d[p + 1] << 8));
  for (const bit of [8, 16]) if (flg & bit) while (d[p++] !== 0 && p < d.length);
  return flg & 2 ? p + 2 : p;
};

/** The end of the zstd frame at the start of `d` (RFC 8878 §3.1). */
const zstdEnd = (d: Uint8Array) => {
  if (d.length < 6 || new DataView(d.buffer, d.byteOffset).getUint32(0, true) !== 0xfd2fb528)
    bad("not zstd");
  const fhd = d[4];
  const single = (fhd >> 5) & 1;
  const fcs = fhd >> 6 === 0 ? single : [0, 2, 4, 8][fhd >> 6];
  let p = 5 + (1 - single) + [0, 1, 2, 4][fhd & 3] + fcs;
  for (;;) {
    if (p + 3 > d.length) bad("truncated zstd");
    const h = d[p] | (d[p + 1] << 8) | (d[p + 2] << 16);
    const type = (h >> 1) & 3;
    if (type === 3) bad("reserved zstd block");
    p += 3 + (type === 1 ? 1 : h >> 3);
    if (h & 1) return p + 4 * ((fhd >> 2) & 1);
  }
};

export const decompress = (codec: number, data: Uint8Array, len: number): Uint8Array => {
  const o = { maxOutputLength: Math.max(len, 1) };
  if (codec === 1) {
    if (rawEnd(data, o) !== data.length) bad("trailing bytes after the deflate stream");
    return inflateRawSync(data, o);
  }
  if (codec === 2) {
    // header + deflate stream + 8-byte trailer must be the whole input: one member, no tail.
    const h = gzipHeader(data);
    if (h + rawEnd(data.subarray(h), o) + 8 !== data.length)
      bad("trailing bytes or a second member");
    return gunzipSync(data, o);
  }
  if (zstdEnd(data) !== data.length) bad("trailing bytes or a second frame");
  return zstdDecompressSync(data, o);
};
