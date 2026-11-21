// `@ket/js/edge` (Workers, Deno, Bun): Web APIs only, deflate-raw (codec 1) through CompressionStream.
import { createServerClient, type KetServer, type ServerOptions } from "./server.ts";

export type * from "./server.ts";
export { LIB_VERSION } from "./server.ts";
export { mintUserToken } from "./token.ts";

export const init = (key: `ket_sk_${string}`, o: ServerOptions): KetServer =>
  createServerClient(key, o, { lib: "ket-edge" });
