// check-docs (08 §4.4 #4, 07 §7): every relative link and #anchor in docs/**/*.md (docs/plan excluded: not bundled,
// llms.txt and the docs MCP skip it) resolves, every file is ≤ 100 KB and every fenced block names its language.
// External links are not fetched here.
//   node scripts/docs/check-docs.mjs
import { existsSync, readFileSync, statSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { rel, run, walk } from "../ci/lib.mjs";
import { anchor } from "./gen-script-ref.mjs";

const MAX_BYTES = 100 * 1024;
const FENCE = /^\s*(`{3,}|~{3,})(.*)$/;

/** docs/**\/*.md without docs/plan, sorted. */
export const docFiles = (root) =>
  walk(join(root, "docs"), ".md").filter((f) => !rel(root, f).startsWith("docs/plan/"));

/** Lines outside fenced blocks ({ text, line }) and the lines of fences without a language. */
function scan(text) {
  const lines = [];
  const bare = [];
  let fence = null;
  text.split(/\r?\n/).forEach((l, i) => {
    const m = FENCE.exec(l);
    if (m && !fence) {
      fence = m[1];
      if (!m[2].trim()) bare.push(i + 1);
    } else if (m && fence && m[1][0] === fence[0] && m[1].length >= fence.length && !m[2].trim())
      fence = null;
    else if (!fence) lines.push({ text: l, line: i + 1 });
  });
  return { lines, bare };
}

const anchorCache = new Map();
/** The anchors a markdown file defines: GitHub heading slugs (with -1, -2 for repeats) and <a id|name>. */
export function anchors(file) {
  if (anchorCache.has(file)) return anchorCache.get(file);
  const set = new Set();
  const seen = new Map();
  for (const { text } of scan(readFileSync(file, "utf8")).lines) {
    for (const m of text.matchAll(/<a\s+(?:id|name)="([^"]+)"/g)) set.add(m[1]);
    const h = /^#{1,6}\s+(.+?)\s*#*\s*$/.exec(text);
    if (!h) continue;
    const base = anchor(h[1].replace(/\[([^\]]*)\]\([^)]*\)/g, "$1"));
    const n = seen.get(base) ?? 0;
    seen.set(base, n + 1);
    set.add(n ? `${base}-${n}` : base);
  }
  anchorCache.set(file, set);
  return set;
}

export function checkDocs(root, files = docFiles(root)) {
  const errors = [];
  for (const file of files) {
    const at = rel(root, file);
    const text = readFileSync(file, "utf8");
    if (Buffer.byteLength(text) > MAX_BYTES) errors.push(`${at}: over 100 KB`);
    const { lines, bare } = scan(text);
    for (const line of bare) errors.push(`${at}:${line}: fenced block without a language`);
    for (const { text: raw, line } of lines) {
      const l = raw.replace(/`[^`]*`/g, ""); // links inside inline code are examples
      const targets = [
        ...[...l.matchAll(/\]\(\s*<([^>]+)>[^)]*\)|\]\(\s*([^)\s]+)[^)]*\)/g)].map(
          (m) => m[1] ?? m[2],
        ),
        ...[...l.matchAll(/^\s*\[[^\]]+\]:\s*(\S+)/g)].map((m) => m[1]),
      ];
      for (const t of targets) {
        const problem = checkTarget(root, file, t);
        if (problem) errors.push(`${at}:${line}: ${t}: ${problem}`);
      }
    }
  }
  return errors;
}

function checkTarget(root, file, target) {
  if (/^[a-z][a-z0-9+.-]*:/i.test(target)) return null; // http:, mailto:, ket:// …
  const [pathPart, hash] = target.split("#", 2);
  let dest = file;
  if (pathPart) {
    const p = decodeURIComponent(pathPart);
    dest = p.startsWith("/") ? join(root, p) : resolve(dirname(file), p);
    if (!existsSync(dest)) return "no such file";
  }
  if (!hash || !dest.endsWith(".md") || statSync(dest).isDirectory()) return null;
  return anchors(dest).has(decodeURIComponent(hash).toLowerCase()) ? null : "no such anchor";
}

if (process.argv[1] === fileURLToPath(import.meta.url))
  run("check-docs", checkDocs(resolve(fileURLToPath(new URL("../../", import.meta.url)))));
