// The built content (`.data/<version>/`, written by scripts/data.mjs) as the server reads it. Paths come from URLs,
// so a page is read only when the site index lists it.
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import type { PageData, Site } from "./types.ts";

const dataDir = () => process.env.DOCS_DATA_DIR ?? join(process.cwd(), ".data", "latest");

let site: Promise<Site> | null = null;
const pages = new Map<string, Promise<PageData>>();
const CACHE = 200;

export function getSite(): Promise<Site> {
  site ??= readFile(join(dataDir(), "site.json"), "utf8").then((s) => JSON.parse(s) as Site);
  return site;
}

/** The page at site path `path` ("" = home), or null. */
export async function getPage(path: string): Promise<PageData | null> {
  const s = await getSite();
  if (!Object.hasOwn(s.pages, path)) return null;
  let p = pages.get(path);
  if (!p) {
    p = readFile(join(dataDir(), "pages", `${path || "index"}.json`), "utf8").then(
      (t) => JSON.parse(t) as PageData,
    );
    if (pages.size >= CACHE) pages.delete(pages.keys().next().value as string);
    pages.set(path, p);
  }
  return p;
}

/** Normalizes a URL path below the base: no slashes at the ends, `README`/`index` mean their folder. */
export function pagePath(raw: string): string {
  let p: string;
  try {
    p = decodeURIComponent(raw);
  } catch {
    return raw;
  }
  p = p.replace(/^\/+|\/+$/g, "");
  if (p === "README" || p === "index") return "";
  return p.replace(/\/(README|index)$/, "");
}
