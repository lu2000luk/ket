// Vite (and Vitest) resolver for the browser runner (30 §8.6): the script shim (`runtime/script-api`) and the bridge
// emulator (`packages/cli/src/local`) import a few node and workerd modules; only for them, those resolve to the
// shims here, so the rest of the app and the server build keep the real modules.
import { fileURLToPath } from "node:url";

const here = (f: string) => fileURLToPath(new URL(f, import.meta.url));
const SHIMS: Record<string, string> = {
  "node:async_hooks": here("./async-hooks.ts"),
  "node:crypto": here("./crypto.ts"),
  "node:net": here("./net.ts"),
  "node:dns/promises": here("./net.ts"),
  "cloudflare:workers": here("./workers.ts"),
  "@ket/flags-core": here("../../../../../packages/flags-core/src/index.ts"),
};
const SHIMMED = /[\\/](runtime[\\/]script-api[\\/]src|packages[\\/]cli[\\/]src[\\/]local)[\\/]/;

export function runnerShims() {
  return {
    name: "ket-docs-runner-shims",
    enforce: "pre" as const,
    resolveId(source: string, importer?: string) {
      if (importer && SHIMMED.test(importer) && source in SHIMS) return SHIMS[source];
      return null;
    },
  };
}
