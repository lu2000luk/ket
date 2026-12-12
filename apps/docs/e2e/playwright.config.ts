import { createHash } from "node:crypto";
import { defineConfig } from "@playwright/test";

// E2E checks and the screenshot review (30 §7, §17) against the built `docker` target served by
// react-router-serve, as the image runs it. Needs `pnpm --filter @ket/docs build` first. One port per checkout
// (PORT overrides) and never a reused server, so parallel worktrees never shoot each other's build.
const port = Number(
  process.env.PORT ??
    19900 + (createHash("sha1").update(process.cwd()).digest().readUInt16BE(0) % 500),
);
const baseURL = `http://127.0.0.1:${port}`;

export default defineConfig({
  testDir: ".",
  workers: 2,
  use: { channel: "chrome", baseURL },
  projects: [
    { name: "e2e", testMatch: "site.spec.ts" },
    { name: "shots", testMatch: "shots.spec.ts", fullyParallel: true },
    { name: "tryit", testMatch: "tryit.spec.ts" },
    // against a build of the fixture repository with three release lines (see versions.spec.ts)
    { name: "versions", testMatch: "versions.spec.ts" },
  ],
  webServer: {
    command: "node node_modules/@react-router/serve/dist/cli.js build/server/index.js",
    cwd: "..",
    env: {
      PORT: String(port),
      HOST: "127.0.0.1",
      NODE_ENV: "production",
      // flips a default-off switch for site.spec
      DOCS_FEATURE_FEEDBACK: "on",
      // site.spec checks a switched-off feature; the versions project runs with DOCS_FEATURE_LAST_UPDATED=on
      DOCS_FEATURE_LAST_UPDATED: process.env.DOCS_FEATURE_LAST_UPDATED ?? "off",
      DOCS_EDIT_URL: "https://example.test/ket/edit/{ref}/{path}",
    },
    url: `${baseURL}/docs/_health`,
    reuseExistingServer: false,
  },
});
