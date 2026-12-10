// The zero-config tracing fixture (21 §6.2, roadmap #407): one Node server on three origins.
// http://localhost:<port>/ is a customer page running @ket/js (bundled from source, lazy chunks split) with buttons
// that fetch and XHR its own /api, fetch a third-party origin (http://localhost:<port+1>, not in propagate_origins),
// evaluate flags and change the route. http://127.0.0.1:<port> is a fake Ket host: /f/v1/bootstrap with tracing on
// (propagate_origins ["self"]), /f/v1/evaluate, /i/v1/* swallowed and a mock OTLP receiver at /otlp/v1/traces.
// /__spans lists the received spans, /__seen the traceparent each path arrived with, /__reset clears both.
// `?consent=opt_in` makes the page wait for a consent decision (nothing may be recorded).
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const pkgs = join(here, "../../../../packages");
const esbuild = createRequire(join(pkgs, "sdk-js/package.json"))("esbuild");
const port = Number(process.env.PORT ?? 19800);
const KET = `http://127.0.0.1:${port}`;
const OTHER = `http://localhost:${port + 1}`;
const PK = "ket_pk_fixture";

const sdk = await esbuild.build({
  entryPoints: [join(pkgs, "sdk-js/src/index.ts"), join(pkgs, "sdk-js/src/tracing.ts")],
  bundle: true,
  splitting: true,
  format: "esm",
  platform: "browser",
  target: "es2022",
  outdir: "/sdk",
  write: false,
  alias: {
    "@ket/wire/decode": join(pkgs, "wire/src/decode.ts"),
    "@ket/wire": join(pkgs, "wire/src/index.ts"),
    "@ket/flags-core": join(pkgs, "flags-core/src/index.ts"),
    "@ket/ui/look": join(pkgs, "ui/src/look.ts"),
    "@ket/ui/survey": join(pkgs, "ui/src/survey/index.ts"),
    "@ket/ui/feedback": join(pkgs, "ui/src/feedback/index.ts"),
    "@ket/ui/consent-banner": join(pkgs, "ui/src/consent-banner/index.ts"),
  },
  logLevel: "error",
});
const sdkFiles = new Map(
  sdk.outputFiles.map((f) => [`/sdk/${f.path.split(/[\\/]/).pop()}`, f.contents]),
);

const page = (
  consent,
) => `<!doctype html><html><head><meta charset="utf-8"><title>Shop</title></head><body>
<main><h1>Shop</h1><img src="/pixel.svg" alt="" width="10" height="10"><p id="out"></p>
<button id="fetch">Fetch</button><button id="xhr">XHR</button><button id="other">Other</button>
<button id="flag">Flag</button><button id="route">Route</button></main>
<script type="module">
import { init } from "/sdk/index.js";
import * as tracing from "/sdk/tracing.js";
const ket = init("${PK}", { host: "${KET}", wire: "json", autocapture: false, crashes: false${consent ? `, consent: "${consent}"` : ""} });
window.ket = ket;
window.tracing = tracing;
const out = (t) => (document.getElementById("out").textContent = t);
document.getElementById("fetch").onclick = () => fetch("/api/data").then((r) => r.text()).then(out);
document.getElementById("xhr").onclick = () => {
  const x = new XMLHttpRequest();
  x.open("GET", "/api/xhr");
  x.onload = () => out(x.responseText);
  x.send();
};
document.getElementById("other").onclick = () => fetch("${OTHER}/third").then((r) => r.text()).then(out);
document.getElementById("flag").onclick = () =>
  tracing.withSpan("checkout", () => fetch("${KET}/f/v1/evaluate", { method: "POST", body: "{}" }).then((r) => r.text()).then(out));
document.getElementById("route").onclick = () => {
  history.pushState({}, "", "/cart");
  fetch("/api/cart").then((r) => r.text()).then(out);
};
</script></body></html>`;

let spans = [];
let resources = [];
let seen = {};
const send = (res, status, type, body, headers = {}) => {
  res.writeHead(status, { "content-type": type, ...headers });
  res.end(body);
};
const cors = {
  "access-control-allow-origin": "*",
  "access-control-allow-headers": "authorization, content-type, traceparent, tracestate",
  "access-control-allow-methods": "GET, POST, OPTIONS",
};
const body = (req) =>
  new Promise((ok) => {
    const parts = [];
    req.on("data", (c) => parts.push(c));
    req.on("end", () => ok(Buffer.concat(parts).toString("utf8")));
  });

const handler = async (req, res) => {
  const u = new URL(req.url, KET);
  const p = u.pathname;
  if (req.method === "OPTIONS") return send(res, 204, "text/plain", "", cors);
  if (p !== "/otlp/v1/traces" && !p.startsWith("/__")) seen[p] = req.headers.traceparent ?? null;
  if (p === "/" || p === "/cart")
    return send(res, 200, "text/html; charset=utf-8", page(u.searchParams.get("consent")));
  if (sdkFiles.has(p)) return send(res, 200, "text/javascript; charset=utf-8", sdkFiles.get(p));
  if (p === "/pixel.svg")
    return send(
      res,
      200,
      "image/svg+xml",
      '<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"/>',
    );
  if (p.startsWith("/api/")) return send(res, 200, "text/plain", `ok ${p}`);
  if (p === "/third") return send(res, 200, "text/plain", "third", cors);
  if (p === "/__spans")
    return send(res, 200, "application/json", JSON.stringify({ spans, resources }), cors);
  if (p === "/__seen") return send(res, 200, "application/json", JSON.stringify(seen), cors);
  if (p === "/__reset") {
    spans = [];
    resources = [];
    seen = {};
    return send(res, 200, "application/json", "{}", cors);
  }
  if (p === "/f/v1/bootstrap")
    return send(
      res,
      200,
      "application/json",
      JSON.stringify({
        consent_region: "DE",
        consent_mode: "opt_in",
        gpc: false,
        tracing: {
          enabled: true,
          sample: 1,
          propagate_origins: ["self"],
          browser: {
            page_load: true,
            fetch: true,
            xhr: true,
            routes: true,
            vitals: true,
            resources: true,
          },
          event_trace_ids: true,
          service: "shop",
          otlp: "/otlp/v1/traces",
        },
      }),
      cors,
    );
  if (p === "/otlp/v1/traces") {
    const j = JSON.parse(await body(req));
    for (const rs of j.resourceSpans) {
      resources.push(rs.resource);
      for (const ss of rs.scopeSpans) spans.push(...ss.spans);
    }
    return send(res, 200, "application/json", "{}", cors);
  }
  if (p === "/f/v1/evaluate") {
    await body(req);
    return send(res, 200, "application/json", JSON.stringify({ version: 1, flags: {} }), cors);
  }
  if (p === "/i/v1/capabilities")
    return send(
      res,
      200,
      "application/json",
      JSON.stringify({ kpk_versions: [1], codecs: ["none"], json: true }),
      cors,
    );
  await body(req);
  return send(res, 200, "application/json", '{"accepted":1}', cors);
};

createServer(handler).listen(port, "0.0.0.0", () => console.log(`sdk-tracing fixture on ${port}`));
createServer(handler).listen(port + 1, "0.0.0.0");
