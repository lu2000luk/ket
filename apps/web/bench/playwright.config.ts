import { defineConfig } from "@playwright/test";

// Chrome stable (08 S-UI1). Dev server on a free port (19400-19499 on this machine).
export default defineConfig({
  testDir: ".",
  testMatch: "*.spec.ts",
  workers: 1,
  timeout: 300_000,
  use: { channel: "chrome", baseURL: "http://127.0.0.1:19401" },
  webServer: [
    {
      command: "node node_modules/vite/bin/vite.js --config bench/vite.config.ts --host 127.0.0.1",
      cwd: "..",
      url: "http://127.0.0.1:19401",
      reuseExistingServer: true,
    },
    // Built SPA behind the Phoenix stand-in (needs `pnpm --filter web build`); used by route.spec.ts.
    {
      command: "node e2e/serve.mjs",
      cwd: "..",
      url: "http://127.0.0.1:19402",
      reuseExistingServer: true,
    },
  ],
});
