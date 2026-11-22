// One local workerd process running the real host worker (03 §15.2), with a Node HTTP server as its bridge.
// TCP on 127.0.0.1 everywhere (Windows has no unix sockets for workerd); production renders the same template with
// `unix:` addresses.
import { type ChildProcess, spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { createRequire } from "node:module";
import { createServer as netServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { asset, COMPAT_DATE } from "./assets.ts";
import type { Bundle } from "./bundle.ts";
import { type Invocation, type OpResult, runOp } from "./emulator.ts";

/** The npm `workerd` binary (same version as the server's, 03 §15.2); `WORKERD` overrides it. */
export function workerdBin(): string {
  if (process.env.WORKERD) return process.env.WORKERD;
  return createRequire(import.meta.url)("workerd").default as string;
}

export function workerdVersion(): string {
  const req = createRequire(import.meta.url);
  return (req("workerd/package.json") as { version: string }).version;
}

async function freePort(): Promise<number> {
  const s = netServer();
  await new Promise<void>((ok) => s.listen(0, "127.0.0.1", ok));
  const port = (s.address() as { port: number }).port;
  await new Promise((ok) => s.close(ok));
  return port;
}

const read = (req: IncomingMessage) =>
  new Promise<Buffer>((ok, fail) => {
    const chunks: Buffer[] = [];
    req.on("data", (c: Buffer) => chunks.push(c));
    req.on("end", () => ok(Buffer.concat(chunks)));
    req.on("error", fail);
  });

const json = (res: ServerResponse, status: number, body: unknown) => {
  res.statusCode = status;
  res.setHeader("content-type", status >= 400 ? "application/problem+json" : "application/json");
  res.end(JSON.stringify(body));
};

export interface InvokeResponse {
  result?: unknown;
  error?: { name: string; message?: string; stack?: string; code?: string };
  effects?: { t: string; [k: string]: unknown }[];
  logs?: { level: string; msg: string; attrs?: unknown; ts?: number }[];
  bridge?: { calls: number; us: number };
  spans?: unknown[];
  pending?: number;
  cold?: boolean;
}

export interface WorkerdOptions {
  /** `--inspect`: workerd's inspector on 127.0.0.1:<port> (attach Chrome DevTools) */
  inspectPort?: number;
  /** where workerd's stderr goes (default: kept for error messages) */
  onLog?: (line: string) => void;
}

export class Workerd {
  private bundles = new Map<string, Bundle>();
  private invocations = new Map<string, Invocation>();
  private completed = new Map<string, () => void>();
  private seq = 0;
  private log = "";

  private proc: ChildProcess;
  private bridge: Server;
  private dir: string;
  readonly base: string;
  private constructor(proc: ChildProcess, bridge: Server, dir: string, base: string) {
    this.proc = proc;
    this.bridge = bridge;
    this.dir = dir;
    this.base = base;
  }

  static async start(o: WorkerdOptions = {}): Promise<Workerd> {
    let self: Workerd | undefined;
    const bridge = createServer((req, res) => {
      void self
        ?.serve(req, res)
        .catch((e) => json(res, 500, { code: "unavailable", detail: String(e) }));
    });
    await new Promise<void>((ok) => bridge.listen(0, "127.0.0.1", ok));
    bridge.unref();
    const bridgePort = (bridge.address() as { port: number }).port;
    const port = await freePort();
    const dir = mkdtempSync(join(tmpdir(), "ket-dev-"));
    writeFileSync(join(dir, "host.js"), readFileSync(asset("host.js")));
    const proc = { pool: "dev", n: 0, boot: `dev-${process.pid}`, compat: COMPAT_DATE };
    const conf = readFileSync(asset("ket.capnp.eex"), "utf8")
      .replace("<%= @compat_date %>", COMPAT_DATE)
      .replace("<%= @proc_json %>", JSON.stringify(JSON.stringify(proc)))
      .replace("unix:<%= @bridge_sock %>", `127.0.0.1:${bridgePort}`)
      .replace("unix:<%= @sock %>", `127.0.0.1:${port}`);
    writeFileSync(join(dir, "ket.capnp"), conf);
    const args = ["serve", join(dir, "ket.capnp"), "--experimental"];
    if (o.inspectPort) args.push(`--inspector-addr=127.0.0.1:${o.inspectPort}`);
    const child = spawn(workerdBin(), args, { stdio: ["ignore", "ignore", "pipe"] });
    child.unref();
    (child.stderr as unknown as { unref?: () => void })?.unref?.();
    self = new Workerd(child, bridge, dir, `http://127.0.0.1:${port}`);
    const w = self;
    child.stderr?.on("data", (d: Buffer) => {
      const s = d.toString();
      w.log = (w.log + s).slice(-20_000);
      o.onLog?.(s);
    });
    const kill = () => child.kill();
    process.once("exit", kill);
    for (let i = 0; ; i++) {
      if (child.exitCode !== null)
        throw new Error(`workerd exited with ${child.exitCode}: ${w.log}`);
      try {
        if ((await fetch(`${w.base}/health`)).ok) break;
      } catch {
        if (i > 300) throw new Error(`workerd not ready: ${w.log}`);
        await new Promise((r) => setTimeout(r, 100));
      }
    }
    return w;
  }

  stderr() {
    return this.log;
  }

  /** Makes `bundle` loadable as version `key` (`<scv>:<hash>:<env>`). */
  put(key: string, bundle: Bundle) {
    this.bundles.set(key, bundle);
  }

  async manifest(key: string): Promise<{
    apiVersion: string;
    hooks: { id: string; options: unknown }[];
    capabilities: Record<string, unknown>;
    schedules: unknown[];
  }> {
    const res = await fetch(`${this.base}/manifest`, {
      method: "POST",
      headers: { "ket-version-key": key },
    });
    const body = (await res.json()) as Record<string, unknown>;
    if (!res.ok) {
      const e = body.error as { name: string; message: string } | undefined;
      throw new Error(`manifest of ${key}: ${e?.name ?? res.status}: ${e?.message ?? ""}`);
    }
    return body as never;
  }

  /** POST /invoke as Ket.Scripts.Runtime does (03 §4.1); bridge calls of the invocation run against `inv`. */
  async invoke(
    key: string,
    inv: Invocation,
    body: { env: string; ctx: unknown; config: unknown },
    deadlineMs = 5000,
  ): Promise<{ status: number; json: InvokeResponse; id: string }> {
    const id = `inv_dev${++this.seq}_${process.pid}`;
    this.invocations.set(id, inv);
    try {
      const res = await fetch(`${this.base}/invoke`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "ket-invocation": id,
          "ket-deadline-ms": String(deadlineMs),
          "ket-version-key": key,
          "ket-hook": inv.hook,
        },
        body: JSON.stringify({ v: 1, ...body }),
      });
      const out = (await res.json()) as InvokeResponse;
      // floating calls of a sync hook (un-awaited events.trigger, …) still run: the result waits for the shim's
      // invocation.complete (bounded by its 5 s), so tests see every bridge call the invocation made
      if (out.pending) {
        let timer: NodeJS.Timeout | undefined;
        await Promise.race([
          new Promise<void>((ok) => this.completed.set(id, ok)),
          new Promise<void>((ok) => {
            timer = setTimeout(ok, 6_000);
          }),
        ]);
        clearTimeout(timer);
        this.completed.delete(id);
      }
      this.invocations.delete(id);
      return { status: res.status, json: out, id };
    } catch (e) {
      this.invocations.delete(id);
      throw e;
    }
  }

  private async serve(req: IncomingMessage, res: ServerResponse) {
    const path = req.url ?? "";
    if (path.startsWith("/bridge/v1/bundle/")) {
      const b = this.bundles.get(decodeURIComponent(path.slice("/bridge/v1/bundle/".length)));
      return json(res, b ? 200 : 404, b ?? { code: "not_found", detail: "no such version" });
    }
    const raw = await read(req);
    const inv = this.invocations.get(String(req.headers["ket-invocation"] ?? ""));
    if (!inv)
      return json(res, 403, {
        code: "forbidden_capability",
        detail: "invocation_ended: unknown or finished invocation",
      });
    const op = path.replace(/^\/bridge\/v1\//, "");
    const target = req.headers["ket-target-url"];
    if (op === "net.fetch" && typeof target === "string")
      return this.rawFetch(inv, req, res, target, raw);
    let doc: Record<string, unknown>;
    try {
      doc = JSON.parse(raw.toString() || "{}");
    } catch {
      return json(res, 400, { code: "invalid_input", detail: "body must be a JSON object" });
    }
    if (op === "batch") {
      const ops = (doc.ops ?? []) as { op: string; args?: Record<string, unknown> }[];
      const results: OpResult[] = [];
      for (const o of ops) results.push(await runOp(inv, o.op, o.args ?? {}));
      return json(res, 200, { results });
    }
    const r = await runOp(inv, op, (doc.args ?? {}) as Record<string, unknown>);
    if (op === "invocation.complete") this.completed.get(String(req.headers["ket-invocation"]))?.();
    return json(res, 200, r);
  }

  // plain fetch() in a script: the original request arrives with ket-target-url (03 §5.5)
  private async rawFetch(
    inv: Invocation,
    req: IncomingMessage,
    res: ServerResponse,
    url: string,
    raw: Buffer,
  ) {
    const headers: Record<string, string> = {};
    for (const [k, v] of Object.entries(req.headers))
      if (
        typeof v === "string" &&
        !k.startsWith("ket-") &&
        !["host", "content-length", "connection", "transfer-encoding"].includes(k)
      )
        headers[k] = v;
    const r = await runOp(inv, "net.fetch", {
      url_ref: url,
      method: req.method,
      headers,
      body_b64: raw.length ? raw.toString("base64") : undefined,
      redirect: req.headers["ket-redirect"],
    });
    if (!r.ok) return json(res, 403, { code: r.error.code, detail: r.error.message });
    const d = r.data as { status: number; headers?: Record<string, string>; body_b64?: string };
    res.statusCode = d.status;
    for (const [k, v] of Object.entries(d.headers ?? {}))
      if (!["content-length", "transfer-encoding", "content-encoding"].includes(k))
        res.setHeader(k, v);
    res.end(Buffer.from(d.body_b64 ?? "", "base64"));
  }

  async stop() {
    this.proc.kill();
    await new Promise((ok) =>
      this.proc.exitCode !== null || this.proc.signalCode !== null
        ? ok(null)
        : this.proc.once("exit", ok),
    );
    this.bridge.closeAllConnections();
    await new Promise((ok) => this.bridge.close(ok));
    rmSync(this.dir, { recursive: true, force: true });
  }
}
