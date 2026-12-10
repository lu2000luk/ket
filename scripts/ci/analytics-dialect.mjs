// analytics-dialect (11 §3.4, 01 §3.4): outside server/lib/ket/analytics/**, no Elixir string literal in server/lib may
// contain a ClickHouse-only token; the SQL comes from Ket.Analytics.Dialect instead. Docs (@moduledoc/@doc), comments,
// regex sigils and the code inside #{...} are not literals. `{name:Type}` placeholders are the neutral placeholder form
// every backend renders (Dialect.render/2), so they are not flagged.
//
// scripts/ci/analytics-dialect.baseline.txt: `allow <path> <reason>` for SQL that stays ClickHouse-only (a customer's
// ClickHouse), and `<path> <count> <issue>` for files that still hold ClickHouse SQL until the named issue moves them
// behind the dialect. A count is a ratchet: more fails (new ClickHouse SQL), fewer fails too (lower the baseline).
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { rel, run, walk } from "./lib.mjs";

export const TOKENS = [
  ["FINAL", /\bFINAL\b/g],
  ["SAMPLE", /\bSAMPLE\s/g],
  ["ARRAY JOIN", /\bARRAY\s+JOIN\b/g],
  ["arrayJoin(", /\barrayJoin\(/g],
  ["windowFunnel(", /\bwindowFunnel\(/g],
  ["argMax/argMin", /\bargM(?:ax|in)\w*\(/g],
  ["uniq", /\buniq\w*\(/g],
  ["toStartOf", /\btoStartOf\w*/g],
  ["JSONExtract", /\bJSONExtract\w*/g],
  ["FORMAT", /\bFORMAT\s+[A-Z][A-Za-z]+/g],
  ["SETTINGS", /\bSETTINGS\b/g],
  ["ALTER TABLE", /\bALTER\s+TABLE\b/g],
  // not after or before a dot: OTel names such as "db.system.name" or "system.cpu.utilization" are not system tables
  ["system.", /(?<![\w.])system\.[a-z_]+(?![\w.])/g],
];

const OPEN = { "(": ")", "[": "]", "{": "}", "<": ">" };
const DOC = /@(?:moduledoc|doc|typedoc|shortdoc)\s*$/;

/** The string literals of Elixir source `src`: [{line, text}] with interpolations blanked. */
export function literals(src) {
  const out = [];
  let i = 0;
  const line = (at) => src.slice(0, at).split("\n").length;

  // code until `stop` (a `}` closing an interpolation) or the end
  function code(stopAtBrace) {
    let depth = 0;
    while (i < src.length) {
      const c = src[i];
      if (c === "#") {
        while (i < src.length && src[i] !== "\n") i++;
        continue;
      }
      if (c === "?" && !/[\w?!]/.test(src[i - 1] ?? " ")) {
        i += src[i + 1] === "\\" ? 3 : 2;
        continue;
      }
      if (c === "{") depth++;
      if (c === "}") {
        if (stopAtBrace && depth === 0) return i++;
        depth--;
      }
      if (c === '"' || c === "'") {
        const doc = DOC.test(src.slice(Math.max(0, i - 40), i));
        const start = i;
        const triple = src.startsWith(c.repeat(3), i);
        const text = str(triple ? c.repeat(3) : c, true);
        if (c === '"' && !doc) out.push({ line: line(start), text });
        continue;
      }
      if (c === "~" && /[A-Za-z]/.test(src[i + 1] ?? "")) {
        let j = i + 1;
        while (/[A-Za-z]/.test(src[j])) j++;
        const name = src.slice(i + 1, j);
        const d = src[j];
        const doc = DOC.test(src.slice(Math.max(0, i - 40), i));
        const start = i;
        i = j;
        const triple = (d === '"' || d === "'") && src.startsWith(d.repeat(3), i);
        const close = triple ? d.repeat(3) : (OPEN[d] ?? d);
        const text = str(close, name === name.toLowerCase(), triple ? 3 : 1, OPEN[d] ? d : null);
        while (/[a-zA-Z]/.test(src[i] ?? "")) i++; // modifiers
        if ((name === "s" || name === "S") && !doc) out.push({ line: line(start), text });
        continue;
      }
      i++;
    }
    return i;
  }

  // a literal starting at i (on its opening delimiter); returns its text with interpolations as a space
  function str(close, interp, openLen = close.length, nestOpen = null) {
    i += openLen;
    let text = "";
    let nest = 0;
    while (i < src.length) {
      if (src[i] === "\\") {
        text += src.slice(i, i + 2);
        i += 2;
        continue;
      }
      if (interp && src.startsWith("#{", i)) {
        i += 2;
        code(true);
        text += " ";
        continue;
      }
      if (nestOpen && src[i] === nestOpen) nest++;
      if (src.startsWith(close, i)) {
        if (nest === 0) {
          i += close.length;
          return text;
        }
        nest--;
      }
      text += src[i++];
    }
    return text;
  }

  code(false);
  return out;
}

export function count(src) {
  const hits = [];
  for (const { line, text } of literals(src))
    for (const [name, re] of TOKENS)
      for (const _ of text.matchAll(re)) hits.push({ line, token: name });
  return hits;
}

export function readBaseline(file) {
  const allow = new Map();
  const counts = new Map();
  if (!existsSync(file)) return { allow, counts };
  for (const raw of readFileSync(file, "utf8").split(/\r?\n/)) {
    const l = raw.trim();
    if (!l || l.startsWith("#")) continue;
    const [a, b, ...rest] = l.split(/\s+/);
    if (a === "allow") allow.set(b, rest.join(" "));
    else counts.set(a, Number(b));
  }
  return { allow, counts };
}

export function checkDialect(
  root,
  baselineFile = join(root, "scripts/ci/analytics-dialect.baseline.txt"),
) {
  const errors = [];
  const { allow, counts } = readBaseline(baselineFile);
  const seen = new Set();
  for (const file of walk(join(root, "server/lib"), ".ex")) {
    const path = rel(root, file);
    if (path.startsWith("server/lib/ket/analytics/") || allow.has(path)) continue;
    const hits = count(readFileSync(file, "utf8"));
    const want = counts.get(path) ?? 0;
    if (hits.length) seen.add(path);
    if (hits.length > want) {
      const where = hits
        .slice(0, 5)
        .map((h) => `${h.line} ${h.token}`)
        .join(", ");
      errors.push(
        `${path}: ${hits.length} ClickHouse-only token(s) in string literals (baseline ${want}; ${where}): use Ket.Analytics.dialect()`,
      );
    } else if (hits.length < want)
      errors.push(`${path}: ${hits.length} token(s), baseline says ${want}: lower the baseline`);
  }
  for (const path of counts.keys())
    if (!seen.has(path) && !existsSync(join(root, path)))
      errors.push(`${path}: in the baseline but the file is gone: remove the line`);
  return errors;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const root = resolve(process.argv[2] ?? ".");
  if (process.argv.includes("--baseline")) {
    for (const file of walk(join(root, "server/lib"), ".ex")) {
      const path = rel(root, file);
      if (path.startsWith("server/lib/ket/analytics/")) continue;
      const n = count(readFileSync(file, "utf8")).length;
      if (n) console.log(`${path} ${n}`);
    }
  } else run("analytics-dialect", checkDialect(root));
}
