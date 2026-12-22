// The data request form in a browser (14 §16, roadmap #275), on two origins of one Node server.
// http://127.0.0.1:<port> is a Ket host that replays pages.json, the recorded answers of the real server
// (server/test/ket_web/data_request_pages_test.exs), and checks that a browser posts what the server was sent.
// http://localhost:<port> is a customer's app under a strict CSP (no unsafe-inline, only the Ket host may be fetched
// from) with the React component, the script snippet and a frame.
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, "../../../..");
const port = Number(process.env.PORT ?? 19990);
const KET = `http://127.0.0.1:${port}`;
const SHOP = `http://localhost:${port}`;
const FORM = `${KET}/p/v1/dsr/acme/app/privacy`;
const asset = (name) => readFileSync(join(repo, "server/priv/static/dsr", name), "utf8");
const pages = JSON.parse(
  readFileSync(join(here, "pages.json"), "utf8")
    .replaceAll("{{page.css}}", JSON.stringify(asset("page.css").trim()).slice(1, -1))
    .replaceAll("http://localhost:4000", SHOP),
);

const { build } = createRequire(join(repo, "packages/sdk-js/package.json"))("esbuild");
const app = await build({
  stdin: {
    contents: `
      import { createRoot } from "react-dom/client";
      import { DataRequestButton, DataRequestForm } from "@ket/ui/dsr/react";
      const url = "${FORM}";
      const q = new URLSearchParams(location.search);
      const token = q.has("in") ? () => "fake-user-token" : undefined;
      createRoot(document.getElementById("app")).render(
        q.has("dialog") ? <DataRequestButton url={url}>Privacy request</DataRequestButton>
          : <DataRequestForm url={url} userToken={token} />);`,
    resolveDir: join(repo, "packages/ui"),
    loader: "tsx",
  },
  bundle: true,
  format: "esm",
  outdir: "/app",
  write: false,
  jsx: "automatic",
  alias: { "@ket/ui/dsr/react": join(repo, "packages/ui/src/dsr/react.tsx") },
  define: { "process.env.NODE_ENV": '"production"' },
  logLevel: "error",
});

const CSP = `default-src 'none'; script-src 'self' ${KET}; connect-src ${KET}; style-src 'self'; frame-src ${KET}`;
const shop = (body) =>
  `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Shop</title><link rel="stylesheet" href="/shop.css"></head><body>${body}</body></html>`;
const SHOP_PAGES = {
  "/": shop(`<h1>Settings</h1><div id="app"></div><script type="module" src="/app.js"></script>`),
  "/script": shop(
    `<h1>Privacy</h1><script src="${KET}/p/v1/dsr/widget.js" data-form="${FORM}" async></script>`,
  ),
  "/link": shop(
    `<h1>Privacy</h1><a id="ask" href="${FORM}">Privacy request</a><script src="${KET}/p/v1/dsr/widget.js" data-form="${FORM}" data-trigger="#ask" async></script>`,
  ),
  "/frame": shop(`<h1>Privacy</h1><iframe src="${FORM}" title="Privacy request"></iframe>`),
};
const SHOP_CSS = `body{margin:0 auto;max-width:640px;padding:48px 20px;font:16px/1.5 Georgia,serif;color:#222;background:#fbfaf7}
body:has(.x){background:#111}h1{font-size:26px;margin:0 0 24px}iframe{width:100%;height:900px;border:0}
@media (prefers-color-scheme:dark){body{background:#0f0f0f;color:#eee}}`;

// the last body of every post, for the tests
const posts = [];
const cors = {
  "access-control-allow-origin": SHOP,
  "access-control-expose-headers": "etag, ket-form-token, ket-form-jurisdiction, retry-after",
};
const send = (res, status, type, body, headers = {}) => {
  res.writeHead(status, { "content-type": type, ...headers });
  res.end(body);
};

/** The recorded answer to a post: of those whose fields the browser sent too, the one with the most. */
function answer(path, body) {
  const said = new URLSearchParams(body);
  return pages
    .filter((p) => p.method === "POST" && p.path === path)
    .filter((p) => p.post.every(([k, v]) => said.getAll(k).includes(v)))
    .sort((x, y) => y.post.length - x.post.length)[0];
}

createServer(async (req, res) => {
  const u = new URL(req.url, KET);
  if (req.headers.host.startsWith("localhost")) {
    if (u.pathname === "/app.js")
      return send(res, 200, "text/javascript", app.outputFiles[0].contents);
    if (u.pathname === "/shop.css") return send(res, 200, "text/css", SHOP_CSS);
    const page = SHOP_PAGES[u.pathname];
    return page
      ? send(res, 200, "text/html; charset=utf-8", page, { "content-security-policy": CSP })
      : send(res, 404, "text/plain", "");
  }
  if (u.pathname === "/__posts") return send(res, 200, "application/json", JSON.stringify(posts));
  const script = /^\/p\/v1\/dsr\/(widget|page)\.js$/.exec(u.pathname);
  if (script)
    return send(res, 200, "text/javascript; charset=utf-8", asset(`${script[1]}.js`), {
      "access-control-allow-origin": "*",
      "cross-origin-resource-policy": "cross-origin",
    });
  if (req.method === "POST") {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = Buffer.concat(chunks).toString();
    posts.push({ path: u.pathname, origin: req.headers.origin ?? null, body });
    // the widget's endpoints
    if (/\/(submit|verify|resend)$/.test(u.pathname) && u.pathname.startsWith("/p/v1/dsr/acme")) {
      const signedIn = body.includes('name="user_token"');
      const a = signedIn
        ? { status: "received", verify: null, status_url: `${KET}/p/v1/dsr/status/token2` }
        : { status: "check_email", verify: "link", status_url: null };
      return send(res, 202, "application/json", JSON.stringify({ submission: "dsx1", ...a }), cors);
    }
    // multipart pages post the same fields
    const fields = req.headers["content-type"].startsWith("multipart/")
      ? new URLSearchParams(
          [...body.matchAll(/name="([^"]+)"\r\n\r\n([\s\S]*?)\r\n--/g)].map((m) => [m[1], m[2]]),
        ).toString()
      : body;
    const p = answer(u.pathname, fields);
    if (!p) return send(res, 599, "text/plain", `nothing recorded for ${u.pathname} ${fields}`);
    return send(res, p.status, "text/html; charset=utf-8", p.body, p.headers);
  }
  const gets = pages.filter((p) => p.method === "GET" && p.path === u.pathname);
  const wanted = u.pathname.endsWith(".json")
    ? gets.find((p) => p.query.includes("user=1") === u.searchParams.has("user"))
    : (gets.find((p) => p.query === u.search.slice(1)) ?? gets[0]);
  if (!wanted) return send(res, 404, "text/plain", "");
  const { location: _, ...headers } = wanted.headers;
  return send(res, wanted.status, headers["content-type"], wanted.body, { ...headers, ...cors });
}).listen(port, "0.0.0.0", () => console.log(`dsr fixture on ${port}`));
