import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const wire = (f: string) => fileURLToPath(new URL(`../wire/${f}`, import.meta.url));

// Tests run against the wire and flags-core sources, so `test` needs neither built.
export default defineConfig({
  resolve: {
    alias: [
      { find: "@ket/wire/decode", replacement: wire("src/decode.ts") },
      { find: "@ket/wire", replacement: wire("src/index.ts") },
      {
        find: "@ket/ui/survey",
        replacement: fileURLToPath(new URL("../ui/src/survey/index.ts", import.meta.url)),
      },
      {
        find: "@ket/ui/feedback",
        replacement: fileURLToPath(new URL("../ui/src/feedback/index.ts", import.meta.url)),
      },
      {
        find: "@ket/flags-core",
        replacement: fileURLToPath(new URL("../flags-core/src/index.ts", import.meta.url)),
      },
    ],
  },
  test: { environment: "happy-dom", include: ["test/**/*.test.ts"], setupFiles: ["test/setup.ts"] },
});
