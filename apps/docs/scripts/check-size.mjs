// check:size (30 §16): file-size budgets of a built `docker` target, gzip level 9. A CI file check, not a timing:
// initial JS of a prose page ≤ 90 KB gz, the app it starts on demand ≤ 135 KB gz, CSS ≤ 20 KB gz, prerendered HTML of a reference page ≤ 150 KB, search index
// per version ≤ 600 KB gz, `llms-full.txt` ≤ 5 MB; the try-it core (panel and mock worker) ≤ 120 KB gz, each validator
// chunk ≤ 60 KB gz (30 §8.5), the script runner's worker with its chunks ≤ 250 KB gz (30 §8.6) and a docs bundle ≤ 64 MB.
//   pnpm --filter @ket/docs build && pnpm --filter @ket/docs check:size
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

const client = resolve(fileURLToPath(new URL("../build/client", import.meta.url)));
const KB = 1024;
const gz = (file) => gzipSync(readFileSync(file), { level: 9 }).length;
const walk = (dir) =>
  readdirSync(dir, { withFileTypes: true }).flatMap((e) =>
    e.isDirectory() ? walk(join(dir, e.name)) : [join(dir, e.name)],
  );
const files = walk(client);
const html = files.filter((f) => f.endsWith("index.html"));
const problems = [];

// the scripts a prose page loads by itself: script tags, module preloads and the imports of inline module scripts.
// The app (React, React Router, the page's modules) waits inert in `#app-entry` for the first control the reader
// reaches (app/boot.js) and has its own budget: wide reference pages start it at load.
const size = (srcs) =>
  [...new Set(srcs)]
    .filter((s) => s.includes("/assets/"))
    .reduce((n, s) => n + gz(join(client, s.slice(s.indexOf("assets/")))), 0);
const imports = (code) => [...code.matchAll(/"([^"\s]+\.js)"/g)].map((m) => m[1]);
const prose = html.find((f) => /[\\/]guides[\\/][^\\/]+[\\/]index\.html$/.test(f)) ?? html[0];
const page = readFileSync(prose, "utf8");
const js = size([
  ...[...page.matchAll(/(?:href|src)="([^"]+\.js)"/g)].map((m) => m[1]),
  ...[...page.matchAll(/<script[^>]*type="module"[^>]*>([\s\S]*?)<\/script>/g)].flatMap((m) =>
    imports(m[1]),
  ),
]);
if (!js) problems.push(`no script found in ${prose}`);
const entry = /<script[^>]*id="app-entry"[^>]*>[\s\S]*?<\/script>/.exec(page)?.[0] ?? "";
const app = size([
  ...(/data-preload="([^"]*)"/.exec(entry)?.[1].split(" ") ?? []),
  ...imports(entry),
]);
if (!app) problems.push(`no app entry found in ${prose}`);
if (js > 90 * KB) problems.push(`initial JS ${(js / KB).toFixed(1)} KB gz > 90 KB (${prose})`);
if (app > 135 * KB) problems.push(`app ${(app / KB).toFixed(1)} KB gz > 135 KB (${prose})`);
const css = files.filter((f) => f.endsWith(".css")).reduce((n, f) => n + gz(f), 0);
if (css > 20 * KB) problems.push(`CSS ${(css / KB).toFixed(1)} KB gz > 20 KB`);
let largest = 0;
for (const f of html.filter((f) => /[\\/]reference[\\/]/.test(f))) {
  largest = Math.max(largest, statSync(f).size);
  if (statSync(f).size > 150 * KB)
    problems.push(`${f}: ${(statSync(f).size / KB).toFixed(1)} KB > 150 KB`);
}
const tryit = files
  .filter((f) => /[\\/](?:panel|worker)-[\w-]+\.js$/.test(f))
  .reduce((n, f) => n + gz(f), 0);
if (tryit > 120 * KB) problems.push(`try-it core ${(tryit / KB).toFixed(1)} KB gz > 120 KB`);
let validators = 0;
for (const f of files.filter((f) => /[\\/]mock-v-[^\\/]+\.js$/.test(f))) {
  validators = Math.max(validators, gz(f));
  if (gz(f) > 60 * KB) problems.push(`${f}: ${(gz(f) / KB).toFixed(1)} KB gz > 60 KB`);
}
const runner = files
  .filter((f) => /[\\/]runner-[^\\/]+\.js$/.test(f))
  .reduce((n, f) => n + gz(f), 0);
if (!runner) problems.push("no runner-*.js chunk: the script runner's worker is missing");
if (runner > 250 * KB) problems.push(`script runner ${(runner / KB).toFixed(1)} KB gz > 250 KB`);

const indexes = files.filter((f) => /[\\/]_search[\\/][^\\/]+\.json$/.test(f));
if (!indexes.length) problems.push("no search index in build/client/_search");
const index = Math.max(0, ...indexes.map(gz));
for (const f of indexes)
  if (gz(f) > 600 * KB) problems.push(`${f}: ${(gz(f) / KB).toFixed(1)} KB gz > 600 KB`);

const llmsFull = resolve(
  fileURLToPath(new URL("../.data/latest/llms/llms-full.txt", import.meta.url)),
);
const full = existsSync(llmsFull) ? statSync(llmsFull).size : 0;
if (!full) problems.push("no .data/latest/llms/llms-full.txt");
if (full > 5 * KB * KB) problems.push(`llms-full.txt ${(full / KB / KB).toFixed(2)} MB > 5 MB`);

for (const f of files.filter((f) => /[\\/]bundles[\\/]ket-docs-[^\\/]+\.tar\.gz$/.test(f)))
  if (statSync(f).size > 64 * KB * KB)
    problems.push(`${f}: ${(statSync(f).size / KB / KB).toFixed(1)} MB > 64 MB`);

console.log(
  `check:size: llms-full.txt ${(full / KB / KB).toFixed(2)} MB, initial JS ${(js / KB).toFixed(1)} KB gz (app on first use ${(app / KB).toFixed(1)} KB gz), largest reference page ${(largest / KB).toFixed(1)} KB, CSS ${(css / KB).toFixed(1)} KB gz, try-it core ${(tryit / KB).toFixed(1)} KB gz, largest validators ${(validators / KB).toFixed(1)} KB gz, search index ${(index / KB).toFixed(1)} KB gz, script runner ${(runner / KB).toFixed(1)} KB gz`,
);
if (problems.length) {
  console.error(problems.join("\n"));
  process.exit(1);
}
