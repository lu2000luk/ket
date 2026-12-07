import viteReact from "@vitejs/plugin-react";
import { defineConfig } from "vitest/config";
import { iconSets } from "./icon-sets.ts";

// Component/route tests against a mocked API client (src/test/api.ts); no Start plugin, no server.
export default defineConfig({
  resolve: { tsconfigPaths: true },
  plugins: [viteReact(), iconSets()],
  test: {
    environment: "happy-dom",
    include: ["src/**/*.test.{ts,tsx}"],
    setupFiles: ["src/test/setup.ts"],
    // iframes (the UI Kit preview frame) stay empty: no server to load their src from
    environmentOptions: { happyDOM: { settings: { disableIframePageLoading: true } } },
    restoreMocks: true,
    // a multi-step route test is ~2 s of real rendering here and several times that on a loaded CI runner
    testTimeout: 20_000,
    // Monaco under happy-dom, not our code: its overview ruler finds no 2D canvas, and its WebKit clipboard
    // workaround cancels promises happy-dom's clipboard never reads
    onUnhandledError: (e) =>
      !(
        (e.stack ?? "").includes("monaco-editor") &&
        (e.name === "Canceled" || (e.stack ?? "").includes("decorationsOverviewRuler"))
      ),
  },
});
