import { existsSync, readFileSync } from "node:fs";
import type { Config } from "@react-router/dev/config";
import { siteBase } from "./app/base.ts";
import type { Site } from "./app/content/types.ts";
import type { Version } from "./app/content/versions.ts";

// 30 §5.1 step 3 and §12.1: every page of every version in `.data/` (written by scripts/data.mjs) is prerendered,
// the latest at `/<path>` and the others below their prefix (`/v/1.2/<path>`, `/next/<path>`), old paths as
// redirects. `DOCS_TARGET` picks the output: `docker` (default) keeps a server for `react-router-serve`, which
// renders on request from the same data and answers the dynamic routes; static hosts also get the markdown twins
// and `_config.js` as files, and `buildEnd` shapes the output for the host (adapters/, 30 §12.1, §12.2).
const target = process.env.DOCS_TARGET ?? "docker";
const base = siteBase(process.env.DOCS_BASE);

const read = <T>(rel: string) =>
  JSON.parse(readFileSync(new URL(`./.data/${rel}`, import.meta.url), "utf8")) as T;

function paths(): string[] {
  if (!existsSync(new URL("./.data/latest/site.json", import.meta.url)))
    throw new Error("run `node scripts/data.mjs` first (pnpm --filter @ket/docs build does)");
  const versions = existsSync(new URL("./.data/versions.json", import.meta.url))
    ? read<Version[]>("versions.json")
    : [{ key: "latest", prefix: "" }];
  const out: string[] = [];
  for (const v of versions) {
    const site = read<Site>(`${v.key}/site.json`);
    const at = (p: string) => (v.prefix ? `/${v.prefix}${p ? `/${p}` : ""}` : `/${p}`);
    const pages = Object.keys(site.pages);
    out.push(...pages.map(at), ...Object.keys(site.aliases).map(at));
  }
  if (target !== "docker") out.push("/_config.js", "/sitemap.xml", "/robots.txt", "/_404");
  return out;
}

export default {
  appDirectory: "app",
  // on for `static` too: the server build only prerenders (route `headers` and the `_health` loader are invalid with
  // ssr off), and only `build/client` is published
  ssr: true,
  // with the trailing slash: the preview server that prerenders requires the basename to start with Vite's `base`
  basename: base === "/" ? "/" : `${base}/`,
  prerender: { paths, concurrency: 4 },
  // hosts route only `mcp` and `api/search` to a function, so the client gets the whole (small) manifest up front
  // instead of asking `__manifest`
  routeDiscovery: target === "docker" ? { mode: "lazy" } : { mode: "initial" },
  // Workers have no Node streams: the web entry (renderToReadableStream) serves the Pages function
  future: { unstable_enableNodeReadableStream: target === "cloudflare" },
  async buildEnd({ viteConfig }) {
    if (target === "docker") return;
    const { adapt } = await import("./adapters/index.ts");
    await adapt(target, { app: viteConfig.root, base });
  },
} satisfies Config;
