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
import { hash, isObj, newAnonymousId, timeoutSignal, tm, traceHeaders } from "./util.ts";

export type { FlagPayload } from "@ket/flags-core";

export interface ServerFlagsOptions {
  /** How long `ready()` waits for the first rules payload; default 2000 ms. */
  initTimeoutMs?: number;
  /** How long a server-locality flag's remote value is reused per context; default 30,000 ms. */
  serverFlagTtlMs?: number;
  /** A §4.3 payload (`ket flags export`) to evaluate offline: no download, no stream. */
  rules?: FlagPayload;
  /**
   * Keep the rules current with `GET /f/v1/stream` (default true on Node, false on edge). Without a
   * stream the rules are revalidated in the background on the first read after `swrMs` (05 §6.5).
   */
  stream?: boolean;
  /** Without a stream: how long the rules are served before a background refetch; default 30,000 ms. */
  swrMs?: number;
  /**
   * Without a stream: a shared cache for the rules payload across isolates (a Workers KV namespace
   * fits as is). Read at init and before each refetch; written when the rules change.
   */
  cache?: RulesCache;
}

/** A key-value store for the rules payload: Workers KV, or any wrapper of the same two methods. */
export interface RulesCache {
  get(key: string): Promise<string | null> | string | null;
  put(key: string, value: string, o?: { expirationTtl?: number }): Promise<unknown> | unknown;
}

/** The typed check a read applies (R-14); none means any value. */
export type FlagKind = "boolean" | "string" | "number" | "integer" | "enum" | "json";
type Typed = FlagKind;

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
    kind?: FlagKind,
  ): EvaluationDetails<T>;
  /** As `evaluate`, but waits up to 50 ms for a server-locality flag (`REMOTE_TIMEOUT` past it). */
  evaluateAsync<T extends FlagValue>(
    ctx: EvalContext,
    key: string,
    defaultValue: T,
    kind?: FlagKind,
  ): Promise<EvaluationDetails<T>>;
  /** A flag's declared type, enum members and locality, from the rules; undefined when unknown. */
  info(key: string): { type: string; enum?: string[]; locality: string } | undefined;
  /**
   * Called with the keys whose rules changed after each rules update (a `put`, `patch` or refetch);
   * the first rules and a change to shared tables (sets, segments, regexes) list every flag.
   * Returns an unsubscribe.
   */
  onChange(cb: (keys: string[]) => void): () => void;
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
  /** Headers of the current request scope (`ket-edge-ray`). */
  headers?: () => Record<string, string>;
  capture(
    name: string,
    ids: { userId?: string; anonymousId?: string; timestamp?: number },
    props: Props,
  ): void;
  log(...a: unknown[]): void;
  /** Every read that served a value (for `$active_flags`). */
  onRead?(key: string, variant: string | undefined): void;
  /** The current request's `waitUntil`, so background refetches outlive the response (edge). */
  waitUntil?(): ((p: Promise<unknown>) => void) | undefined;
  /**
   * Start fetching on first use (`ready()`, a read, `bootstrap`), not at construction: Workers forbid
   * fetch, timers and random values in global scope, where `init()` usually runs (edge).
   */
  lazy?: boolean;
}

const MINUTE = 60_000;
const HOUR = 3_600_000;
const EXPOSED_MAX = 50_000;
const CONTEXTS_MAX = 10_000;
const REMOTE_BUDGET = 50;
const REMOTE_BACKOFF_CAP = 60_000;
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
  ["track", "track"],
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
  let proc: string | undefined; // the summary event's id: it is about this process, not a user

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
  // after a failed evaluate, no new one until this time (all contexts): a down Ket is not hammered
  let failures = 0;
  let downUntil = 0;

  const invalidate = (keys?: Iterable<string>) => {
    gen++; // results in flight were computed from the old rules
    if (!keys) cache.clear();
    else for (const m of cache.values()) for (const k of keys) m.delete(k);
  };

  const evaluateRemote = async (ctx: EvalContext, keys?: string[], clientOnly = false) => {
    const res = await fetch(`${d.host}/f/v1/evaluate`, {
      method: "POST",
      headers: { ...auth, "content-type": "application/json", ...traceHeaders(), ...d.headers?.() },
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
      failures = 0;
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
      // 1 s, 2 s, 4 s … capped at 60 s, with jitter
      downUntil =
        Date.now() +
        Math.min(REMOTE_BACKOFF_CAP, 1000 * 2 ** failures++) * (0.5 + Math.random() / 2);
      return false;
    }
  };

  /** Fetches `key` for this context; keys asked for in the same tick share one request. */
  const remote = (ck: string, ctx: EvalContext, key: string): Promise<boolean> => {
    const id = ck + SEP + key;
    let p = inflight.get(id);
    if (p) return p;
    if (Date.now() < downUntil) return Promise.resolve(false);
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
  const listeners = new Set<(keys: string[]) => void>();
  const install = (p: FlagPayload): boolean => {
    const was = loaded;
    try {
      loaded = loadFlags(p);
    } catch (e) {
      d.log("flag rules rejected", e);
      return false;
    }
    const old = defs;
    const oldTables = listeners.size ? JSON.stringify(tables) : "";
    defs = new Map(p.flags.map((f) => [f.key, f]));
    tables = { sets: p.sets ?? {}, regex: p.regex ?? {}, segments: p.segments ?? {} };
    if (typeof p.version === "number") version = p.version;
    settle();
    if (listeners.size) {
      // the first rules list every flag
      const all = [...new Set([...old.keys(), ...defs.keys()])];
      const keys =
        !was || oldTables !== JSON.stringify(tables)
          ? all
          : all.filter((k) => JSON.stringify(old.get(k)) !== JSON.stringify(defs.get(k)));
      if (keys.length)
        for (const cb of listeners)
          try {
            cb(keys);
          } catch (e) {
            d.log("flags.onChange listener threw", e);
          }
    }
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

  // --- stale-while-revalidate without a stream (05 §6.5), with an optional shared cache ---
  const swr = !!o && o.stream === false && !o.rules;
  const swrMs = (o || undefined)?.swrMs ?? 30_000;
  const rc = (o || undefined)?.cache;
  const cacheKey = `ket:flags:rules:${hash(d.key)}`;
  let fetchedAt = 0;
  let revalidating: Promise<unknown> | null = null;

  type Cached = { at: number; etag: string | null; payload: unknown };
  const readCache = async (): Promise<Cached | null> => {
    try {
      const v = rc ? await rc.get(cacheKey) : null;
      const j = v ? JSON.parse(v) : null;
      return isObj(j) && typeof j.at === "number" && isObj(j.payload) ? (j as Cached) : null;
    } catch (e) {
      d.log("rules cache read failed", e);
      return null;
    }
  };
  const writeCache = (payload: unknown) => {
    if (!rc) return;
    const p = Promise.resolve()
      .then(() =>
        rc.put(cacheKey, JSON.stringify({ at: fetchedAt, etag, payload }), {
          expirationTtl: 86_400,
        }),
      )
      .catch((e) => d.log("rules cache write failed", e));
    d.waitUntil?.()?.(p);
  };

  /** Newer rules from the shared cache when another isolate refetched them, else from Ket. */
  const revalidate = () => {
    revalidating ??= (async () => {
      const c = await readCache();
      if (c && c.at > fetchedAt && Date.now() - c.at < swrMs) {
        if ((c.payload as { version?: unknown }).version !== version) put(c.payload);
        etag = c.etag;
        fetchedAt = c.at;
        return;
      }
      await fetchRules();
      fetchedAt = Date.now();
    })().finally(() => {
      revalidating = null;
    });
    d.waitUntil?.()?.(revalidating);
    return revalidating;
  };
  const stale = () => {
    // also before the first rules: a failed first fetch is retried, at most once per swrMs
    if (swr && !closed && Date.now() - fetchedAt >= swrMs) void revalidate();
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
      const j = await res.json();
      const ok = put(j);
      if (ok) {
        etag = res.headers.get("etag");
        if (swr) {
          fetchedAt = Date.now();
          writeCache(j);
        }
      }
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

  let started = false;
  const start = () => {
    if (started || closed || o === false || o?.rules) return;
    started = true;
    tm(settle, o?.initTimeoutMs ?? 2000);
    if (swr)
      void (async () => {
        const c = await readCache();
        if (c && put(c.payload)) {
          etag = c.etag;
          fetchedAt = c.at;
        }
        if (Date.now() - fetchedAt >= swrMs) await revalidate();
      })();
    else void fetchRules().then(stream);
  };
  if (o === false) settle();
  else if (o?.rules) {
    if (!install(o.rules)) settle();
  } else if (!d.lazy) start();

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
    proc ??= newAnonymousId();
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
    start();
    stale();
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
      if (x.r.reason !== "ERROR") d.onRead?.(x.r.key, x.r.variant);
    }
    return pub<T>(x.r);
  };

  const read = <T>(ctx: EvalContext, key: string, def: T, type?: Typed): EvaluationDetails<T> =>
    finish<T>(ctx, resolve(ctx, key, def, type));

  const entry = (r: Result, en?: string[]) => {
    const out: Record<string, unknown> = { key: r.key, value: r.value ?? null, reason: r.reason };
    for (const k of BOOT) if (r[k] != null) out[k] = r[k];
    if (en) out.enum = en;
    if (r.track === false) out.track = false; // the browser logs no exposure for it
    return out as unknown as KetBootstrap["flags"][string];
  };

  const bootstrap = async (
    ctx: EvalContext,
    opts?: { keys?: string[]; clientOnly?: boolean },
  ): Promise<KetBootstrap> => {
    start();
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
      headers: { ...auth, "content-type": "application/json", ...traceHeaders(), ...d.headers?.() },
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
    ready: () => {
      start();
      return readyP;
    },
    evaluate: (ctx, key, def, kind) => read(ctx, key, def, kind),
    async evaluateAsync<T extends FlagValue>(
      ctx: EvalContext,
      key: string,
      def: T,
      kind?: FlagKind,
    ) {
      if (!loaded) await api.ready();
      let x = resolve(ctx, key, def, kind);
      if (x.r.errorCode === "NEEDS_REMOTE" && loaded) {
        const ck = JSON.stringify(ctx);
        const ok = await Promise.race([
          remote(ck, ctx, key),
          new Promise<null>((r) => tm(() => r(null), REMOTE_BUDGET)),
        ]);
        x = resolve(ctx, key, def, kind);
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
    info(key) {
      const f = defs.get(key);
      return f && { type: f.type, ...(f.enum ? { enum: [...f.enum] } : {}), locality: f.locality };
    },
    onChange(cb) {
      listeners.add(cb);
      return () => void listeners.delete(cb);
    },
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
