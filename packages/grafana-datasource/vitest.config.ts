import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const fake = fileURLToPath(new URL("test/grafana.tsx", import.meta.url));

// Grafana provides its packages at run time (scripts/build.mjs keeps them external); tests use small fakes.
export default defineConfig({
  oxc: { jsx: { runtime: "classic" } },
  resolve: {
    alias: { "@grafana/data": fake, "@grafana/runtime": fake, "@grafana/ui": fake },
  },
  test: { environment: "happy-dom", include: ["test/**/*.test.ts", "test/**/*.test.tsx"] },
});
