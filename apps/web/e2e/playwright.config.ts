import { defineConfig } from "@playwright/test";

// Correctness checks (S-UI2, S-UI3), not timing, and the screenshot harness (shots.spec.ts, DESIGN.md "Process").
// Needs `pnpm --filter web build` first. `pnpm e2e` runs the checks, `pnpm shots` the screenshots.
// SHOTS_PORT picks another port (parallel worktrees; or a running `vite dev --port <n>`, reused as is).
const port = Number(process.env.SHOTS_PORT ?? 19402);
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
    env: { PORT: String(port) },
    url: `http://127.0.0.1:${port}`,
    reuseExistingServer: true,
  },
});
