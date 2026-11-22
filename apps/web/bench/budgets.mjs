// UP1/UP2/UP3 bundle budgets (08 §2.12), a size check: never run by agents (owner rule), run by CI/owner:
//   pnpm --filter web build && pnpm --filter web bench:budgets
// Reads Vite's client manifest (build.manifest), sums gzip of each entry's static import closure:
//   shell = the entry chunk(s) the _shell.html loads (UP1 <= 160 kB gz)
//   route = each src/routes/* chunk minus the shell (UP2 <= 70 kB gz; insight routes <= 95 kB gz)
//   lazy  = the Monaco editor chunk (UP3-editor <= 2.3 MB gz), other lazy chunks listed for review
// Exits 1 when a budget is exceeded.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { gzipSync } from "node:zlib";

const dist = "dist/client";
const manifest = JSON.parse(readFileSync(join(dist, ".vite/manifest.json"), "utf8"));
const gz = new Map();
const size = (file) => {
  if (!gz.has(file)) gz.set(file, gzipSync(readFileSync(join(dist, file)), { level: 9 }).length);
  return gz.get(file);
};
const closure = (key, seen = new Set()) => {
  const c = manifest[key];
  if (!c || seen.has(c.file)) return seen;
  seen.add(c.file);
  for (const css of c.css ?? []) seen.add(css);
  for (const i of c.imports ?? []) closure(i, seen);
  return seen;
};
const kb = (n) => Number((n / 1024).toFixed(1));
const sum = (files) => [...files].reduce((a, f) => a + size(f), 0);

const shell = new Set();
for (const [k, c] of Object.entries(manifest)) if (c.isEntry) closure(k, shell);
const rows = [{ chunk: "shell (UP1)", gz_kb: kb(sum(shell)), budget_kb: 160 }];
for (const [k, c] of Object.entries(manifest)) {
  if (!c.isDynamicEntry) continue;
  const own = [...closure(k)].filter((f) => !shell.has(f));
  const route = k.includes("src/routes/");
  const insight = /routes\/.*insights/.test(k);
  const editor = /monaco|editor/.test(k);
  rows.push({
    chunk: k,
    gz_kb: kb(sum(own)),
    budget_kb: route ? (insight ? 95 : 70) : editor ? 2355 : null,
  });
}
console.table(rows);
const over = rows.filter((r) => r.budget_kb != null && r.gz_kb > r.budget_kb);
if (over.length) {
  console.error(`over budget: ${over.map((r) => r.chunk).join(", ")}`);
  process.exit(1);
}
