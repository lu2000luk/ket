// Vercel (30 §12.2): an own Build Output API v3 writer.
// shortcut: own writer because @vercel/react-router 1.3.7 peers React Router 7; switch to the preset once it
// supports 8.x.
// `.vercel/output/static` is the laid-out `build/client`; one Node.js function, `_ket-docs-api.func`, holds the
// server build bundled with its dependencies (Vite, `ssr.noExternal`) and a copy of `.data`; `config.json` sends the
// aliases as 301s, sets headers, serves files first, then the dynamic routes to the function, then `404.html`.
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { at, DYNAMIC, IMMUTABLE, publishLayout, SECURITY, walk } from "./layout.ts";

export const VERCEL_FUNCTION = "_ket-docs-api";
/** The query parameter carrying the original path through the rewrite to the function. */
export const PATH_PARAM = "__ket_path";

const esc = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

export interface VercelRoute {
  src?: string;
  dest?: string;
  status?: number;
  headers?: Record<string, string>;
  continue?: boolean;
  handle?: "filesystem" | "miss" | "rewrite" | "hit" | "error" | "resource";
}

/** `config.json` of the Build Output API v3. `files` are the static files (for the `index.html` path overrides). */
export function vercelConfig(
  base: string,
  redirects: { from: string; to: string }[],
  files: string[],
) {
  const root = base === "/" ? "" : base;
  const routes: VercelRoute[] = [
    ...redirects.map((r) => ({
      src: `^${esc(r.from.replace(/\/$/, ""))}/?$`,
      status: 301,
      headers: { Location: r.to },
    })),
    {
      src: `^${esc(root)}/(?:assets|(?:(?:next|v/[^/]+)/)?_sections)/.*$`,
      headers: { "Cache-Control": IMMUTABLE },
      continue: true,
    },
    {
      src: "^/.*\\.md$",
      headers: {
        "Content-Type": "text/markdown; charset=utf-8",
        "Cache-Control": "public, max-age=300",
      },
      continue: true,
    },
    {
      src: "^/.*\\.txt$",
      headers: { "Content-Type": "text/plain; charset=utf-8" },
      continue: true,
    },
    { src: "^/.*$", headers: SECURITY, continue: true },
    { handle: "filesystem" },
    {
      src: `^(${DYNAMIC.map((p) => esc(at(base, p))).join("|")})/?$`,
      dest: `/${VERCEL_FUNCTION}?${PATH_PARAM}=$1`,
    },
    { src: "^/.*$", dest: "/404.html", status: 404 },
  ];
  const overrides: Record<string, { path: string }> = {};
  for (const f of files)
    if (f.endsWith("/index.html")) overrides[f] = { path: f.slice(0, -"/index.html".length) };
  return { version: 3, routes, overrides };
}

export const vcConfig = {
  runtime: "nodejs24.x",
  handler: "index.mjs",
  launcherType: "Nodejs",
  shouldAddHelpers: false,
  supportsResponseStreaming: true,
};

export async function writeVercel(app: string, base: string) {
  const client = join(app, "build", "client");
  publishLayout(client, base, app);
  const out = join(app, ".vercel", "output");
  rmSync(out, { recursive: true, force: true });
  const statics = join(out, "static");
  cpSync(client, statics, {
    recursive: true,
    filter: (src) => !src.endsWith("_redirects"),
  });
  const func = join(out, "functions", `${VERCEL_FUNCTION}.func`);
  mkdirSync(func, { recursive: true });
  const { build } = await import("vite");
  await build({
    configFile: false,
    root: app,
    logLevel: "warn",
    publicDir: false,
    define: { "process.env.NODE_ENV": JSON.stringify("production") },
    ssr: { noExternal: true, target: "node" },
    build: {
      ssr: join(app, "adapters", "vercel-entry.mjs"),
      outDir: func,
      emptyOutDir: false,
      minify: false,
      copyPublicDir: false,
      rolldownOptions: { output: { entryFileNames: "index.mjs" } },
    },
  });
  // the server finds `.data/latest` next to its bundle (app/content/store.server.ts)
  cpSync(join(app, ".data"), join(func, ".data"), {
    recursive: true,
    filter: (src) => !src.endsWith("redirects.json"),
  });
  writeFileSync(join(func, ".vc-config.json"), `${JSON.stringify(vcConfig, null, 2)}\n`);
  const redirects = JSON.parse(readFileSync(join(app, ".data", "redirects.json"), "utf8"));
  const files = walk(statics);
  writeFileSync(
    join(out, "config.json"),
    `${JSON.stringify(vercelConfig(base, redirects, files), null, 2)}\n`,
  );
}
