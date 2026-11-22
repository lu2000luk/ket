import tailwindcss from "@tailwindcss/vite";
import { tanstackStart } from "@tanstack/react-start/plugin/vite";
import viteReact from "@vitejs/plugin-react";
import { defineConfig } from "vite";

// SPA mode (01 D12): static output served by Phoenix; no Node server.
export default defineConfig({
  resolve: { tsconfigPaths: true },
  // .vite/manifest.json feeds bench/budgets.mjs (08 §2.12 UP1-UP3)
  build: { manifest: true },
  plugins: [tailwindcss(), tanstackStart({ spa: { enabled: true } }), viteReact()],
});
