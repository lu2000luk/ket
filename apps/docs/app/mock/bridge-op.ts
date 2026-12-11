// A script's bridge op that is an API Op (30 §8.6), answered by the mock engine as a secret key of the mock's
// environment; null when the engine has no such Op. The runner's worker asks the page, the page's mock worker
// calls this, so scripts and the REST panels share one store.
import type { Engine } from "./engine.ts";
import type { Obj } from "./types.ts";

export type BridgeAnswer =
  | { ok: true; data: unknown }
  | { ok: false; error: { code: string; message: string; details?: unknown } };

export async function bridgeOp(
  engine: Engine,
  op: string,
  args: Obj,
): Promise<BridgeAnswer | null> {
  if (!engine.route(op)) return null;
  const { op: spec } = await engine.opSpec(op);
  const props = (spec.input.properties ?? {}) as Obj;
  const input = { ...args };
  for (const [k, v] of [
    ["env_id", engine.index.defaults.env],
    ["project_id", engine.index.defaults.project],
  ] as const)
    if (k in props && input[k] === undefined) input[k] = v;
  const r = await engine.call(op, input, { actor: { kind: "sk", env: engine.index.defaults.env } });
  return r.ok
    ? { ok: true, data: r.output }
    : {
        ok: false,
        error: { code: r.error.code, message: r.error.title, details: r.error.details },
      };
}
