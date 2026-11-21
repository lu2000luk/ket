import { readdirSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";

export function walk(dir, ext) {
  const out = [];
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, e.name);
    if (e.isDirectory()) out.push(...walk(p, ext));
    else if (e.name.endsWith(ext)) out.push(p);
  }
  return out.sort();
}

/** Fenced blocks of one markdown file: { info, body, line } where line is the 1-based line of the first body line. */
export function fences(file) {
  const out = [];
  let cur = null;
  readFileSync(file, "utf8")
    .split(/\r?\n/)
    .forEach((text, i) => {
      if (!cur) {
        const m = /^```([^`]*)$/.exec(text);
        if (m) cur = { info: m[1].trim(), body: [], line: i + 2 };
      } else if (/^```\s*$/.test(text)) {
        out.push({ ...cur, body: cur.body.join("\n") });
        cur = null;
      } else cur.body.push(text);
    });
  return out;
}

export const rel = (root, p) => relative(root, p).replaceAll("\\", "/");

export function run(name, errors) {
  if (errors.length) {
    console.error(
      `${name}: ${errors.length} problem(s)\n${errors.map((e) => `  ${e}`).join("\n")}`,
    );
    process.exit(1);
  }
  console.log(`${name}: ok`);
}
