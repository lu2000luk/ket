// Local flag evaluation for the server client (05 §6.3–§6.5, §7.1): the §4.3 rules payload from
// `GET /f/v1/rules`, kept current by `GET /f/v1/stream` (`put` / `patch`), evaluated by @ket/flags-core.
// Server-locality flags go to `POST /f/v1/evaluate`. Web APIs only: the edge build uses it as is.
import {
  type EvaluationDetails as Core,
  evaluateAllFlags,
  evaluateFlag,
  type FlagDef,
  type FlagPayload,
  type LoadedFlags,
  loadFlags,
  typed,
} from "@ket/flags-core";
import type { Props } from "@ket/wire";
import { openStream } from "./flags-stream.ts";
import type { EvalContext, EvaluationDetails, FlagValue, KetBootstrap } from "./types.ts";
import { hash, isObj, newAnonymousId, timeoutSignal, tm } from "./util.ts";

export type { FlagPayload } from "@ket/flags-core";

export interface ServerFlagsOptions {
  /** How long `ready()` waits for the first rules payload; default 2000 ms. */
  initTimeoutMs?: number;
  /** How long a server-locality flag's remote value is reused per context; default 30,000 ms. */
  serverFlagTtlMs?: number;
  /** A §4.3 payload (`ket flags export`) to evaluate offline: no download, no stream. */
  rules?: FlagPayload;
}

type Typed = "boolean" | "string" | "number" | "integer" | "enum" | "json";

export interface KetServerFlags {
  /** Resolves on the first rules payload, or after `initTimeoutMs`. */
  ready(): Promise<void>;
  /**
   * Sync, local, logs an exposure. Before the first payload: the default, `ERROR` / `NOT_READY`. A
   * server-locality flag gives its cached remote value, else the default with `NEEDS_REMOTE` (and
   * fetches it for the next call).
   */
  evaluate<T extends FlagValue>(
    ctx: EvalContext,
    key: string,
    defaultValue: T,
  ): EvaluationDetails<T>;
  /** As `evaluate`, but waits up to 50 ms for a server-locality flag (`REMOTE_TIMEOUT` past it). */
  evaluateAsync<T extends FlagValue>(
    ctx: EvalContext,
    key: string,
    defaultValue: T,
  ): Promise<EvaluationDetails<T>>;
  /** Typed reads (R-14): a value of another type gives the default (`TYPE_MISMATCH`). */
  getBool(ctx: EvalContext, key: string, defaultValue: boolean): boolean;
  getString(ctx: EvalContext, key: string, defaultValue: string): string;
  getNumber(ctx: EvalContext, key: string, defaultValue: number): number;
  getInt(ctx: EvalContext, key: string, defaultValue: number): number;
  getEnum<T extends string>(ctx: EvalContext, key: string, defaultValue: T): T;
  getJson<T extends FlagValue>(ctx: EvalContext, key: string, defaultValue: T): T;
  /** Remote config (05 §9): a json flag's object (or array, like the default); anything else: the default. */
  getConfig<T extends object>(ctx: EvalContext, key: string, defaultValue: T): T;
  /**
   * Serves `user` the variant `variant` of `key` (05 §19; `POST /f/v1/overrides`, audited as this key).
   * Honoured while the flag allows user overrides in the env. `ttlMs`: expiry. Rejects on an error answer.
   */
  setUserOverride(
    user: { appId: string },
    key: string,
    variant: string,
    opts?: { ttlMs?: number },
  ): Promise<void>;
  /** Removes `user`'s override of `key`. */
  clearUserOverride(user: { appId: string }, key: string): Promise<void>;
  /**
   * The blob for the browser's `bootstrap` option (05 §6.5); logs no exposure (the browser does).
   * Only client-visible flags unless `clientOnly: false`.
   */
  bootstrap(
    ctx: EvalContext,
    opts?: { keys?: string[]; clientOnly?: boolean },
  ): Promise<KetBootstrap>;
  /** Stops the stream and polling and queues the last eval summary; `shutdown()` calls it. */
  close(): Promise<void>;
}

export interface FlagsDeps {
  host: string;
  key: string;
  timeoutMs: number;
  capture(
    name: string,
    ids: { userId?: string; anonymousId?: string; timestamp?: number },
    props: Props,
  ): void;
  log(...a: unknown[]): void;
}

const MINUTE = 60_000;
const HOUR = 3_600_000;
const EXPOSED_MAX = 50_000;
const CONTEXTS_MAX = 10_000;
const REMOTE_BUDGET = 50;
const POLL = 30_000;
const SEP = "\u0001";
// 05 §6.2 result fields → EvaluationDetails
const WIRE = [
  ["variant", "variant"],
  ["reasonDetail", "reasonDetail"],
  ["ruleId", "ruleId"],
  ["errorCode", "errorCode"],
  ["experimentId", "experimentId"],
  ["flagId", "id"],
  ["flagVersion", "fv"],
  ["enum", "enum"],
  ["enum", "members"],
] as const;
const BOOT = [
  "variant",
  "reasonDetail",
  "ruleId",
  "errorCode",
  "experimentId",
  "flagId",
  "flagVersion",
] as const;

type Result = Core & { enum?: string[] };

const fromWire = (key: string, f: Props): Result => {
  const r: Record<string, unknown> = {
    key,
    value: f.value ?? null,
    reason: typeof f.reason === "string" ? f.reason : "STATIC",
  };
  for (const [to, from] of WIRE) if (f[from] != null && r[to] === undefined) r[to] = f[from];
  return r as unknown as Result;
};

const pub = <T>(r: Result): EvaluationDetails<T> => {
  const { unit: _u, track: _t, enum: _e, ...o } = r;
  return o as EvaluationDetails<T>;
};

export function createServerFlags(o: ServerFlagsOptions | false | undefined, d: FlagsDeps) {
  const auth = { authorization: `Bearer ${d.key}` };
  const ttl = (o || undefined)?.serverFlagTtlMs ?? 30_000;
  const proc = newAnonymousId(); // the summary event's id: it is about this process, not a user

  let loaded: LoadedFlags | null = null;
  let defs = new Map<string, FlagDef>();
  let tables: Pick<FlagPayload, "sets" | "regex" | "segments"> = {};
  let version: number | undefined;
  let etag: string | null = null;
  let closed = false;
  let settle!: () => void;
  const readyP = new Promise<void>((r) => {
    settle = r;
  });

  // --- server-locality flags: context JSON → key → remote result ---
  const cache = new Map<string, Map<string, { r: Result; at: number }>>();
  const batches = new Map<string, { keys: Set<string>; p: Promise<boolean> }>();
  const inflight = new Map<string, Promise<boolean>>();
  let gen = 0;

  const invalidate = (keys?: Iterable<string>) => {
    gen++; // results in flight were computed from the old rules
    if (!keys) cache.clear();
    else for (const m of cache.values()) for (const k of keys) m.delete(k);
  };

  const evaluateRemote = async (ctx: EvalContext, keys?: string[], clientOnly = false) => {
    const res = await fetch(`${d.host}/f/v1/evaluate`, {
      method: "POST",
      headers: { ...auth, "content-type": "application/json" },
      body: JSON.stringify({
        context: ctx,
        ...(keys ? { keys } : {}),
        exposures: "none", // the SDK logs exposures itself, on read
        ...(clientOnly ? { client_only: true } : {}),
      }),
      signal: timeoutSignal(d.timeoutMs),
    });
    if (!res.ok) {
      await res.body?.cancel().catch(() => {});
      throw new Error(`flag evaluation answered ${res.status}`);
    }
    const j = (await res.json()) as { version?: unknown; flags?: unknown };
    return {
      version: typeof j.version === "number" ? j.version : 0,
      flags: isObj(j.flags) ? (j.flags as Record<string, unknown>) : {},
    };
  };

  const post = async (ck: string, ctx: EvalContext, keys: string[]): Promise<boolean> => {
    const g = gen;
    try {
      const { flags } = await evaluateRemote(ctx, keys);
      if (g !== gen) return true;
      let m = cache.get(ck);
      if (!m) {
        m = new Map();
        cache.set(ck, m);
        if (cache.size > CONTEXTS_MAX) cache.delete(cache.keys().next().value as string);
      }
      const at = Date.now();
      for (const [k, f] of Object.entries(flags)) if (isObj(f)) m.set(k, { r: fromWire(k, f), at });
      return true;
    } catch (e) {
      d.log("server flag evaluation failed", e);
      return false;
    }
  };

  /** Fetches `key` for this context; keys asked for in the same tick share one request. */
  const remote = (ck: string, ctx: EvalContext, key: string): Promise<boolean> => {
    const id = ck + SEP + key;
    let p = inflight.get(id);
    if (p) return p;
    let b = batches.get(ck);
    if (!b) {
      const nb = { keys: new Set<string>(), p: Promise.resolve(true) };
      nb.p = Promise.resolve().then(() => {
        batches.delete(ck);
        return post(ck, ctx, [...nb.keys]);
      });
      batches.set(ck, nb);
      b = nb;
    }
    b.keys.add(key);
    p = b.p;
    inflight.set(id, p);
    void p.then(() => inflight.delete(id));
    return p;
  };

  const cached = (ck: string, key: string) => {
    const e = cache.get(ck)?.get(key);
    return e && Date.now() - e.at < ttl ? e.r : undefined;
  };

  // --- rules ---
  const install = (p: FlagPayload): boolean => {
    try {
      loaded = loadFlags(p);
    } catch (e) {
      d.log("flag rules rejected", e);
      return false;
    }
    defs = new Map(p.flags.map((f) => [f.key, f]));
    tables = { sets: p.sets ?? {}, regex: p.regex ?? {}, segments: p.segments ?? {} };
    if (typeof p.version === "number") version = p.version;
    settle();
    return true;
  };

  /** A full payload (`/f/v1/rules`, or a stream `put`, also in the middle of a stream). */
  const put = (p: unknown): boolean => {
    if (!isObj(p) || !install(p as unknown as FlagPayload)) return false;
    invalidate();
    return true;
  };

  /** False when the patch does not apply to the local version: the caller refetches. */
  const patch = (p: Record<string, unknown>): boolean => {
    if (!loaded || p.base !== version) return false;
    const next = new Map(defs);
    const touched: string[] = [];
    for (const f of (p.upsert ?? []) as FlagDef[]) {
      next.set(f.key, f);
      touched.push(f.key);
    }
    for (const k of (p.delete ?? []) as string[]) {
      next.delete(k);
      touched.push(k);
    }
    const sets = { ...tables.sets, ...(p.sets as FlagPayload["sets"]) };
    for (const k of (p.setsDelete ?? []) as string[]) delete sets[k];
    const ok = install({
      v: 1,
      version: p.version as number,
      flags: [...next.values()],
      ...tables,
      sets,
    });
    if (ok) invalidate(touched);
    return ok;
  };

  const fetchRules = async (): Promise<boolean> => {
    try {
      const res = await fetch(`${d.host}/f/v1/rules`, {
        headers: { ...auth, ...(etag ? { "if-none-match": etag } : {}) },
        signal: timeoutSignal(d.timeoutMs),
      });
      if (res.status === 304) return true;
      if (!res.ok) {
        await res.body?.cancel().catch(() => {});
        d.log(`flag rules answered ${res.status}`);
        return false;
      }
      const ok = put(await res.json());
      if (ok) etag = res.headers.get("etag");
      return ok;
    } catch (e) {
      d.log("flag rules failed", e);
      return false;
    }
  };

  // --- stream, with polling as the fallback (05 §6.4) ---
  let stopStream: (() => void) | undefined;
  let sgen = 0;
  let polling = false;
  let pollT: ReturnType<typeof setTimeout> | undefined;
  let reopenT: ReturnType<typeof setTimeout> | undefined;

  const pollTick = async () => {
    pollT = undefined;
    await fetchRules();
    if (polling && !closed) pollT ??= tm(() => void pollTick(), POLL);
  };
  const poll = (on: boolean) => {
    polling = on;
    if (on) pollT ??= tm(() => void pollTick(), POLL);
    else {
      clearTimeout(pollT);
      pollT = undefined;
    }
  };

  const resync = async () => {
    sgen++;
    stopStream?.();
    stopStream = undefined;
    await fetchRules();
    if (!closed) stream();
  };

  const stream = () => {
    if (closed) return;
    const my = ++sgen;
    stopStream?.();
    stopStream = openStream({
      open: (signal) =>
        fetch(`${d.host}/f/v1/stream${version === undefined ? "" : `?since=${version}`}`, {
          headers: { ...auth, accept: "text/event-stream" },
          signal,
        }),
      data(ev, j) {
        if (my !== sgen) return;
        poll(false);
        if (ev === "put") put(j);
        else if (ev === "patch" && !patch(j as Record<string, unknown>)) void resync();
      },
      down(fails) {
        if (my !== sgen) return;
        if (fails >= 3) poll(true);
        // a server that does not stream (old, or shedding load with `retry: 60000`): try again in 60 s
        if (fails === Infinity) reopenT = tm(stream, 60_000);
      },
      log: d.log,
    });
  };

  if (o === false) settle();
  else if (o?.rules) {
    if (!install(o.rules)) settle();
  } else {
    tm(settle, o?.initTimeoutMs ?? 2000);
    void fetchRules().then(stream);
  }

  // --- exposures (§7.1) and eval counts (§6.3) ---
  const exposed = new Map<string, number>();
  let counts = new Map<string, number>();
  let sumT: ReturnType<typeof setTimeout> | undefined;
  let sumStart = 0;

  const summary = () => {
    clearTimeout(sumT);
    sumT = undefined;
    if (!counts.size) return;
    const evals = [...counts].map(([k, n]) => {
      const [flag_key, variant, source] = k.split(SEP);
      return { flag_key, variant, source, evals: n };
    });
    counts = new Map();
    // shortcut: one event, so past 256 KB (thousands of flag × variant pairs) the limits drop it; split it then
    d.capture(
      "$flag_eval_summary",
      { anonymousId: proc, timestamp: sumStart - (sumStart % MINUTE) },
      { $evals: evals },
    );
  };

  const count = (r: Result, src: string) => {
    if (r.errorCode === "FLAG_NOT_FOUND") return;
    if (!sumT) {
      sumStart = Date.now();
      sumT = tm(summary, MINUTE - (sumStart % MINUTE));
    }
    const k = r.key + SEP + (r.variant ?? "") + SEP + src;
    counts.set(k, (counts.get(k) ?? 0) + 1);
  };

  const expose = (ctx: EvalContext, r: Result, src: string) => {
    if (r.reason === "ERROR" || r.track === false) return;
    const appId = ctx.user?.appId || undefined;
    const anon = ctx.user?.anonymousId || undefined;
    const unit = r.unit ?? appId ?? anon;
    if (!unit || !(appId || anon)) return;
    const id = unit + SEP + r.key + SEP + (r.variant ?? "");
    const now = Date.now();
    if (now - (exposed.get(id) ?? -HOUR) < HOUR) return;
    // An LRU of 50k: Map order is insertion order, so re-insert and evict the oldest.
    exposed.delete(id);
    exposed.set(id, now);
    if (exposed.size > EXPOSED_MAX) exposed.delete(exposed.keys().next().value as string);
    d.capture(
      "$flag_exposure",
      { userId: appId, anonymousId: anon },
      {
        $flag: r.key,
        ...(r.flagId ? { $flag_id: r.flagId } : {}),
        ...(r.variant !== undefined ? { $variant: r.variant } : {}),
        $reason: r.reason,
        ...(r.ruleId ? { $rule_id: r.ruleId } : {}),
        ...(r.flagVersion !== undefined ? { $flag_version: r.flagVersion } : {}),
        ...(r.experimentId ? { $experiment_id: r.experimentId } : {}),
        $unit: unit,
        $eval_source: src,
      },
    );
  };

  // --- evaluation ---
  /** No side effects but fetching a missing server-locality flag. */
  const resolve = (ctx: EvalContext, key: string, def: unknown, type?: Typed) => {
    if (!loaded)
      return { r: { key, value: def, reason: "ERROR", errorCode: "NOT_READY" } as Result, src: "" };
    const opts = { default: def, type };
    const r: Result = evaluateFlag(loaded, key, ctx as Record<string, unknown>, opts);
    if (r.errorCode !== "NEEDS_REMOTE") return { r, src: "local" };
    const ck = JSON.stringify(ctx);
    const c = cached(ck, key);
    if (!c) {
      void remote(ck, ctx, key);
      return { r, src: "remote" };
    }
    const v = c.reason === "ERROR" ? { ...c, value: def } : c;
    return { r: typed(v, defs.get(key), opts) as Result, src: "remote" };
  };

  const finish = <T>(ctx: EvalContext, x: { r: Result; src: string }): EvaluationDetails<T> => {
    if (x.src) {
      count(x.r, x.src);
      expose(ctx, x.r, x.src);
    }
    return pub<T>(x.r);
  };

  const read = <T>(ctx: EvalContext, key: string, def: T, type?: Typed): EvaluationDetails<T> =>
    finish<T>(ctx, resolve(ctx, key, def, type));

  const entry = (r: Result, en?: string[]) => {
    const out: Record<string, unknown> = { key: r.key, value: r.value ?? null, reason: r.reason };
    for (const k of BOOT) if (r[k] != null) out[k] = r[k];
    if (en) out.enum = en;
    return out as unknown as KetBootstrap["flags"][string];
  };

  const bootstrap = async (
    ctx: EvalContext,
    opts?: { keys?: string[]; clientOnly?: boolean },
  ): Promise<KetBootstrap> => {
    const clientOnly = opts?.clientOnly !== false;
    const l = loaded;
    const flags: KetBootstrap["flags"] = {};
    let v = version ?? 0;
    // Local when the rules are in and, for the default client-only blob, say which flags a pk sees;
    // else the remote call (with `client_only`), so no server-only flag reaches page HTML.
    if (
      !l ||
      (clientOnly && ![...defs.values()].every((f) => typeof f.clientVisible === "boolean"))
    ) {
      const res = await evaluateRemote(ctx, opts?.keys, clientOnly);
      v = res.version;
      for (const [k, f] of Object.entries(res.flags))
        if (isObj(f)) {
          const r = fromWire(k, f);
          flags[k] = entry(r, r.enum ?? defs.get(k)?.enum);
        }
    } else {
      const c = ctx as Record<string, unknown>;
      const all: Record<string, Result> = opts?.keys
        ? Object.fromEntries(
            opts.keys.filter((k) => defs.has(k)).map((k) => [k, evaluateFlag(l, k, c)]),
          )
        : evaluateAllFlags(l, c);
      const ck = JSON.stringify(ctx);
      const need: string[] = [];
      for (const [k, r] of Object.entries(all)) {
        if (clientOnly && defs.get(k)?.clientVisible !== true) continue;
        if (r.errorCode === "NEEDS_REMOTE") need.push(k);
        else flags[k] = entry(r, defs.get(k)?.enum);
      }
      // server-locality flags: one request; a flag Ket did not answer is left out (the browser asks)
      await Promise.all(need.filter((k) => !cached(ck, k)).map((k) => remote(ck, ctx, k)));
      for (const k of need) {
        const r = cached(ck, k);
        if (r) flags[k] = entry(r, r.enum ?? defs.get(k)?.enum);
      }
    }
    const anon = ctx.user?.anonymousId;
    const uid = ctx.user?.appId;
    // The browser's identity key is "<anonymousId>|<appUserId>" (flags.ts), hashed the same way.
    return {
      version: v,
      contextHash: hash(`${anon ?? ""}|${uid ?? ""}`),
      ...(anon ? { anonymousId: anon } : {}),
      ...(uid ? { appUserId: uid } : {}),
      flags,
    };
  };

  const override = async (
    user: { appId: string },
    key: string,
    variant: string | null,
    ttlMs?: number,
  ) => {
    const res = await fetch(`${d.host}/f/v1/overrides`, {
      method: "POST",
      headers: { ...auth, "content-type": "application/json" },
      body: JSON.stringify({
        user: { appId: user.appId },
        key,
        variant,
        ...(ttlMs ? { ttlMs } : {}),
      }),
      signal: timeoutSignal(d.timeoutMs),
    });
    if (!res.ok) {
      const detail = await res.text().catch(() => "");
      throw new Error(
        `flag override answered ${res.status}${detail ? `: ${detail.slice(0, 200)}` : ""}`,
      );
    }
    await res.body?.cancel().catch(() => {});
    // the override makes this user's cached server-locality values stale
    invalidate([key]);
  };

  const api: KetServerFlags = {
    ready: () => readyP,
    evaluate: (ctx, key, def) => read(ctx, key, def),
    async evaluateAsync<T extends FlagValue>(ctx: EvalContext, key: string, def: T) {
      if (!loaded) await readyP;
      let x = resolve(ctx, key, def);
      if (x.r.errorCode === "NEEDS_REMOTE" && loaded) {
        const ck = JSON.stringify(ctx);
        const ok = await Promise.race([
          remote(ck, ctx, key),
          new Promise<null>((r) => tm(() => r(null), REMOTE_BUDGET)),
        ]);
        x = resolve(ctx, key, def);
        if (x.r.errorCode === "NEEDS_REMOTE" && ok !== true)
          x.r = { ...x.r, errorCode: ok === null ? "REMOTE_TIMEOUT" : "REMOTE_ERROR" };
      }
      return finish<T>(ctx, x);
    },
    getBool: (ctx, key, def) => read(ctx, key, def, "boolean").value,
    getString: (ctx, key, def) => read(ctx, key, def, "string").value,
    getNumber: (ctx, key, def) => read(ctx, key, def, "number").value,
    getInt: (ctx, key, def) => read(ctx, key, def, "integer").value,
    getEnum: (ctx, key, def) => read(ctx, key, def, "enum").value,
    getJson: (ctx, key, def) => read(ctx, key, def, "json").value,
    getConfig<T extends object>(ctx: EvalContext, key: string, def: T): T {
      const v = read(ctx, key, def as unknown as FlagValue, "json").value as unknown;
      return typeof v === "object" && v !== null && Array.isArray(v) === Array.isArray(def)
        ? (v as T)
        : def;
    },
    setUserOverride: (user, key, variant, o) => override(user, key, variant, o?.ttlMs),
    clearUserOverride: (user, key) => override(user, key, null),
    bootstrap,
    async close() {
      closed = true;
      sgen++;
      stopStream?.();
      poll(false);
      clearTimeout(reopenT);
      summary();
    },
  };
  return api;
}
