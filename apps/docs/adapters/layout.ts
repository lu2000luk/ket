// Shared output shaping for the static hosts (30 §12.1). React Router prerenders below the base (`build/client/docs/…`)
// while Vite writes assets and `public/` at the client root, which react-router-serve mounts at the base; a static
// host serves the directory as is, so everything moves below the base, the host files stay at the root, and the
// prerendered `_404` page becomes the hosts' `404.html`.
import {
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, relative, sep } from "node:path";

/** The four static-host targets; `docker` keeps the react-router-serve layout. */
export const TARGETS = ["static", "cloudflare", "netlify", "vercel"] as const;
export type Target = (typeof TARGETS)[number] | "docker";

/** Files a host reads at the root of what it publishes. */
export const HOST_FILES = ["_redirects", "_headers", "_routes.json", "404.html"];

/** The routes a function answers on the hosts that have one (30 §12.1): the MCP, the search API and the no-JS
 * search page. Every page is a prerendered file. */
export const DYNAMIC = ["mcp", "api/search", "search"];

/** `/docs` → `docs`, `/` → "". */
export const baseDir = (base: string) => base.replace(/^\/+|\/+$/g, "");

/** `base` + `path` as a URL path (`/docs/mcp`, `/mcp`). */
export const at = (base: string, path: string) => `${base === "/" ? "" : base}/${path}`;

/** Every file below `dir`, as `/`-separated paths relative to it. */
export function walk(dir: string): string[] {
  if (!existsSync(dir)) return [];
  const out: string[] = [];
  const visit = (d: string) => {
    for (const e of readdirSync(d, { withFileTypes: true })) {
      const p = join(d, e.name);
      if (e.isDirectory()) visit(p);
      else out.push(relative(dir, p).split(sep).join("/"));
    }
  };
  visit(dir);
  return out;
}

/** Moves `from` to `to`, merging directories; a file already at `to` is replaced. */
function moveInto(from: string, to: string) {
  if (!existsSync(to)) {
    mkdirSync(dirname(to), { recursive: true });
    renameSync(from, to);
    return;
  }
  if (lstatSync(from).isDirectory() && lstatSync(to).isDirectory()) {
    for (const name of readdirSync(from)) moveInto(join(from, name), join(to, name));
    rmSync(from, { recursive: true, force: true });
    return;
  }
  rmSync(to, { recursive: true, force: true });
  renameSync(from, to);
}

/** Puts every file of `client` at its URL path and writes `404.html` (at the root and below the base). */
export function publishLayout(client: string, base: string) {
  const dir = baseDir(base);
  // the SPA fallback of the `static` target (ssr off): pages are prerendered and `404.html` replaces it
  rmSync(join(client, "__spa-fallback.html"), { force: true });
  if (dir) {
    const first = dir.split("/")[0];
    // with a base, the client root has no page of its own: its `index.html` is that fallback
    rmSync(join(client, "index.html"), { force: true });
    for (const name of readdirSync(client)) {
      if (name === first || HOST_FILES.includes(name)) continue;
      moveInto(join(client, name), join(client, dir, name));
    }
  }
  const page = join(client, dir, "_404", "index.html");
  if (!existsSync(page)) throw new Error(`adapters: ${page} is missing (the _404 prerender)`);
  const html = readFileSync(page, "utf8");
  writeFileSync(join(client, "404.html"), html);
  if (dir) writeFileSync(join(client, dir, "404.html"), html);
  rmSync(join(client, dir, "_404"), { recursive: true, force: true });
  rmSync(join(client, dir, "_404.data"), { force: true });
}

/** Content-Security-Policy of every target (30 §12.1); React Router's hydration data is an inline script. */
export const CSP =
  "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: https:; connect-src 'self'; worker-src 'self' blob:; frame-ancestors 'self'; base-uri 'self'";

export const SECURITY: Record<string, string> = {
  "Content-Security-Policy": CSP,
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "strict-origin-when-cross-origin",
};

export const IMMUTABLE = "public, max-age=31536000, immutable";

/** The `_headers` file of Cloudflare Pages and Netlify (same syntax): security headers everywhere, hashed assets
 * cached for a year. Pages and HTML keep the hosts' revalidating default; both hosts type `.md` as `text/markdown`. */
export function headersFile(base: string): string {
  const lines = ["/*", ...Object.entries(SECURITY).map(([k, v]) => `  ${k}: ${v}`)];
  lines.push(at(base, "assets/*"), `  Cache-Control: ${IMMUTABLE}`);
  return `${lines.join("\n")}\n`;
}
