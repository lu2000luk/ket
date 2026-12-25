// Stand-in for Phoenix's SPA plug (01 D12, 08 U1) until KetWeb.Endpoint exists. Rules to mirror in Elixir:
//  - /assets/* : hashed, `immutable`, 1 year; a missing asset is a real 404 (never the shell)
//  - /emoji/* : the Twemoji files, named by code point (new art only with a Twemoji upgrade): 1 week
//  - precompressed .br/.gz picked by Accept-Encoding
//  - any other GET without a static-file extension (so /releases/web@1.4.3 too) falls back to _shell.html (200, no-cache)
//  - strict CSP on every response; /ui-preview.html (the UI Kit preview frame) gets PREVIEW_CSP

import { existsSync, readFileSync, statSync } from "node:fs";
import { createServer } from "node:http";
import { extname, join, normalize } from "node:path";

const root = join(import.meta.dirname, "..", "dist", "client");
const port = Number(process.env.PORT ?? 19402);
const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".woff2": "font/woff2",
  ".ttf": "font/ttf",
  ".json": "application/json",
  ".svg": "image/svg+xml",
};
export const CSP = [
  "default-src 'none'",
  "script-src 'self'",
  // Monaco injects <style> elements and style attributes (no nonce support): it needs 'unsafe-inline' here.
  // The gallery alone passes with plain "style-src 'self'": run with CSP_STYLE="style-src 'self'" to see both.
  process.env.CSP_STYLE ?? "style-src 'self' 'unsafe-inline'",
  "font-src 'self'",
  "img-src 'self' data: blob:",
  "connect-src 'self'",
  "worker-src 'self'",
  // blob: a PDF the server sent inline (legal documents), shown in the browser's own viewer
  "frame-src 'self' blob:",
  "manifest-src 'self'",
  "base-uri 'none'",
  "form-action 'self'",
  "frame-ancestors 'none'",
].join("; ");
// The UI Kit preview frame (public/ui-preview.html, sandboxed: opaque origin) imports the compiled item as data: modules
// and its CSS as inline styles; only the dashboard may frame it.
export const PREVIEW_CSP = [
  "default-src 'none'",
  "script-src 'self' data: blob:",
  "style-src 'self' 'unsafe-inline' data: blob:",
  "font-src data: blob:",
  "img-src data: blob:",
  "media-src data: blob:",
  "base-uri 'none'",
  "form-action 'none'",
  "frame-ancestors 'self'",
].join("; ");

function pick(path) {
  const p = normalize(join(root, path));
  return p.startsWith(root) && existsSync(p) && statSync(p).isFile() ? p : null;
}

createServer((req, res) => {
  const path = decodeURIComponent(new URL(req.url, "http://x").pathname);
  let file = pick(path === "/" ? "/_shell.html" : path);
  if (!file && !path.startsWith("/assets/") && !(extname(path) in TYPES))
    file = pick("/_shell.html");
  const base = {
    "Content-Security-Policy": path === "/ui-preview.html" ? PREVIEW_CSP : CSP,
    "X-Content-Type-Options": "nosniff",
    Vary: "Accept-Encoding",
  };
  if (!file) return res.writeHead(404, base).end("not found");
  const ae = req.headers["accept-encoding"] ?? "";
  const enc =
    /\bbr\b/.test(ae) && pick(`${file.slice(root.length)}.br`)
      ? "br"
      : /\bgzip\b/.test(ae) && pick(`${file.slice(root.length)}.gz`)
        ? "gzip"
        : null;
  const body = readFileSync(enc ? `${file}.${enc === "br" ? "br" : "gz"}` : file);
  res
    .writeHead(200, {
      ...base,
      "Content-Type": TYPES[extname(file)] ?? "application/octet-stream",
      ...(enc && { "Content-Encoding": enc }),
      "Cache-Control": path.startsWith("/assets/")
        ? "public, max-age=31536000, immutable"
        : path.startsWith("/emoji/")
          ? "public, max-age=604800"
          : "no-cache",
    })
    .end(body);
}).listen(port, "127.0.0.1");
