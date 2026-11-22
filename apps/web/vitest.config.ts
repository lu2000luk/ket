import viteReact from "@vitejs/plugin-react";
import { defineConfig } from "vitest/config";

// Component/route tests against a mocked API client (src/test/api.ts); no Start plugin, no server.
export default defineConfig({
  resolve: { tsconfigPaths: true },
  plugins: [viteReact()],
  test: {
    environment: "happy-dom",
    include: ["src/**/*.test.{ts,tsx}"],
    setupFiles: ["src/test/setup.ts"],
    restoreMocks: true,
  },
});
