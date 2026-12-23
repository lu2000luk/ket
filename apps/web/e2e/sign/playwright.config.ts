import { defineConfig } from "@playwright/test";

// The signing pages in a browser (22 §14.3, roadmap #426): `pnpm --filter web e2e:sign`; `SIGN_SHOTS=1` also writes
// screenshots to e2e/shots/sign. No server: the tests answer from pages.json, the recorded pages of the real one.
export default defineConfig({
  testDir: ".",
  testMatch: "*.sign.ts",
  outputDir: "../shots/sign-results",
  workers: 1,
  use: { channel: "chrome", baseURL: "https://ket.example.com" },
});
