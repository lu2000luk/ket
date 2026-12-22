// Script sources on disk: `scripts/<slug>.ts` (one file) or `scripts/<slug>/index.ts` (a directory, every source
// file uploaded), tests `*.test.ts` beside them and never uploaded. `scripts/<slug>/ket.external.json` is a script
// another tool runs.
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, sep } from "node:path";

export interface ScriptSource {
  slug: string;
  dir: string;
  entry: string;
  /** upload paths → text, the entry as `index.ts`/`index.js` for single-file scripts */
  files(): Record<string, string>;
  entryName: string;
  kind: "file" | "dir";
  /** no code: another tool runs its hooks (12 §5), so nothing here can load it */
  external?: true;
}

const SRC = /\.(ts|mts|cts|tsx|js|mjs|cjs|jsx|json)$/;
const TEST = /\.test\.(ts|mts|js|mjs)$/;
const ENTRY = ["index.ts", "index.js", "index.mts", "index.mjs"];
const EXTERNAL = "ket.external.json";

export function findScripts(dir: string): ScriptSource[] {
  if (!existsSync(dir)) return [];
  const out: ScriptSource[] = [];
  for (const name of readdirSync(dir).sort()) {
    const p = join(dir, name);
    if (existsSync(join(p, EXTERNAL))) {
      const entry = join(p, EXTERNAL);
      out.push({
        slug: name,
        dir: p,
        entry,
        entryName: EXTERNAL,
        kind: "dir",
        external: true,
        files: () => ({ [EXTERNAL]: readFileSync(entry, "utf8") }),
      });
    } else if (statSync(p).isDirectory()) {
      const entry = ENTRY.find((e) => existsSync(join(p, e)));
      if (!entry) continue;
      out.push({
        slug: name,
        dir: p,
        entry: join(p, entry),
        entryName: entry,
        kind: "dir",
        files: () => walk(p),
      });
    } else if (/\.(ts|js|mts|mjs)$/.test(name) && !TEST.test(name) && !name.endsWith(".d.ts")) {
      const slug = name.replace(/\.[^.]+$/, "");
      const entryName = name.endsWith("js") ? "index.js" : "index.ts";
      out.push({
        slug,
        dir,
        entry: p,
        entryName,
        kind: "file",
        files: () => ({ [entryName]: readFileSync(p, "utf8") }),
      });
    }
  }
  return out;
}

/** The scripts the local runtime can load: those with code. */
export const localScripts = (dir: string) => findScripts(dir).filter((s) => !s.external);

function walk(root: string, d = root, out: Record<string, string> = {}) {
  for (const name of readdirSync(d).sort()) {
    const p = join(d, name);
    if (name === "node_modules" || name.startsWith(".")) continue;
    if (statSync(p).isDirectory()) walk(root, p, out);
    else if (
      SRC.test(name) &&
      !TEST.test(name) &&
      !name.endsWith(".d.ts") &&
      name !== "package.json"
    )
      out[relative(root, p).split(sep).join("/")] = readFileSync(p, "utf8");
  }
  return out;
}

/** Test files under `dir` whose path contains `pattern` (all when none). */
export function findTests(dir: string, pattern?: string): string[] {
  const out: string[] = [];
  const rec = (d: string) => {
    if (!existsSync(d)) return;
    for (const name of readdirSync(d).sort()) {
      const p = join(d, name);
      if (name === "node_modules" || name.startsWith(".")) continue;
      if (statSync(p).isDirectory()) rec(p);
      else if (TEST.test(name) && (!pattern || p.includes(pattern))) out.push(p);
    }
  };
  rec(dir);
  return out;
}

/** The script a test file exercises: `foo.test.ts` → `foo.ts`, a test inside `<slug>/` → that script's entry. */
export function scriptForTest(test: string, scripts: ScriptSource[]): ScriptSource | undefined {
  const base = test.replace(TEST, "");
  return (
    scripts.find((s) => s.kind === "file" && s.entry.replace(/\.[^.]+$/, "") === base) ??
    scripts.find((s) => s.kind === "dir" && test.startsWith(s.dir + sep))
  );
}
