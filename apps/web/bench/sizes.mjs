// S-UI1 "JS gz added" row: builds bench/ and prints gzip KB of every emitted chunk
// (each lib is its own lazy chunk; shared d3/zrender pieces show as separate chunks).
import { execSync } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";
import { gzipSync } from "node:zlib";

execSync("node node_modules/vite/bin/vite.js build --config bench/vite.config.ts", {
  stdio: "ignore",
});
const dir = "bench/dist/assets";
const out = {};
for (const f of readdirSync(dir).filter((f) => f.endsWith(".js"))) {
  out[f] = Number((gzipSync(readFileSync(`${dir}/${f}`)).length / 1024).toFixed(1));
}
console.table(out);
