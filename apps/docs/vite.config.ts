import { reactRouter } from "@react-router/dev/vite";
import tailwindcss from "@tailwindcss/vite";
import { defineConfig } from "vite";
import { siteBase } from "./app/base.ts";

// Assets live under the docs base too (`/docs/assets/…`), so the site works behind Ket's `/docs` proxy (30 §13).
export default defineConfig({
  base: siteBase(process.env.DOCS_BASE) === "/" ? "/" : `${siteBase(process.env.DOCS_BASE)}/`,
  plugins: [tailwindcss(), reactRouter()],
  // the try-it worker (30 §8) loads each tag's spec and validators on demand, so it must stay an ES module;
  // the prefixes let check:size find its chunks
  worker: {
    format: "es",
    rolldownOptions: {
      output: {
        chunkFileNames: (c) =>
          `assets/mock-${c.facadeModuleId?.includes("/validators/") ? "v-" : ""}[name]-[hash].js`,
      },
    },
  },
});
