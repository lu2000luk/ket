import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const p = (f: string) => fileURLToPath(new URL(f, import.meta.url));

// Tests run against workspace sources, so `test` does not need built siblings.
export default defineConfig({
  resolve: {
    alias: [
      { find: "@ket/wire", replacement: p("../wire/src/index.ts") },
      { find: "@ket/flags-core", replacement: p("../flags-core/src/index.ts") },
      { find: "@ket/js/node", replacement: p("../sdk-js/src/node.ts") },
      { find: "@ket/js/edge", replacement: p("../sdk-js/src/edge.ts") },
      { find: "@ket/js", replacement: p("../sdk-js/src/index.ts") },
    ],
  },
  test: { environment: "happy-dom", include: ["test/**/*.test.ts"] },
});
