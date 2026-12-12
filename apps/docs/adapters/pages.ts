// Cloudflare Pages (30 §12.1): `build/client` is the output directory and `functions/[[path]].ts` the one Pages
// Function. `_routes.json` sends only the dynamic routes to it, so pages never invoke it; the function reads the
// data through the `ASSETS` binding from the `<base>/_data/` copy written here (Workers have no files).
import { cpSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { at, baseDir, DYNAMIC, headersFile, publishLayout } from "./layout.ts";

/** Pages' limit on files per deployment (30 §16 `check:targets`). */
export const PAGES_MAX_FILES = 20_000;
/** Pages' limits on `_routes.json` rules and static `_redirects` lines. */
export const PAGES_MAX_RULES = 100;
export const PAGES_MAX_REDIRECTS = 2_000;

export function routesJson(base: string) {
  return { version: 1, include: DYNAMIC.map((p) => at(base, p)), exclude: [] as string[] };
}

export function writePages(app: string, base: string) {
  const client = join(app, "build", "client");
  publishLayout(client, base, app);
  writeFileSync(join(client, "_headers"), headersFile(base));
  writeFileSync(join(client, "_routes.json"), `${JSON.stringify(routesJson(base), null, 2)}\n`);
  const data = join(client, baseDir(base), "_data");
  rmSync(data, { recursive: true, force: true });
  cpSync(join(app, ".data"), data, {
    recursive: true,
    filter: (src) => !src.endsWith("redirects.json"),
  });
}
