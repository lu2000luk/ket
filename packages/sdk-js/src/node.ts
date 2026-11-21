// `@ket/js/node`: the server client, compressing with zstd from node:zlib.
import { readFileSync } from "node:fs";
import { gunzipSync } from "node:zlib";
import { nodeZip } from "./node-zip.ts";
import {
  createServerClient,
  type KetServer,
  type ServerFlagsOptions,
  type ServerOptions,
} from "./server.ts";

export type * from "./server.ts";
export { LIB_VERSION } from "./server.ts";
export { mintUserToken } from "./token.ts";

export interface NodeServerOptions extends ServerOptions {
  /** `rulesPath`: a rules file (`ket flags export`, JSON or gzipped JSON) for offline use. */
  flags?: false | (ServerFlagsOptions & { rulesPath?: string });
}

/** Reads a rules file once; a missing or malformed file throws at init. */
const readRules = (path: string) => {
  const b = readFileSync(path);
  return JSON.parse((b[0] === 0x1f && b[1] === 0x8b ? gunzipSync(b) : b).toString("utf8"));
};

export const init = (key: `ket_sk_${string}`, o: NodeServerOptions): KetServer => {
  const f = o.flags;
  const flags = f && { ...f, ...(f.rulesPath ? { rules: readRules(f.rulesPath) } : {}) };
  return createServerClient(key, { ...o, flags }, { lib: "ket-node", zip: nodeZip });
};
