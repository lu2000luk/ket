// S-UI2 sizes (a size, not a timing): gzip bytes from the built SPA (run `pnpm build` first).
//  shell  = JS the _shell.html loads (UP1: <= 160 kB gz)
//  monaco = the lazy editor chunk(s) + the workers it spawns (UP3: Monaco + TS worker <= 1.4 MB gz)
import { readdirSync, readFileSync, statSync } from "node:fs";
import { gzipSync } from "node:zlib";

const dist = "dist/client";
const assets = readdirSync(`${dist}/assets`).filter((f) => f.endsWith(".js"));
const gz = (f) => gzipSync(readFileSync(`${dist}/assets/${f}`), { level: 9 }).length;
const br = (f) => statSync(`${dist}/assets/${f}.br`).size; // precompressed by postbuild.mjs
const kb = (n) => Number((n / 1024).toFixed(1));

const shellHtml = readFileSync(`${dist}/_shell.html`, "utf8");
const shell = new Set([...shellHtml.matchAll(/\/assets\/([^"]+\.js)"/g)].map((m) => m[1]));
const bytes = Object.fromEntries(assets.map((f) => [f, gz(f)]));
const sum = (fs) => fs.reduce((a, f) => a + bytes[f], 0);
const sumBr = (fs) => fs.reduce((a, f) => a + br(f), 0);

const workers = assets.filter((f) => /\.worker-/.test(f));
const ts = workers.filter((f) => f.startsWith("ts.worker"));
const editorWorker = workers.filter((f) => f.startsWith("editor.worker"));
// Language chunks are tiny and fetched per language; the editor core is the biggest non-worker lazy chunk.
const lazy = assets.filter((f) => !shell.has(f) && !workers.includes(f));
const core = lazy.sort((a, b) => bytes[b] - bytes[a])[0];

console.table({
  "shell JS gz (kB)": kb(sum([...shell])),
  "monaco core chunk gz (kB)": kb(bytes[core]),
  "monaco core chunk file": core,
  "all other lazy JS gz (kB, incl. per-language)": kb(sum(lazy) - bytes[core]),
  "ts.worker gz (kB)": kb(sum(ts)),
  "editor.worker gz (kB)": kb(sum(editorWorker)),
  "json.worker gz (kB)": kb(sum(workers.filter((f) => f.startsWith("json.worker")))),
  "core + ts + editor worker gz (kB), UP3 comparable": kb(
    bytes[core] + sum(ts) + sum(editorWorker),
  ),
  "same, brotli (kB), what Phoenix serves": kb(sumBr([core, ...ts, ...editorWorker])),
});
