import { defineConfig } from "vite";

const lib = (id: string) =>
  /\/uplot\//.test(id)
    ? "lib-uplot"
    : /\/(echarts|zrender)\//.test(id)
      ? "lib-echarts"
      : /@tanstack\+charts|@tanstack\/charts|\/d3-/.test(id)
        ? "lib-tanstack"
        : undefined;

// Standalone bench pages (no TanStack Start, no app code). Chunks are split per lib so
// sizes.mjs can report "JS gz added" per candidate.
export default defineConfig({
  root: __dirname,
  // points1m imports the app's chart data contract (src/components/charts/data.ts)
  resolve: { tsconfigPaths: true, alias: { "@": `${__dirname}/../src` } },
  build: {
    outDir: "dist",
    emptyOutDir: true,
    rollupOptions: {
      input: ["index.html", "grid.html"].map((f) => `${__dirname}/${f}`),
      output: { manualChunks: lib },
    },
  },
  server: { port: 19401, strictPort: true },
});
