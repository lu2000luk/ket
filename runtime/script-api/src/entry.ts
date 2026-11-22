// The entrypoint every script bundle exports as default (03 §4.4): ping, manifest and invoke.
import { WorkerEntrypoint } from "cloudflare:workers";
import { buildCtx, type Call, toResult } from "./api.ts";
import {
  type BridgeEnv,
  declaredCapabilities,
  errMsg,
  errName,
  Inv,
  isBackground,
  KetError,
  registry,
  runIn,
  schedules,
} from "./core.ts";

const API_VERSION = "2026-11";
const BACKGROUND_MS = 5_000; // how long floating promises of a sync hook may keep running
/** A scratch bundle (03 §22) puts its default export here; the server invokes it as entrypoint `scratch`. */
export const SCRATCH = Symbol.for("ket.scratch");
type Scratch = () => unknown;

export default class KetEntrypoint extends WorkerEntrypoint<{ KET: BridgeEnv }> {
  ping(): string {
    return "pong";
  }

  manifest() {
    return {
      apiVersion: API_VERSION,
      hooks: [...registry].map(([id, s]) => ({ id, options: s.options })),
      capabilities: declaredCapabilities,
      schedules: [...schedules],
    };
  }

  invoke(call: Call) {
    const inv = new Inv(this.env.KET, call.inv, call.deadline, call.requestId);
    return runIn(inv, async () => {
      let result: unknown = null;
      let error: Record<string, unknown> | undefined;
      try {
        if (call.hook === "scratch") {
          // run once, then wait for every floating call and live log flush, so `done` follows the last event
          const fn = (globalThis as Record<symbol, Scratch | undefined>)[SCRATCH];
          if (!fn) throw new KetError("not_found", "this bundle is not a scratch run");
          const s = (call.ctx?.scratch ?? {}) as { context?: unknown; args?: unknown };
          inv.hook = "scratch";
          inv.timezone =
            ((call.ctx?.project as { timezone?: string } | undefined)?.timezone as string) ?? "UTC";
          inv.scratch = {
            context: (s.context ?? null) as { kind: string; id: string } | null,
            args: s.args ?? null,
          };
          inv.streamLogs();
          try {
            result = await toResult(await fn(), call.hook);
          } finally {
            await inv.settle(call.deadline);
          }
        } else {
          const slot = registry.get(call.hook);
          if (!slot) throw new KetError("not_found", `no handler registered for ${call.hook}`);
          const ctx = await buildCtx(inv, call);
          result = await toResult(await slot.handler(ctx), call.hook);
          // .background and durable hooks answer only when their bridge work is done
          if (isBackground(call.hook)) await inv.settle(call.deadline);
        }
      } catch (e) {
        error = {
          name: errName(e),
          message: errMsg(e),
          stack: e instanceof Error ? e.stack : undefined,
        };
        if (e instanceof KetError) error.code = e.code;
      }
      const out = {
        ...(error ? { error } : { result }),
        effects: error ? [] : inv.effects,
        logs: inv.logs,
        cpu_ms: null,
        bridge: { calls: inv.calls, us: inv.us },
        spans: [...inv.spans],
        pending: inv.pending.size,
      };
      if (inv.pending.size > 0) {
        const sent = inv.logs.length;
        const sentSpans = inv.spans.length;
        // late work still runs; its logs and failures arrive via invocation.complete
        this.ctx.waitUntil(
          inv.settle(Date.now() + BACKGROUND_MS).then(() =>
            this.env.KET.call(inv.id, { rid: inv.rid }, "invocation.complete", {
              logs: inv.logs.slice(sent),
              errors: inv.errors,
              spans: inv.spans.slice(sentSpans),
              bridge: { calls: inv.calls, us: inv.us },
            }).then(
              () => {},
              () => {},
            ),
          ),
        );
      }
      return out;
    });
  }
}
