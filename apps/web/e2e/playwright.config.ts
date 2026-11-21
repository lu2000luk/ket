import { defineConfig } from "@playwright/test";

// Correctness checks (S-UI2, S-UI3), not timing. Needs `pnpm --filter web build` first.
export default defineConfig({
  testDir: ".",
  testMatch: "*.spec.ts",
  workers: 1,
  use: { channel: "chrome", baseURL: "http://127.0.0.1:19402" },
  webServer: {
    command: "node e2e/serve.mjs",
    cwd: "..",
    url: "http://127.0.0.1:19402",
    reuseExistingServer: true,
  },
});
