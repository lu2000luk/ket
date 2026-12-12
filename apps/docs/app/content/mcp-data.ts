// The data the site's MCP answers `ops_describe` from (30 §10.1), built at step 2 from the reference data: every MCP
// tool as `ops.describe` describes it on an instance (`Ket.Ops.Meta.Describe`), keyed by tool name.
import type { RefData } from "./reference.ts";

export interface OpDescribe {
  name: string;
  op: string;
  title: string;
  description: string;
  input_schema: unknown;
  output_schema: unknown;
  examples: { input: unknown; note?: string }[];
  risk: string;
  confirm: string;
  permission: string;
  toolset: string;
}

type Obj = Record<string, unknown>;
const obj = (v: unknown): Obj =>
  typeof v === "object" && v && !Array.isArray(v) ? (v as Obj) : {};
const str = (v: unknown) => (typeof v === "string" ? v : "");

export function opsDescribe(ref: Pick<RefData, "tools" | "ops">): Record<string, OpDescribe> {
  const out: Record<string, OpDescribe> = {};
  for (const [name, t] of ref.tools) {
    const meta = obj(t._meta);
    const opName = str(meta["io.ket/op"]);
    const op = ref.ops.get(opName)?.op ?? {};
    const examples = Array.isArray(op["x-ket-examples"]) ? op["x-ket-examples"] : [];
    out[name] = {
      name,
      op: opName,
      title: str(t.title),
      description: str(t.description),
      input_schema: t.inputSchema ?? null,
      output_schema: t.outputSchema ?? null,
      examples: examples.map((e) => {
        const x = obj(e);
        return x.note ? { input: x.input ?? {}, note: str(x.note) } : { input: x.input ?? {} };
      }),
      risk: str(meta["io.ket/risk"]),
      confirm: str(op["x-ket-confirm"]) || "never",
      permission: str(meta["io.ket/permission"]),
      toolset: str(meta["io.ket/toolset"]),
    };
  }
  return out;
}
