import { defineConfig } from "@playwright/test";

// The public legal pages in a browser (22 §13.4, roadmap #425): `pnpm --filter web e2e:legal`; `LEGAL_SHOTS=1` also
// writes screenshots to e2e/shots/legal. No server: the tests answer from pages.json, the recorded pages of the real one.
export default defineConfig({
  testDir: ".",
  testMatch: "*.legal.ts",
  outputDir: "../shots/legal-results",
  workers: 1,
  use: { channel: "chrome", baseURL: "https://ket.example.com", javaScriptEnabled: false },
});
