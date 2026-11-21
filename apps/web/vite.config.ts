import { tanstackStart } from "@tanstack/react-start/plugin/vite";
import viteReact from "@vitejs/plugin-react";
import { defineConfig } from "vite";

// SPA mode (01 D12): static output served by Phoenix; no Node server.
export default defineConfig({
  plugins: [tanstackStart({ spa: { enabled: true } }), viteReact()],
});
