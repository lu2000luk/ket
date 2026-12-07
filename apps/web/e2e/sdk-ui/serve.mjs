// The 19 §15 lazy-load contract fixture: one Node server on two origins. http://localhost:<port>/ is a customer
// page with a strict CSP (script-src limited to its own origin, the Ket host and a nonce; no unsafe-inline or
// unsafe-eval) running @ket/js (bundled from source with esbuild, lazy chunks split). http://127.0.0.1:<port> is a
// fake Ket host: /f/v1/bootstrap (an opt_in region, so the banner must ask), /f/v1/evaluate with three bound UIs
// (a consent banner as an HTML snippet, a survey and a feedback widget as components; the banner and the survey
// share one runtime chunk: the real kit runtime from server/priv with a DOM render adapter), /u/v1/<pk>/<file>
// served immutable with CORS, and /i/v1/* swallowed. /__count lists the /u/v1 requests; /__tamper?file= serves
// changed bytes for a file (SRI must fail). /u/v1/<pk>/__android_shell.html is the Android webview host's shell page.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, "../../../..");
const pkgs = join(repo, "packages");
const esbuild = createRequire(join(pkgs, "sdk-js/package.json"))("esbuild");
const port = Number(process.env.PORT ?? 19480);
const KET = `http://127.0.0.1:${port}`;
const PK = "ket_pk_fixture";
const NONCE = "n0nc3";
const sha256 = (b) => createHash("sha256").update(b).digest("hex");
const sri = (b) => `sha384-${createHash("sha384").update(b).digest("base64")}`;

// --- the SDK, bundled from the workspace sources ------------------------------------------------------------
const alias = {
  "@ket/wire/decode": join(pkgs, "wire/src/decode.ts"),
  "@ket/wire": join(pkgs, "wire/src/index.ts"),
  "@ket/flags-core": join(pkgs, "flags-core/src/index.ts"),
  "@ket/ui/look": join(pkgs, "ui/src/look.ts"),
  "@ket/ui/survey": join(pkgs, "ui/src/survey/index.ts"),
  "@ket/ui/feedback": join(pkgs, "ui/src/feedback/index.ts"),
  "@ket/ui/consent-banner": join(pkgs, "ui/src/consent-banner/index.ts"),
};
const sdk = await esbuild.build({
  entryPoints: [join(pkgs, "sdk-js/src/index.ts")],
  bundle: true,
  splitting: true,
  format: "esm",
  platform: "browser",
  target: "es2022",
  outdir: "/sdk",
  write: false,
  alias,
  logLevel: "error",
});
const sdkFiles = new Map(
  sdk.outputFiles.map((f) => [`/sdk/${f.path.split(/[\\/]/).pop()}`, f.contents]),
);

// --- the UI files a Ket server would have compiled -------------------------------------------------------------
const rt = await esbuild.build({
  stdin: { contents: 'export * from "@ket/ui-kit/runtime";', resolveDir: here, loader: "js" },
  bundle: true,
  format: "esm",
  write: false,
  alias: {
    "@ket/ui-kit/runtime": join(repo, "server/priv/ui_kit/ket-ui-kit/runtime.js"),
    "@ket/ui-kit/render": join(here, "render.js"),
  },
  logLevel: "error",
});
const files = new Map();
const add = (ext, text) => {
  const b = Buffer.from(text);
  const name = `${sha256(b)}.${ext}`;
  files.set(name, b);
  return name;
};
const rtFile = add("js", rt.outputFiles[0].text);
const component = (id, label) =>
  add(
    "js",
    `import { mountUi } from "./${rtFile}";
export default function C(p) { const d = document.createElement("div"); d.setAttribute("data-testid", "${id}");
  d.className = "card"; d.textContent = "${label} " + (p.step ?? ""); return d; }
export { mountUi as __ket_mount };`,
  );
const banner = add(
  "js",
  `import { htmlUi, mountUi } from "./${rtFile}";
export default htmlUi('<div class="card" role="dialog" aria-label="Cookies" data-testid="custom-banner"><p>{{ strings.title }}</p><button data-ket-action="grantAll">Accept</button><button data-ket-action="denyAll">Reject</button></div>', []);
export { mountUi as __ket_mount };`,
);
const survey = component("custom-survey", "Custom survey");
const widget = add(
  "js",
  `import { mountUi } from "./${rtFile}";
export default function W() { const d = document.createElement("div"); d.setAttribute("data-testid", "custom-widget"); d.textContent = "Custom widget"; return d; }
export { mountUi as __ket_mount };`,
);
const css = add(
  "css",
  ".card{padding:12px;border-radius:var(--ket-radius);background:var(--ket-surface);color:var(--ket-fg)}",
);
const strings = add("json", JSON.stringify({ title: "We use cookies" }));
const tampered = new Set();

const desc = (id, kind, js, prefetch, extra = {}) => ({
  id,
  kind,
  v: `uiv_${id}`,
  rt: "preact@11.2.0",
  js,
  css,
  sri: { js: sri(files.get(js)), css: sri(files.get(css)) },
  pre: [
    [rtFile, sri(files.get(rtFile))],
    [js, sri(files.get(js))],
  ],
  sandbox: "shadow",
  prefetch,
  props: "static",
  locale: "en",
  dir: "ltr",
  ...extra,
});
const UI = {
  consent_banner: desc("uik_banner", "consent_banner", banner, "eager", {
    str: [strings, sri(files.get(strings))],
  }),
  survey: desc("uik_survey", "survey", survey, "show"),
  feedback_widget: desc("uik_widget", "feedback_widget", widget, "intent"),
};

// --- the server -------------------------------------------------------------------------------------------------
const counts = {};
const CSP = [
  "default-src 'none'",
  `script-src 'self' ${KET} 'nonce-${NONCE}'`,
  `connect-src ${KET}`,
  "style-src 'self'",
  "img-src 'self' data:",
].join("; ");
const page = `<!doctype html><html><head><meta charset="utf-8"><title>Shop</title></head><body>
<main><h1>Shop</h1><button id="fb">Feedback</button></main>
<script type="module" nonce="${NONCE}">
import { init } from "/sdk/index.js";
const ket = init("${PK}", { host: "${KET}", wire: "json", autocapture: false, crashes: false, ui: true, nonce: "${NONCE}" });
window.ket = ket;
ket.ui.intent(document.getElementById("fb"), "feedback_widget");
window.ketReady = ket.ui.ready().then(() => true);
</script></body></html>`;

const send = (res, status, type, body, headers = {}) => {
  res.writeHead(status, { "content-type": type, ...headers });
  res.end(body);
};
const cors = {
  "access-control-allow-origin": "*",
  "access-control-allow-headers": "authorization, content-type, ket-user-token",
  "access-control-allow-methods": "GET, POST, OPTIONS",
};

createServer((req, res) => {
  const u = new URL(req.url, KET);
  const p = u.pathname;
  if (req.method === "OPTIONS") return send(res, 204, "text/plain", "", cors);
  if (p === "/")
    return send(res, 200, "text/html; charset=utf-8", page, { "content-security-policy": CSP });
  if (sdkFiles.has(p))
    return send(res, 200, "text/javascript; charset=utf-8", sdkFiles.get(p), {
      "cache-control": "no-cache",
    });
  if (p === "/__count") return send(res, 200, "application/json", JSON.stringify(counts), cors);
  if (p === "/__tamper") {
    tampered.add(u.searchParams.get("file"));
    return send(res, 200, "application/json", "{}", cors);
  }
  if (p === "/__files")
    return send(
      res,
      200,
      "application/json",
      JSON.stringify({ rt: rtFile, banner, survey, widget }),
      cors,
    );
  // the Android SDK's local shell page (19 §7.7), at the URL KetUiHost loads it under
  if (p === `/u/v1/${PK}/__android_shell.html`)
    return send(
      res,
      200,
      "text/html; charset=utf-8",
      readFileSync(join(pkgs, "sdk-kotlin/sdk/src/main/assets/ket-ui/shell.html")),
    );
  if (p.startsWith(`/u/v1/${PK}/`)) {
    const f = p.slice(`/u/v1/${PK}/`.length);
    counts[f] = (counts[f] ?? 0) + 1;
    const b = files.get(f);
    if (!b) return send(res, 404, "application/json", "{}", cors);
    const type = f.endsWith(".js")
      ? "text/javascript"
      : f.endsWith(".css")
        ? "text/css"
        : "application/json";
    return send(res, 200, type, tampered.has(f) ? Buffer.concat([b, Buffer.from("\n//x")]) : b, {
      ...cors,
      "cache-control": "public, max-age=31536000, immutable",
      "cross-origin-resource-policy": "cross-origin",
    });
  }
  if (p === "/f/v1/bootstrap")
    return send(
      res,
      200,
      "application/json",
      JSON.stringify({ consent_region: "DE", consent_mode: "opt_in", gpc: false }),
      cors,
    );
  if (p === "/f/v1/evaluate") {
    req.resume();
    return req.on("end", () =>
      send(
        res,
        200,
        "application/json",
        JSON.stringify({ version: 1, flags: {}, ui: UI, ui_look: { accent: "#047857" } }),
        cors,
      ),
    );
  }
  if (p === "/i/v1/capabilities")
    return send(
      res,
      200,
      "application/json",
      JSON.stringify({ kpk_versions: [1], codecs: ["none"], json: true }),
      cors,
    );
  req.resume();
  return send(res, 200, "application/json", '{"accepted":1}', cors);
}).listen(port, "0.0.0.0", () => console.log(`sdk-ui fixture on ${port}`));
