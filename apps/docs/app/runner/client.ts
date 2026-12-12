// The page side of the runner (30 §8.6): a fresh worker per run, stopped after 2 s; ops the emulator does not know
// are answered by the docs mock (the same store the REST panels use).
import { mock } from "../mock/client.ts";
import type { Run, RunInput } from "./core.ts";
import type { FromWorker, ToWorker } from "./worker.ts";

export const RUN_LIMIT_MS = 2000;

export type RunOutcome = { run: Run } | { stopped: true; ms: number };

export function run(input: RunInput): Promise<RunOutcome> {
  const w = new Worker(new URL("./worker.ts", import.meta.url), {
    type: "module",
    name: "ket-docs-runner",
  });
  const t0 = performance.now();
  return new Promise((resolve) => {
    const stop = setTimeout(() => {
      w.terminate();
      resolve({ stopped: true, ms: Math.round(performance.now() - t0) });
    }, RUN_LIMIT_MS);
    const post = (m: ToWorker) => w.postMessage(m);
    w.onmessage = async (e: MessageEvent<FromWorker>) => {
      const m = e.data;
      if (m.type === "op") {
        const res = await mock.op(m.op, m.args).catch(() => null);
        post({ type: "op", id: m.id, res });
        return;
      }
      clearTimeout(stop);
      w.terminate();
      resolve({ run: m.run as Run });
    };
    w.onerror = (e) => {
      clearTimeout(stop);
      w.terminate();
      resolve({
        run: {
          status: "error",
          hooks: [],
          hook: null,
          result: null,
          error: { name: "Error", message: e.message || "the runner failed to start" },
          effects: [],
          logs: [],
          spans: [],
          ops: [],
          fetches: [],
          triggered: [],
          kv: {},
          late: [],
          ms: 0,
        },
      });
    };
    post({ type: "run", input });
  });
}
