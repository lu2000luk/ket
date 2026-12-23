import tailwindcss from "@tailwindcss/vite";
import { tanstackStart } from "@tanstack/react-start/plugin/vite";
import viteReact from "@vitejs/plugin-react";
import { defineConfig } from "vite";
import { iconSets } from "./icon-sets.ts";

// SPA mode (01 D12): static output served by Phoenix; no Node server.
export default defineConfig({
  resolve: { tsconfigPaths: true },
  // .vite/manifest.json feeds bench/budgets.mjs (08 §2.12 UP1-UP3)
  build: { manifest: true },
  // `just dev-win` sets KET_DEV_API: the dev server forwards API, ingest, flag and AI paths to the dmix server
  server: process.env.KET_DEV_API
    ? {
        // the MCP endpoint and its OAuth server too; `/oauth/consent` stays the SPA's route
        proxy: Object.fromEntries(
          [
            "/api",
            "/i",
            "/f",
            "/c",
            "/ofrep",
            "/otlp",
            "/logpush",
            "/ai",
            "/mcp",
            "^/docs(/|$)",
            "/llms.txt",
            "/llms-full.txt",
            "/.well-known",
            "^/oauth/(authorize|token|register|revoke)",
            // edge redirects and UI Kit files; anchored so dashboard routes like /logs stay in the SPA
            "^/(l|r)/[^/]+$",
            "^/l/v1/",
            "^/u/v1/",
            // the signature hands of the public signing pages, drawn by the countersign pad too
            "^/p/v1/",
          ].map((p) => [p, { target: process.env.KET_DEV_API, ws: true }]),
        ),
      }
    : undefined,
  plugins: [tailwindcss(), tanstackStart({ spa: { enabled: true } }), viteReact(), iconSets()],
});
