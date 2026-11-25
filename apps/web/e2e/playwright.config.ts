import { defineConfig } from "@playwright/test";

// PORT lets parallel worktrees shoot at once (serve.mjs reads the same variable)
const port = Number(process.env.PORT ?? 19402);

// Correctness checks (S-UI2, S-UI3), not timing, and the screenshot harness (shots.spec.ts, DESIGN.md "Process").
// Needs `pnpm --filter web build` first. `pnpm e2e` runs the checks, `pnpm shots` the screenshots.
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
    env: { PORT: String(port) },
    reuseExistingServer: true,
  },
});
