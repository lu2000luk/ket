import netlifyReactRouter from "@netlify/vite-plugin-react-router";
import { reactRouter } from "@react-router/dev/vite";
import tailwindcss from "@tailwindcss/vite";
import { defineConfig } from "vite";
import { siteBase } from "./app/base.ts";

// Assets live under the docs base too (`/docs/assets/…`), so the site works behind Ket's `/docs` proxy (30 §13).
// The Netlify target adds that host's plugin, which writes the server function (30 §12.1).
export default defineConfig({
  base: siteBase(process.env.DOCS_BASE) === "/" ? "/" : `${siteBase(process.env.DOCS_BASE)}/`,
  plugins: [
    tailwindcss(),
    reactRouter(),
    ...(process.env.DOCS_TARGET === "netlify" ? [netlifyReactRouter()] : []),
  ],
});
