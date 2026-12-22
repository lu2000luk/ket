// check:targets (30 §16): builds the static-host targets one after the other and checks each output: the layout
// (every file at its URL path, host files at the root, `404.html`), the host files (`_routes.json`, `_headers`,
// `_redirects`, Build Output API v3), the function and the per-target file limits, then smoke-tests the function in
// this process against the built files (Pages through a fake `ASSETS` binding, the Netlify function as Netlify calls
// it, the Vercel function bundle from another working directory). No deploy, no network. The deploy workflow
// (docs-deploy.yml) runs it for one target and then deploys that output.
//   pnpm --filter @ket/docs check:targets [static] [cloudflare] [netlify] [vercel] [--no-data]
// `--no-data` reuses `.data` from an earlier `node scripts/data.mjs`. Env as for the build (DOCS_BASE, DOCS_VERSIONS…).
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { at, baseDir, DYNAMIC, HOST_FILES, TARGETS, walk } from "../adapters/layout.ts";
import { NETLIFY_FUNCTION } from "../adapters/netlify.ts";
import {
  PAGES_MAX_FILES,
  PAGES_MAX_REDIRECTS,
  PAGES_MAX_RULES,
  routesJson,
} from "../adapters/pages.ts";
import { PATH_PARAM, VERCEL_FUNCTION } from "../adapters/vercel.ts";
import { siteBase } from "../app/base.ts";

const app = resolve(fileURLToPath(new URL("..", import.meta.url)));
const args = process.argv.slice(2);

if (args[0] === "--verify") {
  await verify(args[1]);
} else {
  const targets = args.filter((a) => !a.startsWith("--"));
  for (const t of targets)
    if (!TARGETS.includes(t)) throw new Error(`unknown target ${t}; use ${TARGETS.join(", ")}`);
  const run = (cmd, argv, env = {}) => {
    const r = spawnSync(cmd, argv, {
      cwd: app,
      stdio: "inherit",
      env: { ...process.env, ...env },
    });
    if (r.status !== 0) process.exit(r.status ?? 1);
  };
  if (!args.includes("--no-data")) run(process.execPath, ["scripts/data.mjs"]);
  const rr = join(
    dirname(createRequire(import.meta.url).resolve("@react-router/dev/package.json")),
    "bin.cjs",
  );
  for (const t of targets.length ? targets : TARGETS) {
    console.log(`check:targets: building ${t}`);
    run(process.execPath, [rr, "build"], { DOCS_TARGET: t });
    run(process.execPath, [fileURLToPath(import.meta.url), "--verify", t], { DOCS_TARGET: t });
  }
}

async function verify(target) {
  const base = siteBase(process.env.DOCS_BASE);
  const dir = baseDir(base);
  const client = join(app, "build", "client");
  const publish = target === "vercel" ? join(app, ".vercel", "output", "static") : client;
  const files = walk(publish);
  const has = (p) => existsSync(join(publish, ...p.split("/")));
  const under = (p) => (dir ? `${dir}/${p}` : p);
  let checks = 0;
  const check = async (name, fn) => {
    try {
      await fn();
      checks++;
    } catch (e) {
      console.error(`check:targets ${target}: ${name}: ${e.message}`);
      process.exitCode = 1;
    }
  };

  await check("layout", () => {
    const top = dir.split("/")[0];
    const stray = readdirSync(publish).filter((n) => n !== top && !HOST_FILES.includes(n));
    assert.deepEqual(stray, [], "entries outside the base");
    for (const p of ["index.html", "_config.js", "index.md", "llms.txt", "_search/latest.json"])
      assert.ok(has(under(p)), `${under(p)} missing`);
    assert.ok(has("404.html"), "404.html missing");
    assert.ok(!has(under("_404/index.html")), "_404 left in place");
    assert.ok(!has("__spa-fallback.html"), "SPA fallback left in place");
    // every asset the home page loads is at its URL path
    const home = readFileSync(join(publish, ...under("index.html").split("/")), "utf8");
    const refs = [...home.matchAll(/(?:href|src)="([^"]+\.(?:js|css))"/g)].map((m) => m[1]);
    assert.ok(refs.length > 0, "the home page loads no assets");
    for (const r of refs)
      if (r.startsWith("/")) assert.ok(has(r.slice(1)), `${r} is not at its URL path`);
    assert.match(readFileSync(join(publish, "404.html"), "utf8"), /Page not found/);
    // prerendered with React Router's `http://localhost` origin unless DOCS_PUBLIC_URL is set
    const origin = process.env.DOCS_PUBLIC_URL?.replace(/\/$/, "");
    if (origin) {
      const locs = [
        ...readFileSync(join(publish, ...under("sitemap.xml").split("/")), "utf8").matchAll(
          /<loc>([^<]+)<\/loc>/g,
        ),
      ].map((m) => m[1]);
      assert.ok(locs.length > 0, "empty sitemap");
      for (const l of locs) assert.ok(l.startsWith(`${origin}/`), `sitemap entry ${l}`);
    }
  });

  if (target === "cloudflare") {
    await check("_routes.json", () => {
      const routes = JSON.parse(readFileSync(join(client, "_routes.json"), "utf8"));
      assert.deepEqual(routes, routesJson(base));
      assert.ok(routes.include.length + routes.exclude.length <= PAGES_MAX_RULES);
    });
    await check("_headers and _redirects", () => {
      const headers = readFileSync(join(client, "_headers"), "utf8");
      assert.match(headers, /Content-Security-Policy: default-src 'self'/);
      assert.match(headers, /X-Content-Type-Options: nosniff/);
      for (const p of ["assets/*", "_sections/*"])
        assert.ok(
          headers.includes(`${at(base, p)}\n  Cache-Control: public, max-age=31536000, immutable`),
        );
      const redirects = readFileSync(join(client, "_redirects"), "utf8")
        .split("\n")
        .filter(Boolean);
      assert.ok(redirects.length <= PAGES_MAX_REDIRECTS, `${redirects.length} redirects`);
    });
    await check("function and files", () => {
      const fn = readFileSync(join(app, "functions", "[[path]].ts"), "utf8");
      assert.match(fn, /createPagesFunctionHandler/);
      assert.match(readFileSync(join(app, "wrangler.toml"), "utf8"), /nodejs_compat/);
      const server = readFileSync(join(app, "build", "server", "index.js"), "utf8");
      assert.ok(!server.includes("renderToPipeableStream"), "the server build uses Node streams");
      assert.ok(has(under("_data/latest/site.json")) && has(under("_data/versions.json")));
      assert.ok(files.length <= PAGES_MAX_FILES, `${files.length} files > ${PAGES_MAX_FILES}`);
    });
    await check("function smoke (ASSETS binding)", async () => {
      process.chdir(tmpdir());
      globalThis.__KET_DOCS_ASSETS__ = {
        fetch: async (url) => {
          const p = decodeURIComponent(new URL(url).pathname).slice(1);
          const f = join(client, ...p.split("/"));
          return existsSync(f)
            ? new Response(readFileSync(f))
            : new Response("Not found", { status: 404 });
        },
      };
      const { createRequestHandler } = await import("react-router");
      const build = await import(pathToFileURL(join(app, "build", "server", "index.js")).href);
      const handle = createRequestHandler(build, "production");
      await smoke((path, init) => handle(new Request(`https://docs.example${path}`, init)), base);
    });
  }

  if (target === "netlify") {
    await check("function and headers", () => {
      const fn = readFileSync(join(app, ...NETLIFY_FUNCTION.split("/")), "utf8");
      assert.match(fn, /path: "\/\*"/);
      assert.match(fn, /preferStatic: true/);
      assert.match(fn, /build\/server\/index\.js/);
      assert.match(readFileSync(join(client, "_headers"), "utf8"), /Content-Security-Policy/);
      assert.ok(existsSync(join(client, "_redirects")));
      assert.match(
        readFileSync(join(app, "netlify.toml"), "utf8"),
        /included_files = \["\.data\/\*\*"\]/,
      );
    });
    await check("function smoke", async () => {
      const fn = await import(pathToFileURL(join(app, ...NETLIFY_FUNCTION.split("/"))).href);
      const quiet = console.log;
      console.log = () => {};
      try {
        await smoke(
          (path, init) => fn.default(new Request(`https://docs.example${path}`, init), {}),
          base,
        );
      } finally {
        console.log = quiet;
      }
    });
  }

  if (target === "vercel") {
    const out = join(app, ".vercel", "output");
    const func = join(out, "functions", `${VERCEL_FUNCTION}.func`);
    await check("Build Output API v3", () => {
      const config = JSON.parse(readFileSync(join(out, "config.json"), "utf8"));
      assert.equal(config.version, 3);
      assert.ok(Array.isArray(config.routes));
      const handles = ["filesystem", "miss", "rewrite", "hit", "error", "resource"];
      for (const r of config.routes) {
        if ("handle" in r) {
          assert.ok(handles.includes(r.handle), `handle ${r.handle}`);
          assert.equal(Object.keys(r).length, 1, "a handle route has no other keys");
          continue;
        }
        assert.equal(typeof r.src, "string");
        new RegExp(r.src);
        for (const k of Object.keys(r))
          assert.ok(["src", "dest", "status", "headers", "continue"].includes(k), `route key ${k}`);
      }
      assert.equal(config.routes.filter((r) => r.handle === "filesystem").length, 1);
      const fn = config.routes.find((r) => r.dest?.startsWith(`/${VERCEL_FUNCTION}?`));
      assert.ok(fn, "no route to the function");
      for (const p of DYNAMIC) assert.ok(new RegExp(fn.src).test(at(base, p)), `${p} not routed`);
      for (const [file, o] of Object.entries(config.overrides ?? {})) {
        assert.ok(has(file), `override of a missing file ${file}`);
        assert.equal(typeof o.path, "string");
      }
      const vc = JSON.parse(readFileSync(join(func, ".vc-config.json"), "utf8"));
      assert.equal(vc.launcherType, "Nodejs");
      assert.match(vc.runtime, /^nodejs\d+\.x$/);
      assert.ok(existsSync(join(func, vc.handler)), "handler missing");
      assert.ok(existsSync(join(func, ".data", "latest", "site.json")), "function data missing");
      assert.ok(!has("_redirects"), "_redirects in the static output");
    });
    await check("function smoke (bundle alone)", async () => {
      process.chdir(tmpdir());
      const mod = await import(pathToFileURL(join(func, "index.mjs")).href);
      const server = createServer(mod.default);
      await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
      const { port } = server.address();
      try {
        await smoke((path, init) => {
          const u = new URL(path, "http://x");
          const q = new URLSearchParams(u.search);
          q.set(PATH_PARAM, u.pathname);
          return fetch(`http://127.0.0.1:${port}/${VERCEL_FUNCTION}?${q}`, init);
        }, base);
      } finally {
        server.close();
      }
    });
  }

  console.log(`check:targets ${target}: ${checks} checks, ${files.length} files`);
}

/** The dynamic routes answer: the search API and an MCP `initialize`. */
async function smoke(request, base) {
  const search = await request(`${at(base, "api/search")}?q=alerts`);
  assert.equal(search.status, 200, `api/search ${search.status}`);
  // hosts do not apply their header files to function responses
  assert.match(
    search.headers.get("content-security-policy") ?? "",
    /'unsafe-eval'/,
    "api/search CSP",
  );
  const body = await search.json();
  assert.ok(Array.isArray(body.results) && body.results.length > 0, "no search results");
  const mcp = await request(at(base, "mcp"), {
    method: "POST",
    headers: { "content-type": "application/json", accept: "application/json, text/event-stream" },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: {
        protocolVersion: "2025-11-25",
        capabilities: {},
        clientInfo: { name: "check-targets", version: "1" },
      },
    }),
  });
  assert.equal(mcp.status, 200, `mcp ${mcp.status}`);
  assert.equal((await mcp.json()).result?.serverInfo?.name, "ket-docs");
}
