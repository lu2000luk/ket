// The runner's Web Worker (30 §8.6): one run per worker, which the page terminates after 2 s. Ops the bridge emulator
// does not know go back to the page, which asks the docs mock (`mock/client.ts`). The worker has no way out: the
// network APIs are removed before the reader's code runs, and the shim's fetch is a mocked `net.fetch`.
import type { OpResult } from "../../../../packages/cli/src/local/emulator.ts";
import { type RunInput, runScript } from "./core.ts";

type Obj = Record<string, unknown>;

export type ToWorker =
  | { type: "run"; input: RunInput }
  | { type: "op"; id: number; res: OpResult | null };
export type FromWorker =
  | { type: "done"; run: unknown }
  | { type: "op"; id: number; op: string; args: Obj };

const scope = self as unknown as Record<string, unknown> & {
  onmessage: ((e: MessageEvent<ToWorker>) => void) | null;
  postMessage: (m: FromWorker) => void;
};
for (const k of ["XMLHttpRequest", "WebSocket", "EventSource", "WebTransport"]) delete scope[k];
scope.importScripts = () => {
  throw new Error("importScripts is not available in the runner");
};

let seq = 0;
const waiting = new Map<number, (r: OpResult | null) => void>();
const askPage = (op: string, args: Obj) =>
  new Promise<OpResult | null>((resolve) => {
    const id = ++seq;
    waiting.set(id, resolve);
    scope.postMessage({ type: "op", id, op, args });
  });

scope.onmessage = async (e) => {
  const m = e.data;
  if (m.type === "op") {
    waiting.get(m.id)?.(m.res);
    waiting.delete(m.id);
    return;
  }
  const run = await runScript(m.input, { op: askPage });
  // a structured-clone-safe copy (results may hold functions or class instances)
  scope.postMessage({ type: "done", run: JSON.parse(JSON.stringify(run)) });
};
