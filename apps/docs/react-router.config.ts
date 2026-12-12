import { existsSync, readFileSync } from "node:fs";
import type { Config } from "@react-router/dev/config";
import { siteBase } from "./app/base.ts";
import type { Site } from "./app/content/types.ts";

// 30 §5.1 step 3 and §12.1: every page of `.data/latest` (written by scripts/data.mjs) is prerendered, old paths
// as redirects. `DOCS_TARGET` picks the output: `docker` (default) keeps a server for `react-router-serve`, which
// renders on request from the same data and answers the dynamic routes; static hosts also get the markdown twins
// and `_config.js` as files. Other targets' adapters are #607.
const target = process.env.DOCS_TARGET ?? "docker";
const base = siteBase(process.env.DOCS_BASE);

function paths(): string[] {
  const file = new URL("./.data/latest/site.json", import.meta.url);
  if (!existsSync(file))
    throw new Error("run `node scripts/data.mjs` first (pnpm --filter @ket/docs build does)");
  const site = JSON.parse(readFileSync(file, "utf8")) as Site;
  const pages = Object.keys(site.pages);
  const out = [...pages.map((p) => `/${p}`), ...Object.keys(site.aliases).map((a) => `/${a}`)];
  if (target !== "docker")
    out.push(
      ...pages.map((p) => `/${p || "index"}.md`),
      ...(site.llms ?? []).map((f) => `/${f}`),
      "/_config.js",
    );
  return out;
}

export default {
  appDirectory: "app",
  ssr: target !== "static",
  // with the trailing slash: the preview server that prerenders requires the basename to start with Vite's `base`
  basename: base === "/" ? "/" : `${base}/`,
  prerender: { paths, concurrency: 4 },
} satisfies Config;
