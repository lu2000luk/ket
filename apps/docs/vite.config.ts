import netlifyReactRouter from "@netlify/vite-plugin-react-router";
import { reactRouter } from "@react-router/dev/vite";
import tailwindcss from "@tailwindcss/vite";
import { defineConfig } from "vite";
import { siteBase } from "./app/base.ts";
import { runnerShims } from "./app/runner/shims/plugin.ts";

// the script runner's worker (30 §8.6) and everything only it loads
const RUNNER = /[\\/](?:app[\\/]runner|runtime[\\/]script-api|cli[\\/]src[\\/]local)[\\/]/;

// Assets live under the docs base too (`/docs/assets/…`), so the site works behind Ket's `/docs` proxy (30 §13).
// The Netlify target adds that host's plugin, which writes the server function (30 §12.1).
export default defineConfig({
  base: siteBase(process.env.DOCS_BASE) === "/" ? "/" : `${siteBase(process.env.DOCS_BASE)}/`,
  plugins: [
    runnerShims(),
    tailwindcss(),
    reactRouter(),
    ...(process.env.DOCS_TARGET === "netlify" ? [netlifyReactRouter()] : []),
  ],
  // the try-it worker (30 §8) loads each tag's spec and validators on demand, so it must stay an ES module;
  // the prefixes let check:size find its chunks (`mock-`, `mock-v-`, and `runner-` for the script runner's)
  worker: {
    format: "es",
    plugins: () => [runnerShims()],
    rolldownOptions: {
      output: {
        entryFileNames: (c) =>
          `assets/${RUNNER.test(c.facadeModuleId ?? "") ? "runner-" : ""}[name]-[hash].js`,
        chunkFileNames: (c) =>
          c.moduleIds.some((m) => RUNNER.test(m))
            ? "assets/runner-[name]-[hash].js"
            : `assets/mock-${c.facadeModuleId?.includes("/validators/") ? "v-" : ""}[name]-[hash].js`,
      },
    },
  },
});
