import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const p = (f: string) => fileURLToPath(new URL(f, import.meta.url));

// Tests run against workspace sources, so `test` does not need built siblings.
export default defineConfig({
  resolve: {
    alias: [
      { find: "@ket/wire", replacement: p("../wire/src/index.ts") },
      { find: "@ket/ui/look", replacement: p("../ui/src/look.ts") },
      { find: "@ket/ui/feedback/react", replacement: p("../ui/src/feedback/react.tsx") },
      { find: "@ket/ui/feedback", replacement: p("../ui/src/feedback/index.ts") },
      { find: "@ket/js/ai", replacement: p("../sdk-js/src/ai.ts") },
      { find: "@ket/js/node", replacement: p("../sdk-js/src/node.ts") },
      { find: "@ket/js", replacement: p("../sdk-js/src/index.ts") },
    ],
  },
  test: { environment: "happy-dom", include: ["test/**/*.test.ts", "test/**/*.test.tsx"] },
});
