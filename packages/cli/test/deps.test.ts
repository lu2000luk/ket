// The esm.sh resolver of `ket dev` (03 §15.2) against a fake esm.sh: exact pins, the lock, the cache, integrity.
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { bundleScript } from "../src/local/bundle.ts";
import { local, resolveDeps, satisfies, split } from "../src/local/deps.ts";

const files: Record<string, string> = {
  "/tiny-pkg@1.2.3?target=es2024": `export * from "/tiny-pkg@1.2.3/es2024/tiny.mjs";\n`,
  "/tiny-pkg@1.2.3/es2024/tiny.mjs": `import { two } from "./util.mjs";\nexport const answer = 40 + two;\n`,
  "/tiny-pkg@1.2.3/es2024/util.mjs": "export const two = 2;\n",
};
let hits: string[] = [];
const srv = createServer((req, res) => {
  const u = req.url ?? "";
  hits.push(u);
  if (u === "/tiny-pkg?target=es2024" || u.startsWith("/tiny-pkg@%5E1")) {
    res.writeHead(302, { location: "/tiny-pkg@1.2.3?target=es2024" });
    return res.end();
  }
  const body = files[u];
  res.writeHead(
    body ? 200 : 404,
    body ? { "x-typescript-types": "/tiny-pkg@1.2.3/index.d.ts" } : {},
  );
  res.end(body ?? "");
});
await new Promise<void>((ok) => srv.listen(0, "127.0.0.1", ok));
const base = `http://127.0.0.1:${(srv.address() as { port: number }).port}`;
const dir = mkdtempSync(join(tmpdir(), "ket-deps-"));
after(() => {
  srv.close();
  rmSync(dir, { recursive: true, force: true });
});

test("npm ranges", () => {
  assert.ok(satisfies("1.2.3", "^1.0.0"));
  assert.ok(!satisfies("2.0.0", "^1.0.0"));
  assert.ok(satisfies("0.2.5", "^0.2.1") && !satisfies("0.3.0", "^0.2.1"));
  assert.ok(satisfies("1.2.9", "~1.2.0") && !satisfies("1.3.0", "~1.2.0"));
  assert.ok(satisfies("1.4.0", ">=1.2 <2") && satisfies("3.0.0", "^1 || ^3"));
  assert.ok(
    satisfies("1.2.3", "1.2.x") && satisfies("1.2.3", "latest") && !satisfies("1.2.3", "what"),
  );
  assert.deepEqual(split("@scope/pkg/sub/path"), ["@scope/pkg", "/sub/path"]);
  assert.equal(split("../x"), null);
});

test("resolves, pins and rewrites; a locked rerun is served from the cache", async () => {
  const r = await resolveDeps(["tiny-pkg"], { base, dir });
  assert.equal(r.lock["tiny-pkg"].version, "1.2.3");
  assert.equal(r.lock["tiny-pkg"].range, "latest");
  assert.deepEqual(Object.keys(r.lock["tiny-pkg"].files).sort(), [
    "/tiny-pkg@1.2.3/es2024/tiny.mjs",
    "/tiny-pkg@1.2.3/es2024/util.mjs",
    "/tiny-pkg@1.2.3?target=es2024",
  ]);
  assert.equal(r.lock["tiny-pkg"].types, "/tiny-pkg@1.2.3/index.d.ts");
  assert.equal(r.aliases["tiny-pkg"], join(dir, local("/tiny-pkg@1.2.3?target=es2024")));
  assert.equal(r.fetched, 3);

  // the bundle runs the pinned code
  const b = await bundleScript(join(dir, "entry.ts"), {
    source: `import { answer } from "tiny-pkg";\nexport const a = answer;\n`,
    aliases: r.aliases,
  });
  assert.match(b.bundle.modules["script.js"], /40 \+ two/);
  assert.deepEqual(b.imports, []);

  hits = [];
  const again = await resolveDeps(["tiny-pkg"], { base, dir, lock: r.lock });
  assert.equal(again.fetched, 0);
  assert.equal(again.cached, 3);
  assert.deepEqual(hits, []);
});

test("a range re-resolves when the lock no longer satisfies it; a tampered lock fails integrity", async () => {
  const r = await resolveDeps(["tiny-pkg"], { base, dir, ranges: { "tiny-pkg": "^1" } });
  assert.equal(r.lock["tiny-pkg"].range, "^1");
  const stale = { "tiny-pkg": { ...r.lock["tiny-pkg"], version: "0.9.0" } };
  const re = await resolveDeps(["tiny-pkg"], {
    base,
    dir: join(dir, "b"),
    ranges: { "tiny-pkg": "^1" },
    lock: stale,
  });
  assert.equal(re.lock["tiny-pkg"].version, "1.2.3");
  const bad = structuredClone(r.lock);
  bad["tiny-pkg"].files["/tiny-pkg@1.2.3/es2024/util.mjs"] = "0".repeat(64);
  await assert.rejects(
    resolveDeps(["tiny-pkg"], { base, dir: join(dir, "c"), lock: bad }),
    /integrity check failed/,
  );
  await assert.rejects(resolveDeps(["nope-pkg"], { base, dir }), /cannot resolve nope-pkg@latest/);
});
