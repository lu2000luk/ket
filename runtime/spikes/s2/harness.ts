// Starts a real workerd with the S2 host worker plus a Node "bridge" that serves bundles,
// standing in for Elixir. Used by s2.test.ts (correctness) and bench.ts (measurement).
import { type ChildProcess, execFileSync, spawn } from "node:child_process";
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import workerd from "workerd"; // npm package, CJS: { default: binary path, version, compatibilityDate }

export type Bundle = {
  mainModule: string;
  modules: Record<string, string>;
  bareNoArgs?: boolean;
  limits?: { cpuMs?: number; subRequests?: number };
};

export type Opts = {
  port: number; // host worker socket; the bridge listens on port + 1
  bundles?: Map<string, Bundle>; // keys not listed get makeBundle(key)
  padKb?: number;
};

const here = import.meta.dirname;

/** Synthetic version: `invoke` body plus padding functions so a bundle has code to parse. */
export function makeBundle(
  key: string,
  invokeBody = "return { key: KEY, calls: ++calls };",
  padKb = 0,
): Bundle {
  const pad: string[] = [];
  for (let i = 0, n = 0; n < padKb * 1024; i++) {
    const fn = `function p${i}(a){return a*${i}+${i % 7}}\n`;
    pad.push(fn);
    n += fn.length;
  }
  const main = `import { WorkerEntrypoint, abortIsolate } from "cloudflare:workers";
const KEY = ${JSON.stringify(key)};
let calls = 0;
${pad.join("")}
export default class extends WorkerEntrypoint {
  async invoke(args, h) { ${invokeBody} }
  evict() { abortIsolate("evicted by host"); }
}
`;
  return { mainModule: "main.js", modules: { "main.js": main } };
}

function config(port: number): string {
  return `using Workerd = import "/workerd/workerd.capnp";
const config :Workerd.Config = (
  services = [
    ( name = "host",
      worker = (
        modules = [ (name = "host.js", esModule = embed "host.js") ],
        compatibilityDate = "2026-11-01",
        bindings = [
          (name = "LOADER", workerLoader = (id = "versions")),
          (name = "BRIDGE", service = "bridge"),
        ],
        globalOutbound = "deny-all",
      )
    ),
    ( name = "bridge", external = ( address = "127.0.0.1:${port + 1}", http = () ) ),
    ( name = "deny-all", network = ( allow = [], deny = ["0.0.0.0/0", "::/0"] ) ),
  ],
  sockets = [ ( name = "invoke", address = "127.0.0.1:${port}", http = (), service = "host" ) ],
);
`;
}

export async function start(opts: Opts) {
  const { port, bundles = new Map(), padKb = 0 } = opts;
  const fetches = new Map<string, number>(); // bundle fetches per key = loads observed by the bridge
  const echoes: Record<string, unknown>[] = [];

  const bridge: Server = createServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://bridge");
    if (url.pathname.startsWith("/bundle/")) {
      const key = decodeURIComponent(url.pathname.slice("/bundle/".length));
      fetches.set(key, (fetches.get(key) ?? 0) + 1);
      res.setHeader("content-type", "application/json");
      res.end(JSON.stringify(bundles.get(key) ?? makeBundle(key, undefined, padKb)));
    } else {
      echoes.push({ path: url.pathname, inv: req.headers["ket-invocation"] ?? null });
      res.setHeader("content-type", "application/json");
      res.end(JSON.stringify({ bridge: true, path: url.pathname }));
    }
  });
  await new Promise<void>((ok) => bridge.listen(port + 1, "127.0.0.1", ok));

  const dir = mkdtempSync(join(tmpdir(), "ket-s2-"));
  copyFileSync(join(here, "host.js"), join(dir, "host.js"));
  writeFileSync(join(dir, "s2.capnp"), config(port));
  // --experimental is required: workerd refuses workerLoader bindings without it
  // (server/server/bindings.rs, "Worker loader bindings are an experimental feature").
  const args = ["serve", join(dir, "s2.capnp"), "--experimental"];
  const wd: ChildProcess = spawn(process.env.WORKERD ?? workerd.default, args, {
    stdio: ["ignore", 2, "pipe"], // workerd stdout -> our stderr, so bench stdout stays pure JSON
  });
  // Every eviction logs "script terminated for unknown reasons" plus a stack line; drop those.
  let skipStack = false;
  createInterface({ input: wd.stderr as NodeJS.ReadableStream }).on("line", (line) => {
    const noise =
      line.includes("script terminated for unknown reasons") ||
      (skipStack && line.startsWith("stack:"));
    skipStack = line.includes("script terminated for unknown reasons");
    if (!noise) process.stderr.write(`${line}\n`);
  });
  const exited = new Promise((ok) => wd.once("exit", ok));

  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; ; i++) {
    if (wd.exitCode !== null) throw new Error(`workerd exited with ${wd.exitCode}`);
    try {
      if ((await fetch(`${base}/health`)).ok) break;
    } catch {
      if (i > 300) throw new Error("workerd did not become ready in 30 s");
      await new Promise((r) => setTimeout(r, 100));
    }
  }

  const post = async (path: string, key: string, body: unknown = {}) => {
    const res = await fetch(base + path, {
      method: "POST",
      headers: {
        "ket-version-key": key,
        "ket-invocation": `inv_${Math.random().toString(36).slice(2)}`,
      },
      body: JSON.stringify(body),
    });
    return { status: res.status, ...(await res.json()) };
  };

  return {
    fetches,
    echoes,
    pid: wd.pid as number,
    invoke: (key: string, args: unknown = {}) => post("/invoke", key, args),
    evict: (key: string) => post("/evict", key),
    health: async () => (await fetch(`${base}/health`)).json() as Promise<{ loaded: number }>,
    tails: async () => (await fetch(`${base}/tails`)).json() as Promise<Record<string, unknown>[]>,
    rssMb: () => rssMb(wd.pid as number),
    async stop() {
      wd.kill();
      await exited;
      await new Promise((ok) => bridge.close(ok));
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

/** Resident set size of a process in MiB (Linux /proc; tasklist on Windows for local smoke runs). */
export function rssMb(pid: number): number {
  if (process.platform === "linux") {
    const kb = /VmRSS:\s+(\d+)/.exec(readFileSync(`/proc/${pid}/status`, "utf8"))?.[1];
    return Number(kb) / 1024;
  }
  if (process.platform === "win32") {
    const out = execFileSync("tasklist", ["/FI", `PID eq ${pid}`, "/FO", "CSV", "/NH"], {
      encoding: "utf8",
    });
    return Number(out.split('","')[4]?.replace(/[^\d]/g, "")) / 1024;
  }
  return Number.NaN; // shortcut: no macOS RSS reader, add `ps -o rss=` if anyone benches there
}
