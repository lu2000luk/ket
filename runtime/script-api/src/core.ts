// Shim core: errors, the per-invocation state with bridge auto-batching (03 §4.4, §5), and the hook registry.
import { AsyncLocalStorage } from "node:async_hooks";

export type Json = null | boolean | number | string | Json[] | { [k: string]: Json };
export type Res = { ok: true; data: unknown } | { ok: false; error: WireError };
export interface WireError {
  code: string;
  message?: string;
  details?: Record<string, unknown>;
}
/** What the host `Bridge` entrypoint (loopback `env.KET`) offers; `meta.deadline` is absolute epoch ms. */
export interface BridgeEnv {
  call(inv: string, meta: Meta, op: string, args: unknown): Promise<Res>;
  batch(
    inv: string,
    meta: Meta,
    ops: { op: string; args: unknown }[],
  ): Promise<{ results: Res[] } | Res>;
}
export interface Meta {
  deadline?: number;
  rid?: string;
}
export interface Effect {
  t: string;
  [k: string]: unknown;
}
export interface LogLine {
  ts: number;
  lvl: string;
  msg: string;
  attrs?: unknown;
}

/** One bridge call as the shim saw it (03 §14.2 traces): offsets from the invocation start, in µs. A script's own
 * `utils.trace` span (13 §23) has `kind: "user"`, its name in `op`, and optional attributes and events. */
export interface Span {
  op: string;
  start_offset_us: number;
  dur_us: number;
  status: string;
  kind?: "user";
  attrs?: TraceAttrs;
  events?: { name: string; offset_us: number; attrs?: TraceAttrs }[];
}
export type TraceAttrs = Record<string, string | number | boolean>;

export const MAX_BATCH = 32;
const MAX_SPANS = 256;
const MAX_EFFECTS = 100;
const MAX_LOG_LINES = 256;
const MAX_LOG_BYTES = 64 * 1024;
const MAX_ERRORS = 32;
const MAX_SPAN_EVENTS = 16;
const utf8 = new TextEncoder();

export class KetError extends Error {
  code: string;
  details?: Record<string, unknown>;
  constructor(code: string, message?: string, details?: Record<string, unknown>) {
    super(message ?? code);
    this.name = "KetError";
    this.code = code;
    this.details = details;
  }
}

interface Queued {
  op: string;
  args: unknown;
  res: (v: unknown) => void;
  rej: (e: unknown) => void;
}

/** One invocation: its bridge queue, floating promises, effects and logs. Created by the entrypoint, found by globals via `cur()`. */
export class Inv {
  env: BridgeEnv;
  id: string;
  deadline: number;
  rid?: string;
  idempotencyKey: string;
  hook = "";
  timezone = "UTC";
  /** smartDecide's default input on AI request hooks: ctx.request.lastUserMessage (04 §7.5 step 1). */
  decideInput?: string;
  seq = 0;
  fetchSeq = 0;
  calls = 0;
  us = 0;
  effects: Effect[] = [];
  logs: LogLine[] = [];
  errors: { name: string; message: string }[] = [];
  spans: Span[] = [];
  private t0 = performance.now();
  pending = new Set<Promise<unknown>>();
  private queue: Queued[] = [];
  private logBytes = 0;
  private logsFull = false;
  /** A scratch run (03 §22): its context and args; its log lines are also streamed live (`log.flush`). */
  scratch?: { context: { kind: string; id: string } | null; args: unknown };
  private live: LogLine[] | null = null;

  constructor(env: BridgeEnv, id: string, deadline: number, rid?: string) {
    this.env = env;
    this.id = id;
    this.deadline = deadline;
    this.rid = rid;
    this.idempotencyKey = id;
  }

  /** `utils.trace` spans still running, innermost last: `event` goes to the last one. */
  private openSpans: Span[] = [];

  /** Times `fn` as a script span of this invocation (13 §23); its status is `error` when `fn` throws. */
  async userSpan<T>(name: string, fn: () => T | Promise<T>, attrs?: TraceAttrs): Promise<T> {
    const t0 = performance.now();
    const s: Span = {
      op: name,
      kind: "user",
      start_offset_us: Math.round((t0 - this.t0) * 1000),
      dur_us: 0,
      status: "ok",
      ...(attrs ? { attrs } : {}),
    };
    if (this.spans.length < MAX_SPANS) this.spans.push(s);
    this.openSpans.push(s);
    try {
      return await fn();
    } catch (e) {
      s.status = "error";
      throw e;
    } finally {
      s.dur_us = Math.round((performance.now() - t0) * 1000);
      this.openSpans.splice(this.openSpans.lastIndexOf(s), 1);
    }
  }

  /** An event on the innermost open script span; without one, a zero-length span of its own. */
  userEvent(name: string, attrs?: TraceAttrs): void {
    const at = Math.round((performance.now() - this.t0) * 1000);
    const s = this.openSpans[this.openSpans.length - 1];
    if (s) {
      s.events ??= [];
      if (s.events.length < MAX_SPAN_EVENTS)
        s.events.push({ name, offset_us: at - s.start_offset_us, ...(attrs ? { attrs } : {}) });
    } else if (this.spans.length < MAX_SPANS) {
      this.spans.push({
        op: name,
        kind: "user",
        start_offset_us: at,
        dur_us: 0,
        status: "ok",
        ...(attrs ? { attrs } : {}),
      });
    }
  }

  /** Queue one bridge op. Ops queued in the same microtask turn go out as one `batch` call (DataLoader pattern). */
  call<T = unknown>(op: string, args: unknown): Promise<T> {
    const p = new Promise<T>((res, rej) => {
      this.queue.push({ op, args, res: res as (v: unknown) => void, rej });
      if (this.queue.length === 1) queueMicrotask(() => this.flush());
    });
    this.track(p);
    return p;
  }

  /** Floating promises still run after the handler returns; failures become late errors (an awaited failure is reported too). */
  track(p: Promise<unknown>): void {
    const t: Promise<void> = p
      .then(
        () => {},
        (e: unknown) => {
          if (this.errors.length < MAX_ERRORS)
            this.errors.push({ name: errName(e), message: errMsg(e) });
        },
      )
      .then(() => {
        this.pending.delete(t);
      });
    this.pending.add(t);
  }

  /** Waits for floating promises (also ones started meanwhile) until `until` (epoch ms). */
  async settle(until: number): Promise<void> {
    while (this.pending.size > 0 && Date.now() < until) {
      let timer: ReturnType<typeof setTimeout> | undefined;
      const stop = new Promise((r) => {
        timer = setTimeout(r, until - Date.now());
      });
      await Promise.race([Promise.allSettled([...this.pending]), stop]);
      clearTimeout(timer);
    }
  }

  effect(e: Effect): void {
    if (this.effects.length >= MAX_EFFECTS) {
      throw new KetError("invalid_input", `more than ${MAX_EFFECTS} effects in one invocation`);
    }
    this.effects.push(e);
  }

  log(lvl: string, msg: string, attrs?: unknown): void {
    if (this.logsFull) return;
    const line: LogLine = {
      ts: Date.now(),
      lvl,
      msg: String(msg).slice(0, MAX_LOG_BYTES),
      ...(attrs === undefined ? {} : { attrs }),
    };
    let json: string;
    try {
      json = JSON.stringify(line);
    } catch {
      // circular or BigInt attrs must not fail the handler
      line.attrs = String(attrs);
      json = JSON.stringify(line);
    }
    this.logBytes += utf8.encode(json).length;
    // the last slot is kept for the truncation marker
    if (this.logs.length >= MAX_LOG_LINES - 1 || this.logBytes > MAX_LOG_BYTES) {
      this.logsFull = true;
      this.logs.push({ ts: line.ts, lvl: "warn", msg: "[logs truncated]" });
    } else {
      this.logs.push(line);
    }
    this.stream(this.logs[this.logs.length - 1]);
  }

  /** From now on every log line also goes out as it happens: one `log.flush` per microtask turn (03 §22). */
  streamLogs(): void {
    this.live = [];
  }

  private stream(line: LogLine): void {
    if (!this.live) return;
    this.live.push(line);
    if (this.live.length > 1) return;
    queueMicrotask(() => {
      const lines = this.live ?? [];
      this.live = [];
      // tracked, so the invocation settles only once its lines are out (the response then carries no new ones)
      this.track(
        this.env.call(this.id, { deadline: this.deadline, rid: this.rid }, "log.flush", { lines }),
      );
    });
  }

  /** `<key>:<hook>:<seq>`: a hook and its `.background` twin share the invocation key but never a write key. */
  nextIdem(): string {
    return `${this.idempotencyKey}:${this.hook}:${++this.seq}`;
  }

  /** The n of a fetch's `Idempotency-Key: <key>:<n>`, taken in program order so concurrent fetches keep it on retry. */
  nextFetchSeq(): number {
    return ++this.fetchSeq;
  }

  /** Chunks go out one after another so ops queued in one turn apply in order. */
  private flush(): void {
    const q = this.queue;
    this.queue = [];
    void (async () => {
      for (let i = 0; i < q.length; i += MAX_BATCH) await this.send(q.slice(i, i + MAX_BATCH));
    })();
  }

  private async send(items: Queued[]): Promise<void> {
    const t0 = performance.now();
    const meta: Meta = { deadline: this.deadline, rid: this.rid };
    this.calls += items.length;
    let rs: Res[];
    try {
      if (items.length === 1) {
        rs = [await this.env.call(this.id, meta, items[0].op, items[0].args)];
      } else {
        const r = await this.env.batch(
          this.id,
          meta,
          items.map(({ op, args }) => ({ op, args })),
        );
        // a failed batch as a whole (invocation ended, host down) fails every op in it
        rs = "results" in r ? r.results : items.map(() => r);
      }
    } catch (e) {
      rs = items.map(() => ({ ok: false, error: { code: "unavailable", message: errMsg(e) } }));
    }
    const t1 = performance.now();
    this.us += Math.round((t1 - t0) * 1000);
    items.forEach((it, i) => {
      const r = rs[i];
      if (this.spans.length < MAX_SPANS)
        this.spans.push({
          op: it.op,
          start_offset_us: Math.round((t0 - this.t0) * 1000),
          dur_us: Math.round((t1 - t0) * 1000),
          status: r?.ok ? "ok" : (r?.error?.code ?? "unavailable"),
        });
      if (r?.ok) it.res(r.data);
      else
        it.rej(new KetError(r?.error?.code ?? "unavailable", r?.error?.message, r?.error?.details));
    });
  }
}

export function errName(e: unknown): string {
  return e instanceof Error ? e.name : "Error";
}
export function errMsg(e: unknown): string {
  return e instanceof Error ? e.message : String(e);
}

const als = new AsyncLocalStorage<Inv>();
export const runIn = <T>(inv: Inv, f: () => T): T => als.run(inv, f);
/** The invocation the running code belongs to, if any (console capture). */
export const curOrNull = (): Inv | undefined => als.getStore();
/** The invocation the running code belongs to; module scope (manifest extraction) and stray timers have none. */
export function cur(): Inv {
  const inv = als.getStore();
  if (!inv)
    throw new KetError("forbidden_capability", "no invocation in progress", {
      reason: "invocation_ended",
    });
  return inv;
}

// ───────── hook registry ─────────
export interface HookOpts {
  [k: string]: unknown;
}
export interface Slot {
  handler: (ctx: unknown) => unknown;
  options: HookOpts;
}
export const registry = new Map<string, Slot>();
export const schedules: { name: string; cron: string; tz?: string }[] = [];
export let declaredCapabilities: unknown = {};
export const setCapabilities = (c: unknown): void => {
  // capabilities("all") is stored as {all: true} (R-26)
  declaredCapabilities = c === "all" ? { all: true } : c;
};
export const resetRegistry = (): void => {
  registry.clear();
  schedules.length = 0;
  declaredCapabilities = {};
};

/** `<family>[.background][:<key>]`: the suffix goes before the first colon. */
export const backgroundId = (id: string): string => id.replace(/^[^:]*/, "$&.background");
export const isBackground = (id: string): boolean => /^[^:]*\.background(:|$)/.test(id);

export function hook(options: HookOpts, handler: Slot["handler"]) {
  return { __ketHook: true as const, handler, options };
}

export function register(id: string, h: unknown): void {
  if (h === undefined) {
    registry.delete(id);
  } else if (typeof h === "function") {
    registry.set(id, { handler: h as Slot["handler"], options: {} });
  } else if (h && typeof h === "object" && (h as { __ketHook?: boolean }).__ketHook) {
    const d = h as unknown as Slot;
    registry.set(id, { handler: d.handler, options: d.options });
  } else {
    throw new TypeError(`hook ${id}: expected a function or hook(...)`);
  }
}

/** Merges `extra` into the options of the registered hook `id` (a definition argument the manifest carries). */
export function addOptions(id: string, extra: HookOpts): void {
  const s = registry.get(id);
  if (s) s.options = { ...s.options, ...extra };
}

/** Reading a hook property gives its slot; assigning `.background` registers the async variant. */
export function slot(id: string): object {
  const s = {};
  Object.defineProperty(s, "background", {
    enumerable: true,
    get: () => undefined,
    set: (h: unknown) => {
      // sync-only families (03 §6.2): the call site needs the result
      if (/^(ai|messaging)\.provider\./.test(id) || id.startsWith("journeys.node:")) {
        throw new KetError("invalid_input", "no_background_variant", {
          reason: "no_background_variant",
        });
      }
      register(backgroundId(id), h);
    },
  });
  return s;
}

/** Adds accessor properties `prop -> hook id` to `target`. */
export function defs<T extends object>(target: T, ids: Record<string, string>): T {
  for (const [prop, id] of Object.entries(ids)) {
    Object.defineProperty(target, prop, {
      enumerable: true,
      configurable: true,
      get: () => slot(id),
      set: (h: unknown) => register(id, h),
    });
  }
  return target;
}
