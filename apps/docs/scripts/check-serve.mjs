// check:serve (30 §12.3, §17; #608): the `docker` target as the ket-docs image runs it, without Docker. Runs
// `react-router-serve build/server/index.js` from `dir` (default: apps/docs; CI passes the `pnpm deploy --prod`
// layout the image copies, so production dependencies alone must suffice) on a free port with the image's env, then
// checks the health route, the security headers, a page, the version select's link to the public site
// (`DOCS_VERSIONS_URL`), a markdown twin, `_config.js` with switched features, the asset cache headers and that nothing below `dir` was written.
//   pnpm --filter @ket/docs build && pnpm --filter @ket/docs check:serve [dir]
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { readdirSync, statSync } from "node:fs";
import { createServer } from "node:net";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const dir = resolve(process.argv[2] ?? fileURLToPath(new URL("..", import.meta.url)));
const cli = join(dir, "node_modules", "@react-router", "serve", "dist", "cli.js");

// every file's mtime below dir, minus node_modules, to prove the server writes nothing (read-only root filesystem)
const snapshot = (d, out = new Map()) => {
  for (const e of readdirSync(d, { withFileTypes: true })) {
    if (e.name === "node_modules") continue;
    const p = join(d, e.name);
    if (e.isDirectory()) snapshot(p, out);
    else out.set(p, statSync(p).mtimeMs);
  }
  return out;
};
const before = snapshot(dir);

// react-router-serve logs the PORT it was given, so pick a free one first instead of PORT=0
const free = await new Promise((ok) => {
  const s = createServer().listen(0, "127.0.0.1", () => {
    const { port } = s.address();
    s.close(() => ok(port));
  });
});
const child = spawn(process.execPath, [cli, "build/server/index.js"], {
  cwd: dir,
  env: {
    ...process.env,
    NODE_ENV: "production",
    PORT: String(free),
    HOST: "127.0.0.1",
    DOCS_BASE: "/docs",
    DOCS_TARGET: "docker",
    DOCS_PUBLIC: "false",
    DOCS_FEATURE_FEEDBACK: "on",
    DOCS_FEATURE_OPEN_IN: "off",
    DOCS_VERSIONS_URL: "https://docs.example.test/",
  },
  stdio: ["ignore", "pipe", "pipe"],
});
let log = "";
const port = await new Promise((ok, fail) => {
  const timer = setTimeout(() => fail(new Error(`no listening line in 30 s:\n${log}`)), 30_000);
  const read = (chunk) => {
    log += chunk;
    if (log.includes(`:${free}`)) {
      clearTimeout(timer);
      ok(free);
    }
  };
  child.stdout.on("data", read);
  child.stderr.on("data", read);
  child.on("exit", (code) => fail(new Error(`react-router-serve exited (${code}):\n${log}`)));
});
const at = (p) => fetch(`http://127.0.0.1:${port}${p}`);
let checks = 0;
const check = async (name, fn) => {
  try {
    await fn();
    checks++;
  } catch (e) {
    console.error(`check:serve: ${name}: ${e.message}`);
    process.exitCode = 1;
  }
};

try {
  await check("health", async () => {
    const r = await at("/docs/_health");
    assert.equal(r.status, 200);
    const body = await r.json();
    assert.equal(body.status, "ok");
    assert.ok(body.pages > 0);
  });
  await check("home page", async () => {
    const r = await at("/docs");
    assert.equal(r.status, 200);
    assert.match(r.headers.get("content-type") ?? "", /text\/html/);
    const html = await r.text();
    assert.match(html, /<title>Ket docs<\/title>/);
    // the hashed assets it references are served, immutable
    const asset = html.match(/\/docs\/assets\/[\w.-]+\.js/)?.[0];
    assert.ok(asset, "no asset link");
    const a = await at(asset);
    assert.equal(a.status, 200);
    assert.match(a.headers.get("cache-control") ?? "", /immutable/);
  });
  await check("one version links to the public site", async () => {
    const html = await (await at("/docs/guides")).text();
    assert.match(html, /href="https:\/\/docs\.example\.test\/guides"/);
    assert.match(html, /All versions/);
  });
  await check("security headers", async () => {
    for (const p of ["/docs", "/docs/index.md", "/docs/_config.js"]) {
      const r = await at(p);
      assert.match(r.headers.get("content-security-policy") ?? "", /default-src 'self'/, p);
      assert.equal(r.headers.get("x-content-type-options"), "nosniff", p);
      assert.equal(r.headers.get("referrer-policy"), "strict-origin-when-cross-origin", p);
    }
  });
  await check("markdown twin", async () => {
    const r = await at("/docs/index.md");
    assert.equal(r.status, 200);
    assert.equal(r.headers.get("content-type"), "text/markdown; charset=utf-8");
  });
  await check("_config.js from the runtime env", async () => {
    const text = await (await at("/docs/_config.js")).text();
    assert.match(text, /"feedback":true/);
    assert.match(text, /"open_in":false/);
  });
  await check("unknown page", async () => {
    assert.equal((await at("/docs/no/such/page")).status, 404);
  });
  await check("writes nothing", () => {
    const after = snapshot(dir);
    assert.equal(after.size, before.size, "files were added");
    for (const [p, t] of before) assert.equal(after.get(p), t, `${p} changed`);
  });
} finally {
  child.kill();
}
if (!process.exitCode) console.log(`check:serve: ${checks} checks ok (${dir})`);
