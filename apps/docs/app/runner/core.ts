// The script and hook runner of the docs site (30 §8.6): the reader's TypeScript is stripped by Sucrase, runs with
// the real script shim (`runtime/script-api`), and every bridge op goes to the bridge emulator of `ket dev` and
// `@ket/script-test` (`packages/cli/src/local/emulator.ts`) over a mocked world; an op the emulator does not know
// but the API has goes to the docs mock engine (`deps.op`). Runs in the runner worker (browser) and in Vitest (node).
import { transform } from "sucrase";
import {
  type FetchCall,
  type FetchMock,
  type Invocation,
  type Model,
  newTrace,
  type OpResult,
  runOp,
  World,
} from "../../../../packages/cli/src/local/emulator.ts";
import {
  type BridgeEnv,
  declaredCapabilities,
  type Effect,
  isBackground,
  type LogLine,
  registry,
  resetRegistry,
  type Span,
} from "../../../../runtime/script-api/src/core.ts";
import KetEntrypoint, { SCRATCH } from "../../../../runtime/script-api/src/entry.ts";
import { installBuffer } from "./shims/buffer.ts";

type Obj = Record<string, unknown>;

/** A hook family as the runner needs it (`hooks.json`). */
export interface Family {
  id: string;
  ctx_schema: string;
  no_background: boolean;
  sync: {
    default_timeout_ms: number | null;
    decide_default_timeout_ms: number | null;
    effects_allowed: string[];
  };
  background: { effects_allowed: string[] };
  ops_allowed: { sync: string[]; background: string[] };
}

/** The mocked world of a run: the shape of `@ket/script-test`'s configure and mocks. */
export interface WorldSpec {
  config?: Obj;
  secrets?: Record<string, string>;
  models?: Model[];
  clients?: string[];
  /** connector name → `kind_op` → answer */
  connectors?: Record<string, Obj>;
  /** fetch mocks, first match wins; an unmatched fetch answers 200 with an empty body */
  fetch?: FetchMock[];
  /** bridge op → answer */
  ops?: Obj;
  /** user key (`app:<appId>`, a Ket user id or `anon`) → User Store values */
  kv?: Record<string, Obj>;
  users?: Record<string, Obj>;
  flags?: Obj;
}

export interface RunInput {
  code: string;
  /** `hook`: the module registers hooks and one is invoked with `ctx`; `script`: the code runs once inside an
   * invocation (a util's example); `auto`: `hook` when the module registers one, else `script` */
  mode: "hook" | "script" | "auto";
  /** the hook (or family) to invoke; default the first one the script registers */
  hook?: string;
  ctx?: Obj;
  world?: WorldSpec;
  families: Family[];
  /** the invocation deadline the shim sees; the page stops the worker after 2 s regardless */
  deadlineMs?: number;
}

export interface RunError {
  name: string;
  message: string;
  code?: string;
  line?: number;
  column?: number;
}

export interface Run {
  status: "ok" | "error" | "effect_rejected";
  /** the hooks the script registers */
  hooks: string[];
  hook: string | null;
  result: unknown;
  error?: RunError;
  effects: Effect[];
  logs: LogLine[];
  spans: Span[];
  /** bridge ops in call order (log flushes left out) */
  ops: { op: string; args: Obj; ok: boolean }[];
  fetches: FetchCall[];
  triggered: { name: string; user?: unknown; props?: unknown; data?: unknown }[];
  /** the User Store after the run, per user key */
  kv: Record<string, Obj>;
  /** failures of floating promises */
  late: { name: string; message: string }[];
  ms: number;
}

export interface RunDeps {
  /** answers a bridge op the emulator does not know (the docs mock engine); null when it is no API Op */
  op?: (op: string, args: Obj) => Promise<OpResult | null>;
}

// biome-ignore lint/complexity/useArrowFunction: the constructor of async functions, not a callback
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor as new (
  ...args: string[]
) => (...a: unknown[]) => Promise<unknown>;
const FRAME = /(?:<anonymous>|> (?:Async)?Function):(\d+):(\d+)/;

/** Lines the engine puts before a `new Function` body (2 in V8 and SpiderMonkey), measured once. */
let header: number | null = null;
function headerLines(): number {
  if (header !== null) return header;
  try {
    new Function("throw new Error('probe')")();
  } catch (e) {
    const m = FRAME.exec(String((e as Error).stack));
    header = m ? Number(m[1]) - 1 : 2;
  }
  return header ?? 2;
}

/** Where in the reader's code an error happened: its innermost frame inside the compiled function. */
function located(e: unknown): RunError {
  const err = e as { name?: string; message?: string; code?: string; stack?: string };
  const out: RunError = { name: err?.name ?? "Error", message: err?.message ?? String(e) };
  if (err?.code) out.code = err.code;
  const m = FRAME.exec(String(err?.stack ?? ""));
  if (m) {
    out.line = Number(m[1]) - headerLines();
    out.column = Number(m[2]);
  }
  return out;
}

/** TypeScript → a CommonJS-shaped body (`exports`, `require`), line numbers kept. */
export function compile(code: string): { js: string } | { error: RunError } {
  try {
    const { code: js } = transform(code, {
      transforms: ["typescript", "imports"],
      disableESTransforms: true,
      filePath: "script.ts",
    });
    return { js };
  } catch (e) {
    const m = /\((\d+):(\d+)\)/.exec((e as Error).message);
    return {
      error: {
        name: "SyntaxError",
        message: (e as Error).message.replace(/\s*\(\d+:\d+\)$/, ""),
        ...(m ? { line: Number(m[1]), column: Number(m[2]) + 1 } : {}),
      },
    };
  }
}

const requireNone = (name: string) => {
  throw new Error(`import "${name}": packages are not available in the browser runner`);
};

/** Model aliases and client names the code names (`ctx.models("x")`, `ctx.clients("y")`) join the world. */
function worldFor(code: string, spec: WorldSpec = {}): World {
  const w = new World();
  w.config = { ...spec.config };
  w.secrets = { ...spec.secrets };
  const models = [...(spec.models ?? [])];
  for (const [, alias] of code.matchAll(/models\(\s*["'`]([\w.:-]+)["'`]/g))
    if (!models.some((m) => m.alias === alias)) models.push({ alias });
  if (!models.some((m) => m.alias === "default")) models.unshift({ alias: "default" });
  w.models = models;
  const clients = new Set(spec.clients ?? ["server", "web", "ios", "android"]);
  for (const [, c] of code.matchAll(/clients\(\s*["'`]([\w.-]+)["'`]/g)) clients.add(c);
  w.clients = [...clients];
  w.connectors = { ...spec.connectors };
  // nothing leaves the browser: an unmatched fetch is answered here, and recorded like the others
  w.fetchMocks = [...(spec.fetch ?? []), { url: "*", status: 200 }];
  w.passthrough = false;
  w.ops = { ...spec.ops };
  w.users = { ...spec.users };
  w.flags = { ...spec.flags };
  for (const [user, values] of Object.entries(spec.kv ?? {})) {
    const m = w.kvOf(user);
    for (const [k, v] of Object.entries(values)) m.set(k, { v, ver: 1 });
  }
  return w;
}

const familyOf = (hook: string) => hook.replace(/:.*$/, "").replace(/\.background$/, "");

/** The registered hook to invoke: `want` exactly, else the first of its family, else the first registered. */
export function pickHook(hooks: string[], want?: string): string | null {
  if (!hooks.length) return null;
  if (want && hooks.includes(want)) return want;
  return (want && hooks.find((h) => familyOf(h) === familyOf(want))) || hooks[0];
}

// the shim's globals wrap `fetch` when they load: point it at the bridge first, so a script's fetch() is a mocked
// `net.fetch` like every other egress (03 §5.5)
let route: ((op: string, args: Obj) => Promise<OpResult>) | null = null;
let globalsLoaded: Promise<unknown> | null = null;
function loadGlobals(): Promise<unknown> {
  if (!globalsLoaded) {
    installBuffer();
    globalThis.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
      if (!route) throw new Error("fetch outside an invocation");
      const req = new Request(input, init);
      const body = new Uint8Array(await req.arrayBuffer());
      const r = await route("net.fetch", {
        url_ref: req.url,
        method: req.method,
        headers: Object.fromEntries(req.headers),
        ...(body.length ? { body_b64: Buffer.from(body).toString("base64") } : {}),
      });
      if (!r.ok) throw new Error(r.error.message);
      const d = r.data as { status: number; headers: Record<string, string>; body_b64: string };
      return new Response(d.status === 204 ? null : Buffer.from(d.body_b64, "base64"), {
        status: d.status,
        headers: d.headers,
      });
    };
    globalsLoaded = import("../../../../runtime/script-api/src/globals.ts");
  }
  return globalsLoaded;
}

/** Runs `input` once: compile, evaluate, invoke, and everything the invocation did. Never throws. */
export async function runScript(input: RunInput, deps: RunDeps = {}): Promise<Run> {
  const t0 = performance.now();
  const out: Run = {
    status: "error",
    hooks: [],
    hook: null,
    result: null,
    effects: [],
    logs: [],
    spans: [],
    ops: [],
    fetches: [],
    triggered: [],
    kv: {},
    late: [],
    ms: 0,
  };
  const done = (patch: Partial<Run>): Run => ({
    ...out,
    ...patch,
    ms: Math.round(performance.now() - t0),
  });
  await loadGlobals();
  const c = compile(input.code);
  if ("error" in c) return done({ error: c.error });
  let fn: (...a: unknown[]) => Promise<unknown>;
  try {
    fn = new AsyncFunction("exports", "require", "module", c.js);
  } catch (e) {
    return done({ error: located(e) });
  }
  const mod = { exports: {} as Obj };
  resetRegistry();
  const g = globalThis as unknown as Record<symbol, unknown>;
  delete g[SCRATCH];

  let mode = input.mode;
  if (mode !== "script") {
    try {
      await fn(mod.exports, requireNone, mod);
    } catch (e) {
      // module-scope code that needs an invocation: in `auto`, it runs as a script instead
      const outside = (e as { details?: Obj }).details?.reason === "invocation_ended";
      if (!(mode === "auto" && outside)) return done({ error: located(e) });
    }
    out.hooks = [...registry.keys()];
    if (mode === "auto") mode = out.hooks.length ? "hook" : "script";
  }
  let hook = "scratch";
  if (mode === "script") {
    resetRegistry();
    g[SCRATCH] = () => fn(mod.exports, requireNone, mod);
  } else {
    const picked = pickHook(out.hooks, input.hook);
    if (!picked) return done({ error: { name: "Error", message: "the script registers no hook" } });
    hook = picked;
    out.hook = hook;
  }

  const fam = input.families.find((f) => f.id === familyOf(hook));
  const background = isBackground(hook);
  const world = worldFor(input.code, input.world);
  const inv: Invocation = {
    world,
    trace: newTrace(),
    hook,
    get capabilities() {
      return (declaredCapabilities ?? {}) as Obj;
    },
    opsAllowed: fam ? (background ? fam.ops_allowed.background : fam.ops_allowed.sync) : undefined,
  };
  const call = async (op: string, args: Obj): Promise<OpResult> => {
    const r = await runOp(inv, op, args);
    if (r.ok || r.error.code !== "unavailable" || !/not emulated locally/.test(r.error.message))
      return r;
    const m = deps.op ? await deps.op(op, args) : null;
    if (m) {
      inv.trace.ops[inv.trace.ops.length - 1].ok = m.ok;
      return m;
    }
    return {
      ok: false,
      error: { ...r.error, message: r.error.message.replace(" or use --remote", "") },
    };
  };
  // the emulator's error details are `unknown`, the wire's an object: the same values
  type Res = Awaited<ReturnType<BridgeEnv["call"]>>;
  const env: BridgeEnv = {
    call: async (_inv, _meta, op, args) => (await call(op, args as Obj)) as Res,
    async batch(_inv, _meta, ops) {
      const results: Res[] = [];
      for (const o of ops) results.push((await call(o.op, o.args as Obj)) as Res);
      return { results };
    },
  };
  route = call;
  const ctx = input.ctx ?? {};
  const config = await runOp(inv, "config.get", {});
  const entry = new KetEntrypoint({ waitUntil: () => {}, props: {} }, { KET: env });
  const deadline = Date.now() + (input.deadlineMs ?? 2000);
  let r: Obj;
  try {
    r = (await entry.invoke({
      hook,
      inv: "inv_tryit",
      deadline,
      requestId: "req_tryit",
      env: String((ctx.env as Obj | undefined)?.id ?? "env_local"),
      ctx: mode === "script" ? { project: { timezone: "UTC" }, scratch: {} } : ctx,
      config: (config.ok ? config.data : undefined) as Obj | undefined,
    })) as Obj;
  } finally {
    route = null;
  }
  const effects = (r.effects ?? []) as Effect[];
  const allowed = fam
    ? background
      ? fam.background.effects_allowed
      : fam.sync.effects_allowed
    : undefined;
  const rejected = mode === "hook" && allowed && effects.find((e) => !allowed.includes(e.t));
  const kv: Record<string, Obj> = {};
  for (const [user, m] of world.kv) {
    const vals = Object.fromEntries([...m].map(([k, v]) => [k, v.v]));
    if (Object.keys(vals).length) kv[user] = vals;
  }
  const error = rejected
    ? { name: "EffectRejected", message: `effect ${rejected.t} is not allowed in ${hook}` }
    : r.error
      ? located(r.error)
      : undefined;
  return done({
    status: rejected ? "effect_rejected" : error ? "error" : "ok",
    result: r.result ?? null,
    ...(error ? { error } : {}),
    effects: rejected ? [] : effects,
    logs: (r.logs ?? []) as LogLine[],
    spans: (r.spans ?? []) as Span[],
    ops: inv.trace.ops.filter(
      (o) => !["config.get", "log.flush", "invocation.complete"].includes(o.op),
    ),
    fetches: inv.trace.fetches,
    triggered: inv.trace.triggered,
    kv,
    late: inv.trace.lateErrors as Run["late"],
  });
}
