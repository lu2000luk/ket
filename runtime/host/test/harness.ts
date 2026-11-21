// Real workerd + the real host.js + the real capnp template, with a Node HTTP server standing in for the Elixir bridge.
// TCP instead of unix sockets so it runs on Windows; production uses the same template with `unix:` addresses.
import { type ChildProcess, spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type IncomingMessage, type Server } from "node:http";
import { createRequire } from "node:module";
import { createServer as netServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { build } from "esbuild";
import { bundleHost } from "../build.ts";

const root = fileURLToPath(new URL("../../..", import.meta.url));
// the npm package is CJS: { default: <binary path> }
const workerdBin: string = createRequire(import.meta.url)("workerd").default;
export const COMPAT = "2026-11-01";

export interface Bundle {
  mainModule: string;
  modules: Record<string, string>;
}

/** A script version as #52 builds it: the user's entry between the shim globals and the shim entrypoint. */
export async function scriptBundle(userSource: string): Promise<Bundle> {
  const r = await build({
    stdin: {
      contents: `import "@ket/script-runtime/globals";\nimport "ket-user";\nexport { default } from "@ket/script-runtime/entry";`,
      resolveDir: fileURLToPath(new URL("..", import.meta.url)),
    },
    bundle: true,
    format: "esm",
    platform: "neutral",
    target: "es2024",
    external: ["cloudflare:*", "node:*"],
    write: false,
    alias: { "@ket/flags-core": join(root, "packages/flags-core/src/index.ts") },
    plugins: [
      {
        name: "user",
        setup(b) {
          b.onResolve({ filter: /^ket-user$/ }, () => ({ path: "user.js", namespace: "ket" }));
          b.onLoad({ filter: /.*/, namespace: "ket" }, () => ({
            contents: userSource,
            loader: "js",
          }));
        },
      },
    ],
  });
  return { mainModule: "__ket_main.js", modules: { "__ket_main.js": r.outputFiles[0].text } };
}

/** A bundle without the shim: the bare protocol the minimal host of #46 spoke. */
export const rawBundle = (invokeBody: string): Bundle => ({
  mainModule: "main.js",
  modules: {
    "main.js": `import { WorkerEntrypoint } from "cloudflare:workers";
export default class extends WorkerEntrypoint { async invoke(req) { ${invokeBody} } }`,
  },
});

export interface BridgeCall {
  method: string;
  path: string;
  headers: IncomingMessage["headers"];
  body: unknown;
}
export type Answer = (
  c: BridgeCall,
) => { status?: number; body: unknown; delayMs?: number } | undefined;

async function freePort(): Promise<number> {
  const s = netServer();
  await new Promise<void>((ok) => s.listen(0, "127.0.0.1", ok));
  const port = (s.address() as { port: number }).port;
  await new Promise((ok) => s.close(ok));
  return port;
}

export async function start(opts: {
  bundles: Record<string, Bundle>;
  answer?: Answer;
  maxInflight?: number;
}) {
  const calls: BridgeCall[] = [];
  const fetched: string[] = [];
  const answer = opts.answer ?? (() => undefined);
  const bridge: Server = createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on("data", (c: Buffer) => chunks.push(c));
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString();
      const path = req.url ?? "";
      const call: BridgeCall = {
        method: req.method ?? "",
        path,
        headers: req.headers,
        body: raw
          ? (() => {
              try {
                return JSON.parse(raw);
              } catch {
                return raw;
              }
            })()
          : undefined,
      };
      if (path.startsWith("/bridge/v1/bundle/")) {
        const key = decodeURIComponent(path.slice("/bridge/v1/bundle/".length));
        fetched.push(key);
        const b = opts.bundles[key];
        res.setHeader("content-type", "application/json");
        res.statusCode = b ? 200 : 404;
        res.end(JSON.stringify(b ?? { error: "no such version" }));
        return;
      }
      calls.push(call);
      const a = answer(call) ?? { body: { ok: true, data: {} } };
      setTimeout(() => {
        res.statusCode = a.status ?? 200;
        res.setHeader(
          "content-type",
          a.status && a.status >= 400 ? "application/problem+json" : "application/json",
        );
        res.end(JSON.stringify(a.body));
      }, a.delayMs ?? 0);
    });
  });
  await new Promise<void>((ok) => bridge.listen(0, "127.0.0.1", ok));
  const bridgePort = (bridge.address() as { port: number }).port;
  const port = await freePort();

  const dir = mkdtempSync(join(tmpdir(), "ket-host-"));
  writeFileSync(join(dir, "host.js"), await bundleHost());
  const proc = {
    pool: "default",
    n: 0,
    boot: "bootnonce",
    compat: COMPAT,
    max_inflight: opts.maxInflight,
  };
  const conf = readFileSync(join(root, "runtime/capnp/ket.capnp.eex"), "utf8")
    .replace("<%= @compat_date %>", COMPAT)
    .replace("<%= @proc_json %>", JSON.stringify(JSON.stringify(proc)))
    .replace("unix:<%= @bridge_sock %>", `127.0.0.1:${bridgePort}`)
    .replace("unix:<%= @sock %>", `127.0.0.1:${port}`);
  writeFileSync(join(dir, "ket.capnp"), conf);

  const wd: ChildProcess = spawn(
    process.env.WORKERD ?? workerdBin,
    ["serve", join(dir, "ket.capnp"), "--experimental"],
    {
      stdio: ["ignore", "ignore", "pipe"],
    },
  );
  let log = "";
  wd.stderr?.on("data", (d: Buffer) => {
    log += d.toString();
  });
  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; ; i++) {
    if (wd.exitCode !== null) throw new Error(`workerd exited with ${wd.exitCode}: ${log}`);
    try {
      if ((await fetch(`${base}/health`)).ok) break;
    } catch {
      if (i > 300) throw new Error(`workerd not ready: ${log}`);
      await new Promise((r) => setTimeout(r, 100));
    }
  }

  let seq = 0;
  return {
    base,
    calls,
    fetched,
    log: () => log,
    /** POST /invoke the way Ket.Scripts.Runtime does (03 §4.1). */
    async invoke(
      key: string,
      body: object = {},
      o: { hook?: string; deadlineMs?: number; inv?: string } = {},
    ) {
      const res = await fetch(`${base}/invoke`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "ket-invocation": o.inv ?? `inv_${++seq}`,
          "ket-deadline-ms": String(o.deadlineMs ?? 5000),
          "ket-version-key": key,
          "ket-hook": o.hook ?? "crash.report",
          "x-request-id": "req-test",
        },
        body: JSON.stringify({
          v: 1,
          env: "env_t",
          ctx: {},
          config: { v: 1, vars: {}, models: [], clients: [] },
          ...body,
        }),
      });
      // biome-ignore lint/suspicious/noExplicitAny: tests index into the response freely
      return { status: res.status, json: (await res.json()) as Record<string, any> };
    },
    async get(path: string, key?: string) {
      return fetch(`${base}${path}`, { headers: key ? { "ket-version-key": key } : {} });
    },
    async stop() {
      wd.kill();
      await new Promise((ok) => (wd.exitCode !== null ? ok(null) : wd.once("exit", ok)));
      bridge.closeAllConnections();
      await new Promise((ok) => bridge.close(ok));
      rmSync(dir, { recursive: true, force: true });
    },
  };
}
