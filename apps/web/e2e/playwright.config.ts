import { defineConfig } from "@playwright/test";

// Correctness checks (S-UI2, S-UI3), not timing, and the screenshot harness (shots.spec.ts, DESIGN.md "Process").
// Needs `pnpm --filter web build` first. `pnpm e2e` runs the checks, `pnpm shots` the screenshots.
// PORT moves the SPA server, so parallel checkouts do not reuse each other's (reuseExistingServer)
const port = process.env.PORT ?? "19402";

export default defineConfig({
  testDir: ".",
  workers: 4,
  use: { channel: "chrome", baseURL: `http://127.0.0.1:${port}` },
  projects: [
    // one file, so one worker: the checks run in order
    { name: "e2e", testMatch: "*.spec.ts", testIgnore: "shots.spec.ts" },
    { name: "shots", testMatch: "shots.spec.ts", fullyParallel: true },
  ],
  webServer: {
    command: "node e2e/serve.mjs",
    cwd: "..",
    url: `http://127.0.0.1:${port}`,
    reuseExistingServer: true,
  },
});
