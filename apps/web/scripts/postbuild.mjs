// Post-build for the SPA that Phoenix serves (S-UI2):
//  1. TanStack Start's prerendered _shell.html carries inline <script>s (scroll restoration, stream bootstrap).
//     Move each into a content-hashed file under /assets so CSP can stay `script-src 'self'`.
//  2. Precompress text assets (.br + .gz) for Phoenix to serve by Accept-Encoding.
import { createHash } from "node:crypto";
import { readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { extname, join } from "node:path";
import { brotliCompressSync, constants, gzipSync } from "node:zlib";

const dist = "dist/client";
const shellPath = join(dist, "_shell.html");

let n = 0;
const shell = readFileSync(shellPath, "utf8").replace(
  /<script(?![^>]*\ssrc=)([^>]*)>([\s\S]*?)<\/script>/g,
  (_m, attrs, body) => {
    const name = `boot-${createHash("sha256").update(body).digest("hex").slice(0, 10)}.js`;
    writeFileSync(join(dist, "assets", name), body);
    n++;
    return `<script${attrs} src="/assets/${name}"></script>`;
  },
);
writeFileSync(shellPath, shell);
if (/<script(?![^>]*\ssrc=)/.test(shell)) throw new Error("inline script left in _shell.html");

const TEXT = new Set([".js", ".css", ".html", ".json", ".svg", ".ttf", ".map", ".txt"]);
const walk = (d) =>
  readdirSync(d).flatMap((f) =>
    statSync(join(d, f)).isDirectory() ? walk(join(d, f)) : [join(d, f)],
  );
let files = 0;
for (const f of walk(dist)) {
  if (!TEXT.has(extname(f))) continue;
  const buf = readFileSync(f);
  writeFileSync(
    `${f}.br`,
    brotliCompressSync(buf, { params: { [constants.BROTLI_PARAM_QUALITY]: 11 } }),
  );
  writeFileSync(`${f}.gz`, gzipSync(buf, { level: 9 }));
  files++;
}
console.log(`postbuild: externalized ${n} inline scripts, precompressed ${files} files`);
