import { defineConfig } from "vitest/config";
import { runnerShims } from "./app/runner/shims/plugin.ts";

// The content pipeline against fixture docs (30 §17 "Content") and the try-it logic (runner, webhook signing, bill
// and env checks); no browser, no build.
export default defineConfig({
  plugins: [runnerShims()],
  test: { include: ["test/**/*.test.ts"], testTimeout: 30_000 },
});
