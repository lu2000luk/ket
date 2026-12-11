import { defineConfig } from "vitest/config";

// The content pipeline against fixture docs (30 §17 "Content"); no browser, no build.
export default defineConfig({
  test: { include: ["test/**/*.test.ts"], testTimeout: 30_000 },
});
