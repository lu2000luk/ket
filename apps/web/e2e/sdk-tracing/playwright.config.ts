import { createHash } from "node:crypto";
import { defineConfig } from "@playwright/test";

// Zero-config browser tracing (21 §6.2, roadmap #407): `pnpm --filter web e2e:sdk-tracing`. The fixture server
// bundles @ket/js from source, so no build is needed. One port pair per checkout; never reuse a running server.
const port = Number(
  process.env.E2E_PORT ??
    19800 +
      2 * (createHash("sha1").update(`${process.cwd()}tracing`).digest().readUInt16BE(0) % 45),
);

export default defineConfig({
  testDir: ".",
  testMatch: "*.sdk.ts",
  workers: 1,
  use: { channel: "chrome", baseURL: `http://localhost:${port}` },
  webServer: {
    command: "node e2e/sdk-tracing/serve.mjs",
    env: { PORT: String(port) },
    cwd: "../..",
    url: `http://127.0.0.1:${port}/__spans`,
    reuseExistingServer: false,
  },
});
