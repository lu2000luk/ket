// zstd (codec 3) from node:zlib, deflate-raw (codec 1) where zstd is missing (it landed in Node 22.15 / 23.8).
import { promisify } from "node:util";
import * as zlib from "node:zlib";
import type { Codec } from "@ket/wire";

const zstd = typeof zlib.zstdCompress === "function" ? promisify(zlib.zstdCompress) : null;
const deflate = promisify(zlib.deflateRaw);

export const nodeZip = async (b: Uint8Array): Promise<[Codec, Uint8Array]> => {
  const out = zstd ? await zstd(b) : await deflate(b);
  return [zstd ? 3 : 1, new Uint8Array(out.buffer, out.byteOffset, out.byteLength)];
};
