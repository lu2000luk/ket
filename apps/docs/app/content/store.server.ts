// The built content (`.data/<version>/`, written by scripts/data.mjs) as the server reads it. Paths come from URLs,
// so a page or llms file is read only when the site index lists it. Other versions are siblings of the served data
// directory, listed in `.data/versions.json` (30 §11.1); `version` absent or empty means the served one, and a version
// may be named by its key (`latest`, `1.2`, `next`) or its label (`1.4`).
import { existsSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import type { OpDescribe } from "./mcp-data.ts";
import { loadIndex, type SearchIndex } from "./search.ts";
import type { PageData, Site } from "./types.ts";
import { findVersion, type Version } from "./versions.ts";

const dataDir = () => process.env.DOCS_DATA_DIR ?? join(process.cwd(), ".data", "latest");

const CACHE = 200;
const json = <T>(file: string) => readFile(file, "utf8").then((t) => JSON.parse(t) as T);

// one cache per (version, kind); a failed read is dropped so the next request tries again
const cache = new Map<string, Promise<unknown>>();
function cached<T>(key: string, load: () => Promise<T>): Promise<T> {
  let p = cache.get(key) as Promise<T> | undefined;
  if (!p) {
    p = load();
    p.catch(() => cache.delete(key));
    if (cache.size >= CACHE) cache.delete(cache.keys().next().value as string);
    cache.set(key, p);
  }
  return p;
}

let site: Promise<Site> | null = null;

/** The served version's site index. */
export function getSite(): Promise<Site> {
  site ??= json<Site>(join(dataDir(), "site.json"));
  return site;
}

let versions: Promise<Version[]> | null = null;

/** The built versions, `next` first, then newest first; a build without a manifest is its served version alone. */
export function getVersions(): Promise<Version[]> {
  versions ??= (async () => {
    const file = join(dirname(dataDir()), "versions.json");
    if (existsSync(file)) return json<Version[]>(file);
    const s = await getSite();
    return [
      {
        version: s.label ?? "",
        key: s.version,
        prefix: "",
        ref: s.ref ?? "HEAD",
        commit: "",
        date: "",
        latest: true,
        checkout: true,
      },
    ];
  })();
  return versions;
}

/** One version's data directory, or null when the name is unknown or that version was not built. */
async function dirOf(version?: string | null): Promise<string | null> {
  const served = await getSite();
  if (!version || version === served.version) return dataDir();
  const v = findVersion(await getVersions(), version);
  if (!v) return null;
  if (v.key === served.version) return dataDir();
  const dir = join(dirname(dataDir()), v.key);
  return existsSync(join(dir, "site.json")) ? dir : null;
}

/** The site index of `version`, or null when it was not built. */
export async function getVersionSite(version?: string | null): Promise<Site | null> {
  const dir = await dirOf(version);
  if (!dir) return null;
  if (dir === dataDir()) return getSite();
  return cached(`${dir}:site`, () => json<Site>(join(dir, "site.json")));
}

/** The page at site path `path` ("" = home) of `version`, or null. */
export async function getPage(path: string, version?: string | null): Promise<PageData | null> {
  const [s, dir] = await Promise.all([getVersionSite(version), dirOf(version)]);
  if (!s || !dir || !Object.hasOwn(s.pages, path)) return null;
  return cached(`${dir}:page:${path}`, () =>
    json<PageData>(join(dir, "pages", `${path || "index"}.json`)),
  );
}

/** The search index of `version` (default: the served one), or null when that version was not built. */
export async function getSearch(version?: string | null): Promise<SearchIndex | null> {
  const dir = await dirOf(version);
  if (!dir || !existsSync(join(dir, "search.json"))) return null;
  return cached(`${dir}:search`, () => readFile(join(dir, "search.json"), "utf8").then(loadIndex));
}

/** An llms file (`llms.txt`, `<tab>/llms-full.txt`, …) of `version`, or null when the build has none by that name. */
export async function getLlms(file: string, version?: string | null): Promise<string | null> {
  const [s, dir] = await Promise.all([getVersionSite(version), dirOf(version)]);
  if (!s || !dir || !(s.llms ?? []).includes(file)) return null;
  return cached(`${dir}:llms:${file}`, () => readFile(join(dir, "llms", file), "utf8"));
}

/** The `ops_describe` data of `version` (tool name → description), or null. */
export async function getOps(version?: string | null): Promise<Record<string, OpDescribe> | null> {
  const dir = await dirOf(version);
  if (!dir || !existsSync(join(dir, "ops.json"))) return null;
  return cached(`${dir}:ops`, () => json<Record<string, OpDescribe>>(join(dir, "ops.json")));
}

/** `script-api.json` of `version`, or null. */
export async function getScriptApi(
  version?: string | null,
): Promise<Record<string, unknown> | null> {
  const dir = await dirOf(version);
  if (!dir || !existsSync(join(dir, "script-api.json"))) return null;
  return cached(`${dir}:script`, () => json<Record<string, unknown>>(join(dir, "script-api.json")));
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
