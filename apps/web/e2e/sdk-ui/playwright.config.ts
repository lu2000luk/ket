import { createHash } from "node:crypto";
import { defineConfig } from "@playwright/test";

// The 19 §15 lazy-load contract of custom UIs (roadmap #375): `pnpm --filter web e2e:sdk-ui`. The fixture server
// bundles @ket/js from source, so no build is needed. One port per checkout; never reuse a running server.
const port = Number(
  process.env.E2E_PORT ??
    19900 + (createHash("sha1").update(process.cwd()).digest().readUInt16BE(0) % 90),
);

export default defineConfig({
  testDir: ".",
  testMatch: "ui-lazy.sdk.ts",
  workers: 1,
  use: { channel: "chrome", baseURL: `http://localhost:${port}` },
  webServer: {
    command: "node e2e/sdk-ui/serve.mjs",
    env: { PORT: String(port) },
    cwd: "../..",
    url: `http://127.0.0.1:${port}/__count`,
    reuseExistingServer: false,
  },
});
