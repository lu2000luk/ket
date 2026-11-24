import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const p = (f: string) => fileURLToPath(new URL(f, import.meta.url));

// Tests run against workspace sources, so `test` does not need built siblings.
// @ket/js is not a package dependency (it depends on @ket/ui), only an alias for the tests.
export default defineConfig({
  resolve: {
    alias: [
      { find: "@ket/wire", replacement: p("../wire/src/index.ts") },
      { find: "@ket/js", replacement: p("../sdk-js/src/index.ts") },
    ],
  },
  test: { environment: "happy-dom", include: ["test/**/*.test.ts", "test/**/*.test.tsx"] },
});
