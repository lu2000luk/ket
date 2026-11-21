// @vitest-environment node
// `@ket/js/edge` in real workerd: `init()` at module scope, the README's Workers pattern. Workers
// forbid fetch, timers and random values in global scope, so construction must do none of them.
import { type ChildProcess, spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { createRequire } from "node:module";
import { createServer as netServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { build } from "esbuild";
import { afterAll, expect, test } from "vitest";

const pkg = (p: string) => fileURLToPath(new URL(`../../${p}`, import.meta.url));
// the npm package is CJS: { default: <binary path> }
const workerdBin: string = createRequire(import.meta.url)("workerd").default;

const freePort = async () => {
  const s = netServer();
  await new Promise<void>((ok) => s.listen(0, "127.0.0.1", ok));
  const port = (s.address() as { port: number }).port;
  await new Promise((ok) => s.close(ok));
  return port;
};

const cleanup: (() => Promise<unknown> | void)[] = [];
afterAll(async () => {
  for (const c of cleanup.reverse()) await c();
});

test("init() at module scope boots in workerd and loads the rules on first use", async () => {
  const paths: string[] = [];
  const ket: Server = createServer((req, res) => {
    paths.push(req.url ?? "");
    req.resume();
    res.setHeader("content-type", "application/json");
    res.end(
      req.url?.startsWith("/f/v1/rules") ? JSON.stringify({ v: 1, version: 3, flags: [] }) : "{}",
    );
  });
  await new Promise<void>((ok) => ket.listen(0, "127.0.0.1", ok));
  cleanup.push(() => {
    ket.closeAllConnections();
    return new Promise((ok) => ket.close(ok));
  });
  const host = `http://127.0.0.1:${(ket.address() as { port: number }).port}`;

  const worker = `import { init, wrapFetch } from ${JSON.stringify(pkg("sdk-js/src/edge.ts"))};
const ket = init("ket_sk_wd", { host: ${JSON.stringify(host)}, flushAt: 1 });
export default {
  fetch: wrapFetch(ket, async () => {
    await ket.flags.ready();
    ket.capture({ event: "wd_hit", userId: "u_1" });
    return Response.json(ket.flags.evaluate({ user: { appId: "u_1" } }, "missing", false));
  }),
};`;
  const out = await build({
    stdin: { contents: worker, resolveDir: pkg("sdk-js"), loader: "js" },
    bundle: true,
    format: "esm",
    platform: "neutral",
    target: "es2024",
    write: false,
    alias: {
      "@ket/wire/decode": pkg("wire/src/decode.ts"),
      "@ket/wire": pkg("wire/src/index.ts"),
      "@ket/flags-core": pkg("flags-core/src/index.ts"),
    },
  });
  const dir = mkdtempSync(join(tmpdir(), "ket-sdk-wd-"));
  cleanup.push(() => rmSync(dir, { recursive: true, force: true }));
  writeFileSync(join(dir, "worker.js"), out.outputFiles[0].text);
  const port = await freePort();
  writeFileSync(
    join(dir, "w.capnp"),
    `using Workerd = import "/workerd/workerd.capnp";
const config :Workerd.Config = (
  services = [
    ( name = "main",
      worker = (
        modules = [ (name = "worker.js", esModule = embed "worker.js") ],
        compatibilityDate = "2026-11-01",
        globalOutbound = "net"
      )
    ),
    ( name = "net", network = ( allow = ["local"] ) )
  ],
  sockets = [ ( name = "http", address = "127.0.0.1:${port}", http = (), service = "main" ) ]
);`,
  );
  const wd: ChildProcess = spawn(workerdBin, ["serve", join(dir, "w.capnp")], {
    stdio: ["ignore", "ignore", "pipe"],
  });
  let log = "";
  wd.stderr?.on("data", (b: Buffer) => {
    log += b.toString();
  });
  cleanup.push(() => {
    wd.kill();
    return new Promise((ok) => (wd.exitCode !== null ? ok(null) : wd.once("exit", ok)));
  });

  let res: Response | undefined;
  for (let i = 0; !res; i++) {
    if (wd.exitCode !== null) throw new Error(`workerd exited with ${wd.exitCode}: ${log}`);
    try {
      res = await fetch(`http://127.0.0.1:${port}/`);
    } catch {
      if (i > 300) throw new Error(`workerd not ready: ${log}`);
      await new Promise((r) => setTimeout(r, 100));
    }
  }
  expect(res.status, log).toBe(200);
  // the rules loaded on first use: an unknown flag, not NOT_READY
  expect(await res.json()).toMatchObject({ errorCode: "FLAG_NOT_FOUND" });
  expect(log).not.toMatch(/global scope/i);
  expect(paths.some((p) => p.startsWith("/f/v1/rules"))).toBe(true);
}, 60_000);
