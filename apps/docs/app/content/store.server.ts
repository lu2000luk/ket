// The built content (`.data/<version>/`, written by scripts/data.mjs) as the server reads it. Paths come from URLs,
// so a page or llms file is read only when the site index lists it. Other versions are siblings of the served data
// directory, listed in `.data/versions.json` (30 §11.1); `version` absent or empty means the served one, and a version
// may be named by its key (`latest`, `1.2`, `next`) or its label (`1.4`).
import { existsSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import type { OpDescribe } from "./mcp-data.ts";
import { loadIndex, type SearchIndex } from "./search.ts";
import type { PageData, Site } from "./types.ts";
import { findVersion, type Version } from "./versions.ts";

/** Reads one file of `.data/` by its path below `.data/` (`latest/site.json`, `versions.json`); null when absent. */
export type DataReader = (rel: string) => Promise<string | null>;

/** The Cloudflare Pages function has no files: it sets the `ASSETS` binding here and the data is read from the
 * `<base>/_data/` copy the cloudflare target publishes (30 §12.1, adapters/pages.ts). */
export const ASSETS_KEY = "__KET_DOCS_ASSETS__";
type Assets = { fetch: (url: string) => Promise<Response> };
const assets = () => (globalThis as Record<string, unknown>)[ASSETS_KEY] as Assets | undefined;

const has = (file: string) => {
  try {
    return existsSync(file);
  } catch {
    return false;
  }
};

/** The served version's data directory: `DOCS_DATA_DIR`, else `.data/latest` in the working directory or above the
 * server build (a Vercel or Netlify function keeps `build/server` and `.data` side by side, but not the cwd). */
function dataDir(): string {
  if (process.env.DOCS_DATA_DIR) return process.env.DOCS_DATA_DIR;
  const cwd = join(process.cwd(), ".data", "latest");
  if (has(join(cwd, "site.json"))) return cwd;
  try {
    let dir = dirname(fileURLToPath(import.meta.url));
    for (let i = 0; i < 4; i++, dir = dirname(dir)) {
      const d = join(dir, ".data", "latest");
      if (has(join(d, "site.json"))) return d;
    }
  } catch {
    // no file URL (a bundled worker)
  }
  return cwd;
}

let reader: { read: DataReader; served: string } | null = null;

function source() {
  const a = assets();
  if (a) {
    const base = import.meta.env.BASE_URL ?? "/";
    return {
      served: "latest",
      read: async (rel: string) => {
        // any origin: the binding serves by path
        const res = await a.fetch(new URL(`${base}_data/${rel}`, "https://assets.invalid").href);
        return res.ok ? res.text() : null;
      },
    };
  }
  const dir = dataDir();
  return {
    served: basename(dir),
    read: (rel: string) =>
      readFile(join(dirname(dir), ...rel.split("/")), "utf8").catch((e: NodeJS.ErrnoException) => {
        if (e.code === "ENOENT") return null;
        throw e;
      }),
  };
}

/** Replaces where the data is read from (tests); `null` goes back to the default. Clears every cache. */
export function setDataReader(read: DataReader | null, served = "latest") {
  reader = read ? { read, served } : null;
  cache.clear();
  site = null;
  versions = null;
}

function data() {
  reader ??= source();
  return reader;
}

async function text(rel: string): Promise<string> {
  const t = await data().read(rel);
  if (t === null) throw new Error(`docs data: ${rel} is missing`);
  return t;
}
const json = <T>(rel: string) => text(rel).then((t) => JSON.parse(t) as T);

const CACHE = 200;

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
  if (!site) {
    site = json<Site>(`${data().served}/site.json`);
    site.catch(() => {
      site = null;
    });
  }
  return site;
}

let versions: Promise<Version[]> | null = null;

/** The built versions, `next` first, then newest first; a build without a manifest is its served version alone. */
export function getVersions(): Promise<Version[]> {
  versions ??= (async () => {
    const manifest = await data().read("versions.json");
    if (manifest !== null) return JSON.parse(manifest) as Version[];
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

/** One version's directory below `.data/`, or null when the name is unknown or that version was not built. */
async function dirOf(version?: string | null): Promise<string | null> {
  const served = await getSite();
  const own = data().served;
  if (!version || version === served.version) return own;
  const v = findVersion(await getVersions(), version);
  if (!v) return null;
  if (v.key === served.version) return own;
  return (await getVersionSite(v.key)) ? v.key : null;
}

/** The site index of `version`, or null when it was not built. */
export async function getVersionSite(version?: string | null): Promise<Site | null> {
  const served = await getSite();
  if (!version || version === served.version) return served;
  const v = findVersion(await getVersions(), version);
  if (!v) return null;
  if (v.key === served.version) return served;
  return cached(`${v.key}:site`, async () => {
    const t = await data().read(`${v.key}/site.json`);
    return t === null ? null : (JSON.parse(t) as Site);
  });
}

/** The page at site path `path` ("" = home) of `version`, or null. */
export async function getPage(path: string, version?: string | null): Promise<PageData | null> {
  const [s, dir] = await Promise.all([getVersionSite(version), dirOf(version)]);
  if (!s || !dir || !Object.hasOwn(s.pages, path)) return null;
  return cached(`${dir}:page:${path}`, () =>
    json<PageData>(`${dir}/pages/${path || "index"}.json`),
  );
}

/** A file of a version that may be missing (older versions predate it): parsed once, null when absent. */
async function optional<T>(
  version: string | null | undefined,
  kind: string,
  file: string,
  parse: (t: string) => T,
): Promise<T | null> {
  const dir = await dirOf(version);
  if (!dir) return null;
  return cached(`${dir}:${kind}`, async () => {
    const t = await data().read(`${dir}/${file}`);
    return t === null ? null : parse(t);
  });
}

/** The search index of `version` (default: the served one), or null when that version was not built. */
export function getSearch(version?: string | null): Promise<SearchIndex | null> {
  return optional(version, "search", "search.json", loadIndex);
}

/** An llms file (`llms.txt`, `<tab>/llms-full.txt`, …) of `version`, or null when the build has none by that name. */
export async function getLlms(file: string, version?: string | null): Promise<string | null> {
  const [s, dir] = await Promise.all([getVersionSite(version), dirOf(version)]);
  if (!s || !dir || !(s.llms ?? []).includes(file)) return null;
  return cached(`${dir}:llms:${file}`, () => text(`${dir}/llms/${file}`));
}

/** The `ops_describe` data of `version` (tool name → description), or null. */
export function getOps(version?: string | null): Promise<Record<string, OpDescribe> | null> {
  return optional(version, "ops", "ops.json", (t) => JSON.parse(t) as Record<string, OpDescribe>);
}

/** `script-api.json` of `version`, or null. */
export function getScriptApi(version?: string | null): Promise<Record<string, unknown> | null> {
  return optional(
    version,
    "script",
    "script-api.json",
    (t) => JSON.parse(t) as Record<string, unknown>,
  );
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
