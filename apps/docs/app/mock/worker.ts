// The mock's Web Worker (30 §8.1): the engine and the MCP shim run here, loaded on the first panel opened. Every
// input is a same-origin chunk Vite built from `.data/<version>/mock/` (no fetch, nothing leaves the origin).
import { bridgeOp } from "./bridge-op.ts";
import { createEngine, type Engine, type EngineState } from "./engine.ts";
import { type Field, fieldsOf } from "./fields.ts";
import { createMcp, type Mcp, type McpCtx } from "./mcp.ts";
import type { MockIndex, MockTag, Obj, Validate } from "./types.ts";

const indexes = import.meta.glob<MockIndex>("../../.data/*/mock/index.json", { import: "default" });
const specs = import.meta.glob<MockTag>("../../.data/*/mock/spec/*.json", { import: "default" });
const validators = import.meta.glob<Record<string, Validate>>(
  "../../.data/*/mock/validators/*.js",
  {
    import: "validators",
  },
);
const toolsets = import.meta.glob<Obj[]>("../../.data/*/mock/mcp/*.json", { import: "default" });

export type Request =
  | { type: "init"; version: string; state: EngineState | null }
  | { type: "rest"; req: Parameters<Engine["rest"]>[0]; sim: Parameters<Engine["rest"]>[1] }
  | { type: "mcp"; msg: unknown; ctx: McpCtx; latency?: number }
  | { type: "describe"; op: string }
  | { type: "tool"; name: string }
  | { type: "decide"; id: string; approve: boolean }
  | { type: "op"; op: string; args: Obj }
  | { type: "reset" };

export interface Described {
  op: Pick<
    MockTag["ops"][string],
    | "id"
    | "method"
    | "path"
    | "summary"
    | "risk"
    | "confirm"
    | "dryRun"
    | "idempotent"
    | "errors"
    | "page"
    | "public"
    | "deprecated"
  >;
  fields: Field[];
  example: Obj;
}

let engine: Engine | null = null;
let mcp: Mcp | null = null;

const load = async <T>(table: Record<string, () => Promise<T>>, path: string): Promise<T> => {
  const f = table[`../../.data/${path}`];
  if (!f) throw new Error(`mock data missing: ${path}`);
  return f();
};

async function handle(m: Request): Promise<unknown> {
  if (m.type === "init") {
    const v = m.version;
    const index = await load(indexes, `${v}/mock/index.json`);
    engine = createEngine({
      index,
      tag: (t) => load(specs, `${v}/mock/spec/${t}.json`),
      validators: (n) => load(validators, `${v}/mock/validators/${n}.js`),
      state: m.state ?? undefined,
    });
    mcp = createMcp(engine, { toolset: (s) => load(toolsets, `${v}/mock/mcp/${s}.json`) });
    return { tools: index.tools, defaults: index.defaults, versions: index.mcp.protocol_versions };
  }
  if (!engine || !mcp) throw new Error("mock not started");
  switch (m.type) {
    case "rest": {
      const r = await engine.rest(m.req, m.sim);
      await wait(r.latency);
      return r;
    }
    case "mcp": {
      const r = await mcp.handle(m.msg, m.ctx);
      await wait(m.latency ?? 0);
      return r;
    }
    case "describe": {
      const { op, tag } = await engine.opSpec(m.op);
      const d: Described = {
        op: {
          id: op.id,
          method: op.method,
          path: op.path,
          summary: op.summary,
          risk: op.risk,
          confirm: op.confirm,
          dryRun: op.dryRun,
          idempotent: op.idempotent,
          errors: op.errors,
          page: op.page,
          public: op.public,
          deprecated: op.deprecated,
        },
        fields: fieldsOf(op.input, tag.schemas, op.params),
        example: op.examples[0]?.input ?? {},
      };
      return d;
    }
    case "tool": {
      const t = engine.index.tools.find((x) => x.name === m.name);
      if (!t) throw new Error(`unknown tool ${m.name}`);
      const def =
        (await load(toolsets, `${engine.index.version}/mock/mcp/${t.toolset}.json`)).find(
          (d) => d.name === m.name,
        ) ?? {};
      const { op } = await engine.opSpec(t.op);
      return {
        tool: t,
        description: typeof def.description === "string" ? def.description : "",
        fields: fieldsOf((def.inputSchema ?? {}) as Obj, {}, []),
        example: op.examples[0]?.input ?? {},
      };
    }
    case "decide":
      return mcp.decide(m.id, m.approve);
    case "op":
      return bridgeOp(engine, m.op, m.args);
    case "reset":
      engine.reset();
      mcp.reset();
      return null;
  }
}

const wait = (ms: number) => (ms > 0 ? new Promise((r) => setTimeout(r, ms)) : Promise.resolve());

// the worker scope without the webworker lib (it clashes with the DOM lib the app compiles with)
const scope = self as unknown as {
  onmessage: ((e: MessageEvent<{ id: number; msg: Request }>) => void) | null;
  postMessage: (m: unknown) => void;
};

scope.onmessage = async (e) => {
  const { id, msg } = e.data;
  try {
    const value = await handle(msg);
    const mutates = ["rest", "mcp", "op", "reset"].includes(msg.type);
    scope.postMessage({
      id,
      ok: true,
      value,
      state: mutates && engine ? engine.state() : undefined,
    });
  } catch (err) {
    scope.postMessage({ id, ok: false, error: (err as Error).message });
  }
};
