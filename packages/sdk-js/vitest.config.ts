import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const wire = (f: string) => fileURLToPath(new URL(`../wire/${f}`, import.meta.url));

// Tests run against the wire sources, so `test` does not need a built @ket/wire.
export default defineConfig({
  resolve: {
    alias: [
      { find: "@ket/wire/decode", replacement: wire("src/decode.ts") },
      { find: "@ket/wire", replacement: wire("src/index.ts") },
    ],
  },
  test: { environment: "happy-dom", include: ["test/**/*.test.ts"], setupFiles: ["test/setup.ts"] },
});
