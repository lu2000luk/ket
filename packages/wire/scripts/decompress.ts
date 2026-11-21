// node:zlib decompressors for the vector generator and tests: stop at body_len (bomb guard).
import { gunzipSync, inflateRawSync, zstdDecompressSync } from "node:zlib";

export const decompress = (codec: number, data: Uint8Array, len: number): Uint8Array => {
  const o = { maxOutputLength: Math.max(len, 1) };
  if (codec === 1) return inflateRawSync(data, o);
  if (codec === 2) return gunzipSync(data, o);
  return zstdDecompressSync(data, o);
};
