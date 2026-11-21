// Trusted host worker (03 §4.2): /health, /prewarm, /manifest, /invoke, plus the `Bridge` and `Egress` loopbacks that
// script isolates reach Elixir through. Invoke protocol: 03 §4.1. Bridge wire format: 03 §5.2 (see `post`).
import { WorkerEntrypoint } from "cloudflare:workers";

interface Proc {
  boot: string;
  pool: string;
  n: number;
  compat: string;
  max_inflight?: number;
}
interface HostEnv {
  LOADER: { get(key: string, code: () => Promise<unknown>): { getEntrypoint(): Entry } };
  KET_BRIDGE: { fetch(url: string, init?: unknown): Promise<Response> };
  PROC: Proc;
}
interface Entry {
  ping(): Promise<string>;
  manifest(): Promise<unknown>;
  invoke(call: unknown): Promise<{ pending?: number }>;
}
interface Exports {
  Bridge(o: { props: unknown }): unknown;
  Egress(o: { props: unknown }): unknown;
}
interface Meta {
  deadline?: number;
  rid?: string;
}
type Res =
  | { ok: true; data: unknown }
  | { ok: false; error: { code: string; message: string; details?: unknown } };

const TAIL_MS = 5_000; // a handle stays valid this long after the deadline (03 §5.3)
const DEFAULT_MAX_INFLIGHT = 256;
const OP = /^[a-z][a-z0-9_]*(\.[a-z0-9_]+)*$/;

const loaded = new Set<string>();
const failed = new Set<string>(); // keys whose bundle fetch failed: answered 422
// inv → {scv, env}: lets Egress check that a fetch() tagged with `inv` belongs to a live invocation of its version
const inflight = new Map<string, { env: string; scv: string; expiresAt: number }>();

const keyScv = (key: string) => key.split(":")[0];
const keyEnv = (key: string) => key.split(":")[2] ?? "";

const STATUS_CODE: Record<number, string> = {
  400: "invalid_input",
  401: "forbidden_capability",
  403: "forbidden_capability",
  404: "not_found",
  408: "deadline_exceeded",
  409: "conflict",
  422: "invalid_input",
  429: "rate_limited",
  504: "deadline_exceeded",
};

/** One bridge HTTP call. Always resolves to a plain result so errors cross the RPC boundary with their `code`. */
async function post(
  env: HostEnv,
  path: string,
  inv: string,
  meta: Meta,
  body: unknown,
): Promise<Res | { results: Res[] }> {
  const headers: Record<string, string> = {
    "content-type": "application/json",
    "ket-invocation": inv,
  };
  if (meta.deadline !== undefined)
    headers["ket-deadline-ms"] = String(Math.max(0, Math.round(meta.deadline - Date.now())));
  if (meta.rid) headers["x-request-id"] = meta.rid;
  try {
    const res = await env.KET_BRIDGE.fetch(`http://bridge${path}`, {
      method: "POST",
      headers,
      body: JSON.stringify(body),
    });
    const text = await res.text();
    let j: Record<string, unknown> | null = null;
    try {
      j = JSON.parse(text);
    } catch {}
    if (res.ok && j && ("ok" in j || "results" in j)) return j as unknown as Res;
    // 4xx/5xx application/problem+json: {type, title, status, code, detail?, details?}
    const code = typeof j?.code === "string" ? j.code : (STATUS_CODE[res.status] ?? "unavailable");
    const message = String(j?.detail ?? j?.title ?? j?.message ?? `bridge answered ${res.status}`);
    return { ok: false, error: { code, message, details: j?.details } };
  } catch (e) {
    return {
      ok: false,
      error: { code: "unavailable", message: `bridge unreachable: ${(e as Error).message}` },
    };
  }
}

const invalidOp = (op: string): Res | null =>
  OP.test(op) ? null : { ok: false, error: { code: "invalid_input", message: "bad op name" } };

/** Loopback given to script code as env.KET. Elixir is the authority for `inv` (03 §5.3); nothing here widens a grant. */
export class Bridge extends WorkerEntrypoint<HostEnv> {
  async call(inv: string, meta: Meta, op: string, args: unknown) {
    return invalidOp(op) ?? post(this.env, `/bridge/v1/${op}`, inv, meta, { args });
  }
  async batch(inv: string, meta: Meta, ops: { op: string; args: unknown }[]) {
    const bad = ops.map((o) => invalidOp(o.op)).find(Boolean);
    return bad ?? post(this.env, "/bridge/v1/batch", inv, meta, { ops });
  }
}

/** Script globalOutbound: the shim's fetch() wrapper tags each request with its invocation (`ket-invocation`). */
export class Egress extends WorkerEntrypoint<HostEnv, { scv: string; envId: string }> {
  async fetch(req: Request) {
    const now = Date.now();
    const inv = req.headers.get("ket-invocation") ?? "";
    const e = inflight.get(inv);
    if (!e || e.expiresAt < now || e.scv !== this.ctx.props.scv || e.env !== this.ctx.props.envId)
      return new Response("no invocation in flight", { status: 403 });
    const h = new Headers(req.headers);
    h.set("ket-target-url", req.url);
    h.set("ket-deadline-ms", String(Math.max(0, e.expiresAt - TAIL_MS - now)));
    return this.env.KET_BRIDGE.fetch("http://bridge/bridge/v1/net.fetch", {
      method: req.method,
      headers: h,
      body: req.body,
    });
  }
}

function load(env: HostEnv, ctx: { exports: Exports }, key: string) {
  return env.LOADER.get(key, async () => {
    failed.delete(key);
    const res = await env.KET_BRIDGE.fetch(
      `http://bridge/bridge/v1/bundle/${encodeURIComponent(key)}`,
    );
    if (!res.ok) {
      failed.add(key);
      throw new Error(`bundle fetch answered ${res.status}`);
    }
    const { mainModule, modules, limits, compatibilityDate, compatibilityFlags } =
      (await res.json()) as {
        mainModule: string;
        modules: Record<string, unknown>;
        limits?: unknown;
        compatibilityDate?: string; // baked into the version at build time (03 §9.6)
        compatibilityFlags?: string[];
      };
    const props = { scv: keyScv(key), envId: keyEnv(key) };
    return {
      compatibilityDate: compatibilityDate ?? env.PROC.compat,
      ...(compatibilityFlags ? { compatibilityFlags } : {}),
      mainModule,
      modules,
      env: { KET: ctx.exports.Bridge({ props }) },
      globalOutbound: ctx.exports.Egress({ props }),
      limits: limits ?? { cpuMs: 500, subRequests: 100 }, // advisory in OSS workerd (S2 F7)
    };
  });
}

export default {
  async fetch(req: Request, env: HostEnv, ctx: { exports: Exports }): Promise<Response> {
    const url = new URL(req.url);
    if (url.pathname === "/health")
      return Response.json({ boot: env.PROC.boot, isolates: loaded.size });
    const key = req.headers.get("ket-version-key") ?? "";
    if (url.pathname === "/prewarm" || url.pathname === "/manifest") {
      try {
        const entry = load(env, ctx, key).getEntrypoint();
        loaded.add(key);
        if (url.pathname === "/manifest") return Response.json(await entry.manifest());
        await entry.ping();
        failed.delete(key);
        return new Response(null, { status: 204 });
      } catch (e) {
        return fail(key, e);
      }
    }
    if (url.pathname !== "/invoke" || req.method !== "POST")
      return new Response("not found", { status: 404 });

    const ms = Number(req.headers.get("ket-deadline-ms") ?? NaN);
    const inv = req.headers.get("ket-invocation");
    if (!key || !inv || !Number.isFinite(ms) || ms <= 0) {
      return Response.json(
        {
          error: {
            name: "BadRequest",
            message: "ket-version-key, ket-invocation and ket-deadline-ms are required",
          },
        },
        { status: 400 },
      );
    }
    if (inflight.size >= (env.PROC.max_inflight ?? DEFAULT_MAX_INFLIGHT)) {
      for (const [k, v] of inflight) if (v.expiresAt < Date.now()) inflight.delete(k);
      if (inflight.size >= (env.PROC.max_inflight ?? DEFAULT_MAX_INFLIGHT)) {
        return Response.json({ error: { name: "Overloaded" } }, { status: 503 });
      }
    }
    const body = (await req.json()) as Record<string, unknown>;
    const startedAt = Date.now();
    const deadline = startedAt + ms; // relative on the wire, absolute inside
    inflight.set(inv, { env: keyEnv(key), scv: keyScv(key), expiresAt: deadline + TAIL_MS });
    const call = {
      ...body,
      hook: req.headers.get("ket-hook"),
      inv,
      deadline,
      key,
      requestId: req.headers.get("x-request-id") ?? undefined,
      idempotencyKey: req.headers.get("ket-idempotency-key") ?? undefined,
    };
    // 03 §14.1 script_invocations.cold: the first invoke of a version in this process loads its isolate
    const cold = !loaded.has(key);
    let timer: ReturnType<typeof setTimeout> | undefined;
    const expired = new Promise<null>((resolve) => {
      timer = setTimeout(() => resolve(null), ms);
    });
    try {
      // a CPU-bound handler never yields, so this timer cannot fire: the Elixir watchdog kills the process
      const out = await Promise.race([load(env, ctx, key).getEntrypoint().invoke(call), expired]);
      if (out === null)
        return Response.json({ error: { name: "DeadlineExceeded" } }, { status: 504 }); // handle lives until deadline + tail
      loaded.add(key);
      failed.delete(key);
      if (!out.pending) inflight.delete(inv); // else floating bridge calls may still need the handle (Egress)
      return Response.json({ ...out, cold });
    } catch (e) {
      inflight.delete(inv);
      if (failed.has(key)) {
        return Response.json(
          { error: { name: "LoadError", message: (e as Error).message } },
          { status: 422 },
        );
      }
      const err = e as Error;
      return Response.json({
        error: { name: err.name, message: err.message, stack: err.stack },
        effects: [],
        logs: [],
      });
    } finally {
      clearTimeout(timer);
    }
  },
};

function fail(key: string, e: unknown): Response {
  const err = e as Error;
  return Response.json(
    { error: { name: failed.has(key) ? "LoadError" : err.name, message: err.message } },
    { status: failed.has(key) ? 422 : 500 },
  );
}
