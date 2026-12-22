// `ket dev` (03 §15.2): local workerd + host + bridge emulator, rebuild on change (hot reload: a new content hash is
// a new version key), a local HTTP page listing hooks with "invoke with fixture", `--remote` (bridge ops against an
// environment through Op scripts.dev_bridge), `--shadow` (the env's live events into local handlers, dry run) and
// `--inspect` (workerd's DevTools inspector).
import { watch } from "node:fs";
import { createServer, type IncomingMessage, type Server } from "node:http";
import { createRequire } from "node:module";
import { join, relative } from "node:path";
import type { Api } from "./api.ts";
import type { Io } from "./cli.ts";
import type { Project } from "./config.ts";
import { errorText } from "./errors.ts";
import { scanImports } from "./local/bundle.ts";
import { remoteBridge, World } from "./local/emulator.ts";
import { readEnv } from "./local/env.ts";
import { event as eventFixture, forHook } from "./local/fixtures.ts";
import { hooks, type Loaded, LocalRuntime, type Result } from "./local/runtime.ts";
import { findScripts, localScripts } from "./scripts.ts";

type Obj = Record<string, unknown>;

/** The emulator's state from ket.config `dev` and `.env.local` (every entry a secret, by name). */
export function seedWorld(rt: LocalRuntime, p: Project) {
  const d = p.config.dev ?? {};
  const w = rt.world;
  w.config = d.config ?? {};
  w.models = d.models ?? [{ alias: "default" }];
  w.clients = d.clients ?? ["server", "web", "ios", "android"];
  w.flags = d.flags ?? {};
  w.users = (d.users ?? {}) as Record<string, Obj>;
  w.secrets = readEnv(join(p.root, ".env.local"));
}

export interface DevOptions {
  port: number;
  inspect: boolean;
  shadow: boolean;
  remote: boolean;
  api?: Api;
  envId?: string;
  /** resolves npm imports that node_modules does not have (esm.sh, pinned) */
  deps?: (imports: string[]) => Promise<{ aliases: Record<string, string> }>;
}

export interface DevSession {
  runtime: LocalRuntime;
  /** the local page, e.g. http://127.0.0.1:8787 */
  url: string;
  reload(): Promise<void>;
  stop(): Promise<void>;
}

export async function startDev(p: Project, o: DevOptions, io: Io): Promise<DevSession> {
  const rt = await LocalRuntime.start({
    inspectPort: o.inspect ? 9229 : undefined,
    onLog: (l) => io.err(l),
  });
  seedWorld(rt, p);
  if (o.remote && o.api && o.envId) {
    rt.world.remote = remoteBridge(o.api, o.envId);
    io.out(`bridge: remote (${o.envId}; production environments are read-only)\n`);
  } else if (process.env.KET_DEV_AI === "remote" && o.api && o.envId) {
    const remote = remoteBridge(o.api, o.envId);
    rt.world.decide = (args) =>
      remote
        .call(
          {
            world: rt.world,
            trace: {
              fetches: [],
              triggered: [],
              wouldDo: [],
              ops: [],
              lateLogs: [],
              lateErrors: [],
            },
            hook: "",
            capabilities: { ai: ["decide"] },
          },
          "ai.smart_decide",
          args,
        )
        .then((r) => (r as Obj).choice);
  }
  if (o.inspect) io.out("inspector: attach Chrome DevTools to 127.0.0.1:9229\n");

  const req = createRequire(join(p.root, "package.json"));
  const resolvable = (spec: string) => {
    try {
      req.resolve(spec);
      return true;
    } catch {
      return false;
    }
  };

  const reload = async () => {
    const t0 = Date.now();
    for (const s of findScripts(p.scriptsDir)) {
      if (s.external) {
        io.out(`${s.slug}: runs in another tool, ket dev does not call it\n`);
        continue;
      }
      try {
        const missing = (await scanImports(s.entry)).filter((x) => !resolvable(x));
        const aliases = missing.length && o.deps ? (await o.deps(missing)).aliases : {};
        const l = await rt.load(s.slug, s.entry, { aliases });
        io.out(`${s.slug}: ${l.manifest.hooks.map((h) => h.id).join(", ") || "(no hooks)"}\n`);
        for (const w of l.warnings) io.err(`${s.slug}: warning: ${w}\n`);
      } catch (e) {
        io.err(
          `${s.slug}: ${(e as Error).message}\n  Fix: correct ${s.entry} and save; it reloads by itself\n`,
        );
      }
    }
    io.out(`built in ${Date.now() - t0} ms\n`);
  };
  await reload();

  // hot reload: a change under the scripts dir rebuilds every script (each gets a new version key)
  let timer: NodeJS.Timeout | undefined;
  let watcher: ReturnType<typeof watch> | undefined;
  try {
    watcher = watch(p.scriptsDir, { recursive: true }, (_e, f) => {
      if (f && /\.test\./.test(String(f))) return;
      clearTimeout(timer);
      timer = setTimeout(() => void reload(), 100);
    });
  } catch {
    io.err(`warning: cannot watch ${p.scriptsDir}; restart ket dev after edits\n`);
  }

  const server = await listen(p, rt, o, io);
  const url = `http://127.0.0.1:${(server.address() as { port: number }).port}`;
  io.out(`ket dev: ${url}\n`);

  const ctl = new AbortController();
  if (o.shadow && o.api && o.envId) void shadow(rt, o.api, o.envId, ctl.signal, io);

  return {
    runtime: rt,
    url,
    reload,
    async stop() {
      ctl.abort();
      watcher?.close();
      clearTimeout(timer);
      server.closeAllConnections();
      await new Promise((ok) => server.close(ok));
      await rt.stop();
    },
  };
}

const body = (req: IncomingMessage) =>
  new Promise<Obj>((ok, fail) => {
    let s = "";
    req.on("data", (c: Buffer) => {
      s += c.toString();
      if (s.length > 1_048_576) req.destroy(new Error("body over 1 MB"));
    });
    req.on("end", () => {
      try {
        ok(s ? (JSON.parse(s) as Obj) : {});
      } catch (e) {
        fail(e);
      }
    });
    req.on("error", fail);
  });

async function listen(p: Project, rt: LocalRuntime, o: DevOptions, io: Io): Promise<Server> {
  const server = createServer((req, res) => {
    const send = (status: number, v: unknown, type = "application/json") => {
      res.statusCode = status;
      res.setHeader("content-type", type);
      res.end(type === "application/json" ? JSON.stringify(v) : String(v));
    };
    const url = new URL(req.url ?? "/", "http://x");
    void (async () => {
      try {
        // the page and its API answer only this machine; a DNS-rebinding page gets a 403
        const host = String(req.headers.host ?? "");
        if (!/^(127\.0\.0\.1|localhost)(:\d+)?$/.test(host))
          return send(403, { error: "local only" });
        if (req.method === "GET" && url.pathname === "/")
          return send(200, PAGE, "text/html; charset=utf-8");
        if (req.method === "GET" && url.pathname === "/api/scripts")
          return send(
            200,
            rt.list().map((s: Loaded) => ({
              name: s.name,
              entry: relative(p.root, s.entry),
              hooks: s.manifest.hooks,
              capabilities: s.manifest.capabilities,
            })),
          );
        if (req.method === "GET" && url.pathname === "/api/fixture")
          return send(200, forHook(url.searchParams.get("hook") ?? "", hooks().families));
        if (req.method === "POST" && url.pathname === "/api/invoke") {
          if (req.headers["content-type"] !== "application/json")
            return send(415, { error: "application/json only" });
          const b = await body(req);
          const hook = String(b.hook ?? "");
          const ctx = (b.ctx as Obj | undefined) ?? forHook(hook, hooks().families);
          return send(200, await rt.invoke(hook, ctx, { script: b.script as string | undefined }));
        }
        if (req.method === "POST" && url.pathname === "/api/replay") {
          // "invoke with a recent real invocation": its captured ctx, against the local working copy
          if (!o.api || !o.envId) return send(400, { error: "replay needs ket login and --env" });
          const b = await body(req);
          const got = await o.api.call<{
            invocation: { hook: string };
            capture: { ctx: Obj } | null;
          }>("script_invocations.get", { env_id: o.envId, inv_id: String(b.inv_id ?? "") });
          if (!got.capture) return send(404, { error: "no captured ctx" });
          return send(200, await rt.invoke(got.invocation.hook, got.capture.ctx));
        }
        if (req.method === "POST" && url.pathname === "/api/reload") {
          await reloadVia(rt, p, io);
          return send(200, { ok: true });
        }
        send(404, { error: "not found" });
      } catch (e) {
        send(500, { error: (e as Error).message });
      }
    })();
  });
  const tryPort = (port: number) =>
    new Promise<void>((ok, fail) => {
      server.once("error", fail);
      server.listen(port, "127.0.0.1", () => {
        server.off("error", fail);
        ok();
      });
    });
  try {
    await tryPort(o.port);
  } catch {
    // e.g. 8787 sits in a Windows reserved range: any free port then
    await tryPort(0);
  }
  return server;
}

async function reloadVia(rt: LocalRuntime, p: Project, io: Io) {
  for (const s of localScripts(p.scriptsDir)) {
    try {
      await rt.load(s.slug, s.entry);
    } catch (e) {
      io.err(`${s.slug}: ${(e as Error).message}\n`);
    }
  }
}

/** `--shadow` (03 §15.2): the env's live events run the matching local handlers in dry run; effects are printed. */
async function shadow(rt: LocalRuntime, api: Api, envId: string, signal: AbortSignal, io: Io) {
  const world = Object.assign(new World(), rt.world, {
    dryRun: true,
    remote: undefined,
    kv: new Map(),
    idem: new Map(),
  });
  io.out(`shadow: live events of ${envId} run local handlers in dry run\n`);
  try {
    for await (const f of api.sse(
      `/api/v1/environments/${encodeURIComponent(envId)}/events/tail`,
      signal,
    )) {
      if (f.event === "error") {
        io.err(`shadow: ${f.data}\n`);
        return;
      }
      if (f.event !== "rows") continue;
      for (const row of (JSON.parse(f.data) as { rows: Obj[] }).rows) {
        const hook = `events.trigger:${row.event}`;
        if (!rt.find(hook)) continue;
        const ctx = eventFixture(String(row.event), {
          event: {
            id: row.uuid,
            props: row.properties ?? {},
            ts: Date.parse(String(row.ts)) || Date.now(),
          },
          user: row.user_id
            ? {
                id: row.user_id,
                appId: row.distinct_id ?? null,
                verified: false,
                props: {},
                propsLoaded: false,
              }
            : null,
        });
        const r: Result = await rt.invoke(hook, ctx, { world });
        io.out(
          `shadow ${hook} ${r.status} effects=${JSON.stringify(r.effects)} would_do=${JSON.stringify(r.would_do)}\n`,
        );
      }
    }
  } catch (e) {
    if (!signal.aborted) io.err(`shadow: ${errorText(e)}`);
  }
}

const PAGE = `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>ket dev</title><style>
:root{color-scheme:light dark;font:14px system-ui,sans-serif}body{margin:0 auto;max-width:960px;padding:16px}
h1{font-size:18px}section{border:1px solid #8884;border-radius:8px;padding:12px;margin:12px 0}
textarea{width:100%;min-height:160px;font:12px ui-monospace,monospace;box-sizing:border-box}
pre{white-space:pre-wrap;font:12px ui-monospace,monospace;background:#8881;padding:8px;border-radius:6px;overflow:auto}
button{font:inherit;padding:4px 10px;margin:2px}label{display:block;margin:6px 0 2px}
</style></head><body><h1>ket dev</h1><p>Scripts and hooks of this project. Pick a hook, edit the fixture ctx, invoke it in the local workerd.</p>
<div id="scripts">loading…</div>
<section><label for="hook">Hook</label><input id="hook" size="60"><label for="ctx">ctx (JSON)</label><textarea id="ctx"></textarea>
<button id="go">Invoke with fixture</button> <input id="inv" placeholder="inv_… (captured)" size="30"><button id="replay">Invoke with recent real invocation</button>
<pre id="out" aria-live="polite"></pre></section>
<script>
const $=(id)=>document.getElementById(id);
async function load(){const s=await (await fetch('/api/scripts')).json();$('scripts').innerHTML='';
for(const x of s){const d=document.createElement('section');const h=document.createElement('strong');h.textContent=x.name+' — '+x.entry;d.append(h);
for(const k of x.hooks){const b=document.createElement('button');b.textContent=k.id;b.onclick=async()=>{$('hook').value=k.id;
$('ctx').value=JSON.stringify(await (await fetch('/api/fixture?hook='+encodeURIComponent(k.id))).json(),null,2)};d.append(b)}
$('scripts').append(d)}}
async function post(p,b){const r=await fetch(p,{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(b)});$('out').textContent=JSON.stringify(await r.json(),null,2)}
$('go').onclick=()=>post('/api/invoke',{hook:$('hook').value,ctx:JSON.parse($('ctx').value||'{}')});
$('replay').onclick=()=>post('/api/replay',{inv_id:$('inv').value});
load();
</script></body></html>`;
