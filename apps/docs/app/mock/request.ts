// An Op's flat input as the HTTP request a client sends (as `@ket/api` and `KetWeb.OpsRouter` split it): path
// params into the path, the rest as the query for GET/DELETE (arrays and objects as JSON text) or as the JSON body.
import type { MockOp, Obj } from "./types.ts";

export interface HttpRequest {
  method: string;
  /** path and query */
  url: string;
  body: Obj | null;
}

const NO_BODY = new Set(["GET", "DELETE", "HEAD"]);

export function queryValue(v: unknown): string {
  return typeof v === "string" ? v : JSON.stringify(v);
}

export function toRequest(op: Pick<MockOp, "method" | "path">, input: Obj): HttpRequest {
  const rest: Obj = { ...input };
  const path = op.path.replace(/\{(\w+)\}/g, (_, k: string) => {
    const v = rest[k];
    delete rest[k];
    return v === undefined || v === "" ? `{${k}}` : encodeURIComponent(String(v));
  });
  if (!NO_BODY.has(op.method)) return { method: op.method, url: path, body: rest };
  const q = new URLSearchParams();
  for (const [k, v] of Object.entries(rest))
    if (v !== undefined && v !== null) q.set(k, queryValue(v));
  const qs = q.toString();
  return { method: op.method, url: qs ? `${path}?${qs}` : path, body: null };
}
