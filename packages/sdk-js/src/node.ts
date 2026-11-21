// `@ket/js/node`: the server client, compressing with zstd from node:zlib.
import { nodeZip } from "./node-zip.ts";
import { createServerClient, type KetServer, type ServerOptions } from "./server.ts";

export type * from "./server.ts";
export { LIB_VERSION } from "./server.ts";
export { mintUserToken } from "./token.ts";

export const init = (key: `ket_sk_${string}`, o: ServerOptions): KetServer =>
  createServerClient(key, o, { lib: "ket-node", zip: nodeZip });
