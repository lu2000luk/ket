// npm imports through esm.sh, as the server resolves them (03 §9.2 step 2, §15.2; Ket.Scripts.Deps): exact versions
// pinned in `.ket/deps.lock.json` (the same lock shape `ket scripts push` sends), files cached in `.ket/deps/`.
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { CliError } from "../errors.ts";

export interface LockEntry {
  version: string;
  range: string;
  entries: Record<string, string>;
  files: Record<string, string>;
  types: string | null;
}
export type Lock = Record<string, LockEntry>;

const TARGET = "es2024";
const MAX_FILES = 500;
const MAX_BYTES = 20 * 1024 * 1024;
const PKG = /^(@[a-z0-9][a-z0-9._~-]*\/)?[a-z0-9][a-z0-9._~-]*$/i;
const IMPORT = /(\bfrom\s*|\bimport\s*\(\s*|\bimport\s*)(["'])([^"'\n]+)\2/g;

const sha256 = (s: string) => createHash("sha256").update(s).digest("hex");
/** The bundle-local file of an esm path: `deps/<16 hex of sha256(path)>.mjs` (same names as the server's). */
export const local = (path: string) => `deps/${sha256(path).slice(0, 16)}.mjs`;

export function split(spec: string): [string, string] | null {
  const parts = spec.split("/");
  const n = spec.startsWith("@") ? 2 : 1;
  const pkg = parts.slice(0, n).join("/");
  const rest = parts.slice(n);
  const sub = rest.length ? `/${rest.join("/")}` : "";
  if (!PKG.test(pkg) || (sub && !/^(\/[A-Za-z0-9._@~+-]+)+$/.test(sub))) return null;
  return [pkg, sub];
}

/** npm range check for lock reuse: `^`, `~`, x-ranges, comparators and `||`; unreadable ranges re-resolve. */
export function satisfies(v: string, range: string): boolean {
  if (["latest", "*", "", "x"].includes(range.trim())) return true;
  const ver = parse(v);
  if (!ver) return false;
  return range.split("||").some((alt) => {
    const cs = alt
      .trim()
      .replace(/(>=|<=|>|<|=|\^|~)\s+/g, "$1")
      .split(/\s+/)
      .filter(Boolean);
    return cs.length > 0 && cs.every((c) => comparator(ver, c));
  });
}

type V = [number, number, number];
const parse = (s: string): V | null => {
  const m = /^v?(\d+)\.(\d+)\.(\d+)(?:[-+].*)?$/.exec(s);
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
};
const cmp = (a: V, b: V) => a[0] - b[0] || a[1] - b[1] || a[2] - b[2];

function comparator(v: V, c: string): boolean {
  const m = /^(\^|~|>=|<=|>|<|=)?v?(\d+|[xX*])(?:\.(\d+|[xX*]))?(?:\.(\d+|[xX*]))?$/.exec(c);
  if (!m) return false;
  const num = (s?: string) => (s === undefined || /[xX*]/.test(s) ? null : Number(s));
  const [ma, mi, pa] = [num(m[2]), num(m[3]), num(m[4])];
  const lo: V = [ma ?? 0, mi ?? 0, pa ?? 0];
  const between = (hi: V) => cmp(v, lo) >= 0 && cmp(v, hi) < 0;
  switch (m[1]) {
    case "^":
      if (ma === null) return true;
      if (ma > 0 || mi === null) return between([ma + 1, 0, 0]);
      if (mi > 0 || pa === null) return between([0, mi + 1, 0]);
      return between([0, 0, pa + 1]);
    case "~":
      if (ma === null) return true;
      return mi === null ? between([ma + 1, 0, 0]) : between([ma, mi + 1, 0]);
    case ">=":
      return cmp(v, lo) >= 0;
    case ">":
      return cmp(v, lo) > 0;
    case "<":
      return cmp(v, lo) < 0;
    case "<=":
      return cmp(v, lo) <= 0;
    default:
      if (ma === null) return true;
      if (mi === null) return between([ma + 1, 0, 0]);
      if (pa === null) return between([ma, mi + 1, 0]);
      return cmp(v, lo) === 0;
  }
}

export interface ResolveOptions {
  /** esm.sh base URL (`KET_ESM_URL`, default https://esm.sh) */
  base?: string;
  /** package → npm range (package.json dependencies; default latest) */
  ranges?: Record<string, string>;
  lock?: Lock;
  update?: boolean;
  /** where fetched files are cached (`.ket/deps`) and the deps are written for bundling */
  dir: string;
  fetch?: typeof fetch;
}

export interface Resolved {
  lock: Lock;
  /** specifier → absolute file path, for esbuild aliases */
  aliases: Record<string, string>;
  fetched: number;
  cached: number;
}

/** Resolves and pins `specifiers` the way the server does; throws an Error naming the package on failure. */
export async function resolveDeps(specifiers: string[], o: ResolveOptions): Promise<Resolved> {
  const base = (o.base ?? "https://esm.sh").replace(/\/+$/, "");
  const get = o.fetch ?? fetch;
  const cache = join(o.dir, "cache");
  mkdirSync(cache, { recursive: true });
  const memo = new Map<string, string>();
  const types = new Map<string, string>();
  const st = { bytes: 0, fetched: 0, cached: 0 };

  const http = async (
    path: string,
    stopAtExact = false,
    hops = 0,
  ): Promise<{ body: string; path: string; types: string | null }> => {
    if (hops >= 5) throw new Error("too many redirects");
    const res = await get(base + path, {
      redirect: "manual",
      headers: { "user-agent": "ket-cli" },
    });
    if ([301, 302, 303, 307, 308].includes(res.status)) {
      const loc = res.headers.get("location");
      const target = loc ? new URL(loc, base + path) : null;
      if (!target || target.origin !== new URL(base).origin)
        throw new Error("esm.sh redirected to another origin");
      const basePath = new URL(base).pathname.replace(/\/$/, "");
      const next = target.pathname.replace(basePath, "") + target.search;
      if (stopAtExact && /@\d+\.\d+\.\d+/.test(next)) return { body: "", path: next, types: null };
      return http(next, stopAtExact, hops + 1);
    }
    if (res.status !== 200) throw new Error(`esm.sh answered ${res.status} for ${path}`);
    const body = await res.text();
    st.bytes += body.length;
    if (st.bytes > MAX_BYTES) throw new Error("dependencies are over 20 MB");
    return { body, path, types: res.headers.get("x-typescript-types") };
  };

  const load = async (path: string, sha?: string): Promise<string> => {
    const m = memo.get(path);
    if (m !== undefined) return m;
    const file = sha && join(cache, sha);
    let src: string | undefined;
    if (file && existsSync(file)) {
      const c = readFileSync(file, "utf8");
      if (sha256(c) === sha) {
        src = c;
        st.cached++;
      }
    }
    if (src === undefined) {
      const r = await http(path);
      if (sha && sha256(r.body) !== sha)
        throw new Error(`integrity check failed for ${path}: its sha256 differs from the lock`);
      src = r.body;
      st.fetched++;
      if (r.types) types.set(path, r.types);
      writeFileSync(join(cache, sha256(src)), src);
    }
    memo.set(path, src);
    return src;
  };

  const toPath = (spec: string, from: string): string | null => {
    if (spec.startsWith("//")) return null;
    if (spec.startsWith("/")) return spec;
    if (spec.startsWith(".")) {
      const u = new URL(spec, `http://x${from}`);
      return u.pathname + u.search;
    }
    return spec.startsWith(`${base}/`) ? spec.slice(base.length) : null;
  };
  const importsOf = (src: string, from: string) =>
    [...src.matchAll(IMPORT)].map((m) => toPath(m[3], from)).filter((p): p is string => p !== null);

  const groups = new Map<string, [string, string][]>();
  for (const s of new Set(specifiers)) {
    const sp = split(s);
    if (!sp) throw new Error(`${JSON.stringify(s)} is not an npm package specifier`);
    groups.set(sp[0], [...(groups.get(sp[0]) ?? []), [s, sp[1]]]);
  }

  const lock: Lock = {};
  const prev = o.update ? {} : (o.lock ?? {});
  for (const [pkg, specs] of groups) {
    const range = o.ranges?.[pkg] ?? "latest";
    const locked = prev[pkg] && satisfies(prev[pkg].version, range) ? prev[pkg] : undefined;
    try {
      let version = locked?.version;
      let pkgTypes: string | null = null;
      if (!version) {
        if (parse(range)) version = range;
        else {
          const path = ["latest", "*", ""].includes(range)
            ? `/${pkg}`
            : `/${pkg}@${encodeURIComponent(range)}`;
          const r = await http(`${path}?target=${TARGET}`, true);
          const esc = pkg.replace(/[.*+?^${}()|[\]\\/]/g, "\\$&");
          const found =
            new RegExp(`^/(?:v\\d+/)?${esc}@([0-9][^/?#]*)`).exec(r.path) ??
            new RegExp(`["'/](?:v\\d+/)?${esc}@([0-9][^/?#"']*)[/?"']`).exec(r.body);
          if (!found || !parse(found[1])) throw new Error("esm.sh answered no exact version");
          version = found[1];
          pkgTypes = r.types;
        }
      }
      const entries: Record<string, string> = {};
      for (const [spec, sub] of specs)
        entries[spec] = locked?.entries[spec] ?? `/${pkg}@${version}${sub}?target=${TARGET}`;
      const files: Record<string, string> = {};
      let frontier = [...new Set(Object.values(entries))];
      const seen = new Set<string>();
      while (frontier.length) {
        for (const p of frontier) seen.add(p);
        if (seen.size > MAX_FILES) throw new Error(`more than ${MAX_FILES} dependency files`);
        const srcs = await Promise.all(frontier.map((p) => load(p, locked?.files[p])));
        frontier.forEach((p, i) => {
          files[p] = sha256(srcs[i]);
        });
        frontier = [
          ...new Set(srcs.flatMap((s, i) => importsOf(s, frontier[i])).filter((p) => !seen.has(p))),
        ];
      }
      const t = Object.values(entries)
        .map((p) => types.get(p))
        .find(Boolean);
      lock[pkg] = { version, range, entries, files, types: pkgTypes ?? t ?? locked?.types ?? null };
    } catch (e) {
      throw new CliError(
        `cannot resolve ${pkg}@${range}: ${(e as Error).message}`,
        "check the name and version of the import and that this machine reaches esm.sh, or install the package in the project",
      );
    }
  }

  // write the rewritten modules where esbuild can alias them
  const out = join(o.dir, "deps");
  mkdirSync(out, { recursive: true });
  for (const entry of Object.values(lock))
    for (const path of Object.keys(entry.files)) {
      const src = memo.get(path) ?? "";
      const body = src.replace(IMPORT, (whole, kw: string, q: string, spec: string) => {
        const p = toPath(spec, path);
        return p ? `${kw}${q}./${local(p).slice(5)}${q}` : whole;
      });
      writeFileSync(join(o.dir, local(path)), `// esm.sh ${path}\n${body}`);
    }
  const aliases: Record<string, string> = {};
  for (const entry of Object.values(lock))
    for (const [spec, path] of Object.entries(entry.entries))
      aliases[spec] = join(o.dir, local(path));
  return { lock, aliases, fetched: st.fetched, cached: st.cached };
}
