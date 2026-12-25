import { createHash } from "node:crypto";
import { defineConfig } from "@playwright/test";

// Data request forms in a browser (14 §16, roadmap #275): `pnpm --filter web e2e:dsr`; `DSR_SHOTS=1` also writes
// screenshots of the page and the widget to e2e/shots/dsr-form. The fixture server bundles from source, so no build is
// needed. One port per checkout; never reuse a running server.
const port = Number(
  process.env.E2E_PORT ??
    19800 + (createHash("sha1").update(process.cwd()).digest().readUInt16BE(0) % 90),
);

export default defineConfig({
  testDir: ".",
  testMatch: "*.dsr.ts",
  outputDir: "../shots/dsr-results",
  workers: 1,
  use: { channel: "chrome", baseURL: `http://localhost:${port}` },
  webServer: {
    command: "node e2e/dsr/serve.mjs",
    env: { PORT: String(port) },
    cwd: "../..",
    url: `http://127.0.0.1:${port}/__posts`,
    reuseExistingServer: false,
  },
});
