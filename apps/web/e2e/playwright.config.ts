import { createHash } from "node:crypto";
import { defineConfig } from "@playwright/test";

// Correctness checks (S-UI2, S-UI3), not timing, and the screenshot harness (shots.spec.ts, DESIGN.md "Process").
// Needs `pnpm --filter web build` first. `pnpm e2e` runs the checks, `pnpm shots` the screenshots,
// `pnpm shift` the layout-shift assertion over every route.
// One port per checkout (E2E_PORT or PORT overrides), and never reuse a running server: a parallel worktree on
// the same port would otherwise be screenshotted instead of this build.
const port = Number(
  process.env.E2E_PORT ??
    process.env.SHOTS_PORT ??
    process.env.PORT ??
    19400 + (createHash("sha1").update(process.cwd()).digest().readUInt16BE(0) % 500),
);
const baseURL = `http://127.0.0.1:${port}`;

export default defineConfig({
  testDir: ".",
  workers: 4,
  use: { channel: "chrome", baseURL },
  projects: [
    // one file, so one worker: the checks run in order
    { name: "e2e", testMatch: "*.spec.ts", testIgnore: ["shots.spec.ts", "shift.spec.ts"] },
    { name: "shots", testMatch: "shots.spec.ts", fullyParallel: true },
    { name: "shift", testMatch: "shift.spec.ts", fullyParallel: true },
  ],
  webServer: {
    command: "node e2e/serve.mjs",
    env: { PORT: String(port) },
    cwd: "..",
    url: baseURL,
    reuseExistingServer: false,
  },
});
