import tailwindcss from "@tailwindcss/vite";
import { tanstackStart } from "@tanstack/react-start/plugin/vite";
import viteReact from "@vitejs/plugin-react";
import { defineConfig } from "vite";

// SPA mode (01 D12): static output served by Phoenix; no Node server.
export default defineConfig({
  resolve: { tsconfigPaths: true },
  // .vite/manifest.json feeds bench/budgets.mjs (08 §2.12 UP1-UP3)
  build: { manifest: true },
  // `just dev-win` sets KET_DEV_API: the dev server forwards API, ingest, flag and AI paths to the dmix server
  server: process.env.KET_DEV_API
    ? {
        proxy: Object.fromEntries(
          ["/api", "/i", "/f", "/c", "/ofrep", "/ai"].map((p) => [
            p,
            { target: process.env.KET_DEV_API, ws: true },
          ]),
        ),
      }
    : undefined,
  plugins: [tailwindcss(), tanstackStart({ spa: { enabled: true } }), viteReact()],
});
