// The page side of the mock (30 §8.1): one Web Worker per page, started by the first panel opened, with the store
// kept per tab in `sessionStorage` (a worker has no storage; the page may not either, so every access is guarded).
import type { EngineState, MockResponse, RestRequest, Simulate } from "./engine.ts";
import type { Field } from "./fields.ts";
import type { McpCtx } from "./mcp.ts";
import type { MockIndex, Obj } from "./types.ts";
import type { Described, Request } from "./worker.ts";

type Pending = { resolve: (v: unknown) => void; reject: (e: Error) => void };

export interface Started {
  tools: MockIndex["tools"];
  defaults: MockIndex["defaults"];
  versions: string[];
}

export interface ToolInfo {
  tool: MockIndex["tools"][number];
  description: string;
  fields: Field[];
  example: Obj;
}

const version = () =>
  (globalThis as { __KET_DOCS__?: { version?: string } }).__KET_DOCS__?.version || "latest";
const storageKey = () => `ket-docs:mock:${version()}`;

function readState(): EngineState | null {
  try {
    const raw = sessionStorage.getItem(storageKey());
    return raw ? (JSON.parse(raw) as EngineState) : null;
  } catch {
    return null;
  }
}

function writeState(s: EngineState | null) {
  try {
    if (s) sessionStorage.setItem(storageKey(), JSON.stringify(s));
    else sessionStorage.removeItem(storageKey());
  } catch {
    // storage full or blocked: the store lives on in the worker until the tab closes
  }
}

let worker: Worker | null = null;
let started: Promise<Started> | null = null;
let seq = 0;
const pending = new Map<number, Pending>();

function send<T>(msg: Request): Promise<T> {
  if (!worker) {
    worker = new Worker(new URL("./worker.ts", import.meta.url), {
      type: "module",
      name: "ket-docs-mock",
    });
    worker.onmessage = (
      e: MessageEvent<{
        id: number;
        ok: boolean;
        value?: unknown;
        error?: string;
        state?: EngineState;
      }>,
    ) => {
      const p = pending.get(e.data.id);
      pending.delete(e.data.id);
      if (e.data.state) writeState(e.data.state);
      if (!p) return;
      if (e.data.ok) p.resolve(e.data.value);
      else p.reject(new Error(e.data.error));
    };
  }
  const id = ++seq;
  return new Promise<T>((resolve, reject) => {
    pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
    worker?.postMessage({ id, msg });
  });
}

/** Starts the worker once (later calls share the start). */
export function start(): Promise<Started> {
  started ??= send<Started>({ type: "init", version: version(), state: readState() });
  return started;
}

export const mock = {
  start,
  async rest(req: RestRequest, sim: Simulate = {}): Promise<MockResponse> {
    await start();
    return send({ type: "rest", req, sim });
  },
  async mcp(msg: unknown, ctx: McpCtx, latency = 0): Promise<Obj | null> {
    await start();
    return send({ type: "mcp", msg, ctx, latency });
  },
  async describe(op: string): Promise<Described> {
    await start();
    return send({ type: "describe", op });
  },
  async tool(name: string): Promise<ToolInfo> {
    await start();
    return send({ type: "tool", name });
  },
  async decide(id: string, approve: boolean): Promise<unknown> {
    await start();
    return send({ type: "decide", id, approve });
  },
  /** A script's bridge op as an API Op call: the bridge's answer, or null when no Op has that name. */
  async op(
    op: string,
    args: Obj,
  ): Promise<
    { ok: true; data: unknown } | { ok: false; error: { code: string; message: string } } | null
  > {
    await start();
    return send({ type: "op", op, args });
  },
  async reset(): Promise<void> {
    await start();
    await send({ type: "reset" });
    writeState(null);
  },
};
