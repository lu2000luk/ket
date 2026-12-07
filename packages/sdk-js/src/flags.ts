import type { Props } from "@ket/wire";
import type { StreamData } from "./flags-stream.ts";
import type { EvaluationDetails, FlagValue, KetFlagsClient, KetOptions } from "./types.ts";
import { hash, isObj, storage, timeoutSignal, tm } from "./util.ts";

// `track: false` (Ket sends it for an untracked flag): no exposure is logged on read
type Details = EvaluationDetails<FlagValue> & { track?: false };
type Source = "bootstrap" | "cache" | "remote";
type Kind = "int" | "enum" | "config";

export interface FlagDeps {
  host: string;
  key: string;
  /** localStorage key of the value cache. */
  cacheKey: string;
  /** Read on every write: false while nothing may be stored (no consent, cookieless, memory). */
  mayCache(): boolean;
  identity(): { anon: string; uid: string | null };
  token(): string | undefined;
  appVersion?: string;
  bootstrap?: KetOptions["bootstrap"];
  /** Logs `$flag_exposure` through the event queue. */
  expose(props: Props): void;
  /** False while opted out: no exposure is logged or recorded in the dedupe LRU. */
  mayExpose(): boolean;
  /** True while flags are off (`flags.disableWhenOptedOut` and opted out): no requests, defaults. */
  disabled(): boolean;
  /** In-app messages (05 §11.6): true while the stream should also carry `message` events. */
  messages?(): boolean;
  /** A `message` event of the client stream. */
  message?(d: Record<string, unknown>): void;
  log(...a: unknown[]): void;
}

export interface FlagsInternal extends KetFlagsClient {
  /** Forgets every value and the cache (reset). */
  clear(): void;
  /** Removes the persisted cache only (opt-out). */
  dropCache(): void;
  /** A `cfg_version` seen on an ingest response; a change means the flags changed. */
  cfgVersion(v: unknown): void;
  /** The identity changed: reopen the stream (or re-evaluate) for the new context (05 §6.4). */
  reopen(): void;
  /** `$active_flags` for `$crash`: `{key: variant}` of the flags read, at most 50 (05 §7.1). */
  active(): Record<string, string>;
  destroy(): void;
}

const HOUR = 3_600_000;
const POLL_AFTER = 60_000;
const EXPOSED_MAX = 50_000;
const RETRY_MIN = 2_000;
const RETRY_MAX = 300_000;
const ACTIVE_MAX = 50;

const detailsShaped = (v: unknown): v is Details =>
  isObj(v) && "value" in v && typeof v.reason === "string";

/** One flag of an evaluate response or stream event (`fv`, `id`), a bootstrap or the cache (`flagVersion`, `flagId`). */
const parse = (key: string, f: Record<string, unknown>): Details => {
  const out: Record<string, unknown> = {
    key,
    value: f.value ?? null,
    reason: typeof f.reason === "string" ? f.reason : "STATIC",
  };
  for (const k of ["variant", "reasonDetail", "ruleId", "errorCode", "experimentId", "flagId"]) {
    const v = f[k] ?? (k === "flagId" ? f.id : undefined);
    if (typeof v === "string") out[k] = v;
  }
  const fv = f.fv ?? f.flagVersion;
  if (typeof fv === "number") out.flagVersion = fv;
  if (typeof f.policyModel === "number") out.policyModel = f.policyModel;
  if (f.track === false) out.track = false; // exposure tracking off for this flag
  return out as unknown as Details;
};

/** Remote evaluation, bootstrap hydration and a persisted cache (05 §6.2, §6.5, §19). */
export function createFlags(d: FlagDeps): FlagsInternal {
  const ls = storage("localStorage");
  const ctxKey = () => `${d.identity().anon}|${d.identity().uid ?? ""}`;
  let vals: Record<string, Details> = {};
  // R-14: the declared members of enum flags, when the payload carries them.
  const members = new Map<string, string[]>();
  const src = new Map<string, Source>();
  let overrides: Record<string, FlagValue> = {};
  const listeners = new Map<string, Set<(x: Details) => void>>();
  const exposed = new Map<string, number>();
  const read1 = new Map<string, string>();
  let settled = false;
  let loaded = false;
  let lastFetch = 0;
  let cfg: unknown;
  let inflight: Promise<void> | null = null;
  let again = false;
  let retryMs = RETRY_MIN;
  let retryT: ReturnType<typeof setTimeout> | undefined;
  let pollT: ReturnType<typeof setTimeout> | undefined;
  let stop: (() => void) | undefined;
  /** The context whose values came from Ket (remote or bootstrap), not only from the cache. */
  let fresh: string | undefined;
  let settle: () => void = () => {};
  const readyP = new Promise<void>((r) => {
    settle = () => {
      settled = true;
      r();
    };
  });

  const find = (key: string): Details | undefined =>
    key in overrides ? { key, value: overrides[key], reason: "OVERRIDE" } : vals[key];
  const effective = (): Record<string, Details> =>
    Object.fromEntries(Object.keys({ ...vals, ...overrides }).map((k) => [k, find(k) as Details]));

  const same = (a: Details, b: Details) =>
    a.variant === b.variant &&
    a.flagVersion === b.flagVersion &&
    (a.value === b.value || JSON.stringify(a.value) === JSON.stringify(b.value));

  // Keys of either state: a flag that is gone (reset, unpublished) notifies as not found.
  const notify = (prev: Record<string, Details>) => {
    const next = effective();
    for (const k of new Set([...Object.keys(prev), ...Object.keys(next)])) {
      const p = prev[k];
      const v = next[k] ?? { key: k, value: null, reason: "ERROR", errorCode: "FLAG_NOT_FOUND" };
      if (p && next[k] && same(p, v)) continue;
      for (const cb of [...(listeners.get(k) ?? []), ...(listeners.get("*") ?? [])]) {
        try {
          cb(v);
        } catch (e) {
          d.log("flag listener threw", e);
        }
      }
    }
  };

  const apply = (
    flags: Record<string, Record<string, unknown>>,
    s: Source,
    ctx: string,
    version?: unknown,
    merge = false,
  ) => {
    const prev = effective();
    if (!merge) {
      vals = {};
      members.clear();
    }
    for (const [key, f] of Object.entries(flags)) {
      if (!isObj(f)) continue;
      vals[key] = parse(key, f);
      // R-14: the payload names the member list `enum` (05 §4.3); `members` is the older spelling.
      const m = f.enum ?? f.members;
      if (Array.isArray(m))
        members.set(
          key,
          m.filter((x): x is string => typeof x === "string"),
        );
      else members.delete(key);
      src.set(key, s);
    }
    loaded = true;
    if (s !== "cache") fresh = ctx;
    if (s === "remote" && d.mayCache())
      ls.set(
        d.cacheKey,
        JSON.stringify({ ctx, version, flags: vals, members: Object.fromEntries(members) }),
      );
    notify(prev);
  };

  // Hydrate: a bootstrap evaluated for this identity wins, else the persisted cache for it.
  // A bootstrap for another identity (e.g. an anonymous SSR render for a signed-in browser) is not
  // served: its values and exposures would belong to the wrong unit; the remote result replaces it.
  const boot = d.bootstrap?.flags;
  const id0 = d.identity();
  const ch = d.bootstrap?.contextHash;
  const bUid = d.bootstrap?.appUserId ?? null;
  // A server `bootstrap()` blob carries contextHash = hash("<anonymousId>|<appId>") (server.ts).
  // A signed-in blob also serves a browser with no user yet: `identify` runs after the first render.
  const bootMatches =
    !!boot &&
    (d.bootstrap?.anonymousId ?? id0.anon) === id0.anon &&
    (bUid === id0.uid || id0.uid === null) &&
    (ch === undefined || ch === hash(`${id0.anon}|${bUid ?? ""}`));
  if (boot && bootMatches) {
    apply(
      Object.fromEntries(
        Object.entries(boot).map(([k, v]) => [k, detailsShaped(v) ? v : { value: v }]),
      ) as Record<string, Record<string, unknown>>,
      "bootstrap",
      ctxKey(),
    );
  } else if (d.mayCache()) {
    try {
      const c = JSON.parse(ls.get(d.cacheKey) ?? "null");
      if (c?.ctx === ctxKey())
        apply(
          Object.fromEntries(
            Object.entries(c.flags as Record<string, Details>).map(([k, v]) => [
              k,
              { ...v, members: c.members?.[k] },
            ]),
          ),
          "cache",
          c.ctx,
        );
    } catch {
      // A corrupt cache is the same as none.
    }
  }

  /** The §6.2 envelope, for evaluate and the stream; no `keys`: every client-visible flag. */
  const post = (path: string, signal?: AbortSignal) => {
    const { anon, uid } = d.identity();
    const tok = d.token();
    return fetch(`${d.host}/f/v1/${path}`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${d.key}`,
        "content-type": "application/json",
        ...(tok ? { "ket-user-token": tok } : {}),
      },
      signal,
      // Exposures are logged by the SDK on read, through the event queue.
      body: JSON.stringify({
        context: {
          user: { anonymousId: anon, ...(uid ? { appId: uid } : {}) },
          ...(d.appVersion ? { app: { version: d.appVersion } } : {}),
        },
        exposures: "none",
        ...(path === "stream" && d.messages?.() ? { include: ["messages"] } : {}),
      }),
    });
  };

  const run = async () => {
    if (d.disabled()) return;
    const ctx = ctxKey();
    try {
      const res = await post("evaluate", timeoutSignal());
      if (!res.ok) throw new Error(`evaluate ${res.status}`);
      const j = await res.json();
      if (ctx !== ctxKey()) return; // the identity moved on; the next run replaces this
      lastFetch = Date.now();
      retryMs = RETRY_MIN;
      apply(j.flags ?? {}, "remote", ctx, j.version);
    } catch (e) {
      d.log("flag evaluation failed", e);
      // Retried with backoff, so a page that loaded offline does not stay on defaults.
      clearTimeout(retryT);
      retryT = tm(() => void refresh(), retryMs);
      retryMs = Math.min(RETRY_MAX, retryMs * 2);
    }
  };

  const refresh = (): Promise<void> => {
    if (inflight) {
      again = true;
      return inflight;
    }
    clearTimeout(retryT);
    inflight = (async () => {
      do {
        again = false;
        await run();
      } while (again);
    })().finally(() => {
      inflight = null;
      settle();
    });
    return inflight;
  };

  // Polling (05 §6.4 fallback): every 60 s while the stream failed 3 times in a row or is absent.
  const poll = (on: boolean) => {
    if (on)
      pollT ??= tm(() => {
        pollT = undefined;
        void refresh();
        poll(true);
      }, POLL_AFTER);
    else {
      clearTimeout(pollT);
      pollT = undefined;
    }
  };

  /** (Re)opens the stream for the current context; the first `values` event replaces an evaluate. */
  const start = () => {
    stop?.();
    stop = undefined;
    if (d.disabled()) return settle();
    const ctx = ctxKey();
    let s: (() => void) | undefined;
    let gone = false;
    stop = () => {
      gone = true;
      s?.();
    };
    const down = (fails: number) => {
      if (gone) return;
      if (fresh !== ctx) void refresh(); // nothing from Ket for this context yet
      if (fails >= 3) poll(true);
    };
    import("./flags-stream.ts").then(
      (m) => {
        if (gone) return;
        s = m.openStream({
          open: (signal) => post("stream", signal),
          data(ev, j: StreamData) {
            if (ev === "message" && !gone && ctx === ctxKey())
              d.message?.(j as Record<string, unknown>);
            if (gone || ctx !== ctxKey() || (ev !== "values" && ev !== "changed")) return;
            lastFetch = Date.now();
            poll(false);
            apply(j.flags ?? {}, "remote", ctx, j.version, ev === "changed");
            settle();
          },
          down,
          log: d.log,
        });
      },
      () => down(Infinity),
    );
  };

  if (bootMatches) settle();
  start();

  const onVisible = () => {
    if (!document.hidden && Date.now() - lastFetch > POLL_AFTER) void refresh();
  };
  if (typeof document !== "undefined") document.addEventListener("visibilitychange", onVisible);

  const expose = (f: Details) => {
    if (
      f.reason === "OVERRIDE" ||
      /^(ERROR|UNVERIFIED)/.test(f.reason) ||
      (f as { track?: boolean }).track === false ||
      !d.mayExpose()
    )
      return;
    const { anon, uid } = d.identity();
    const unit = uid ?? anon;
    const id = `${unit}|${f.key}|${f.variant ?? JSON.stringify(f.value)}`;
    const now = Date.now();
    if (now - (exposed.get(id) ?? -HOUR) < HOUR) return;
    // An LRU of 50k (05 §6.3): Map order is insertion order, so re-insert and evict the oldest.
    exposed.delete(id);
    exposed.set(id, now);
    if (exposed.size > EXPOSED_MAX) exposed.delete(exposed.keys().next().value as string);
    d.expose({
      $flag: f.key,
      ...(f.flagId ? { $flag_id: f.flagId } : {}),
      ...(f.variant !== undefined ? { $variant: f.variant } : {}),
      $reason: f.reason,
      // a policy result is TARGETING_MATCH with the arm in the detail; the fit classifies by both (05 §8.6.3)
      ...(f.reasonDetail ? { $reason_detail: f.reasonDetail } : {}),
      ...(f.policyModel !== undefined ? { $policy_model: f.policyModel } : {}),
      ...(f.ruleId ? { $rule_id: f.ruleId } : {}),
      ...(f.flagVersion !== undefined ? { $flag_version: f.flagVersion } : {}),
      ...(f.experimentId ? { $experiment_id: f.experimentId } : {}),
      $unit: unit,
      $eval_source: src.get(f.key) ?? "remote",
    });
  };

  const fits = (key: string, v: FlagValue, def: FlagValue, kind?: Kind) => {
    if (kind === "int") return Number.isSafeInteger(v);
    // 05 §9 remote config: an object (or array, matching the default) of a json flag
    if (kind === "config")
      return typeof v === "object" && v !== null && Array.isArray(v) === Array.isArray(def);
    if (kind === "enum") {
      // R-14: the value and the caller's default must both be members (flag-vectors README).
      const m = key in overrides ? undefined : members.get(key);
      return typeof v === "string" && (!m || (m.includes(v) && m.includes(def as string)));
    }
    return def === null || v === null || typeof v === typeof def;
  };

  const read = <T extends FlagValue>(
    key: string,
    def: T,
    log: boolean,
    kind?: Kind,
  ): EvaluationDetails<T> => {
    if (d.disabled() && !(key in overrides)) return { key, value: def, reason: "DISABLED" };
    const f = find(key);
    // Error codes are spelled as in packages/flag-vectors (FLAG_NOT_FOUND, TYPE_MISMATCH, ...).
    if (!f)
      return {
        key,
        value: def,
        reason: "ERROR",
        errorCode: loaded || settled ? "FLAG_NOT_FOUND" : "NOT_READY",
      };
    // Ket answered an error for this flag: the caller's default, with Ket's code.
    if (f.reason === "ERROR") return { ...f, value: def };
    if (!fits(key, f.value, def, kind))
      return { key, value: def, reason: "ERROR", errorCode: "TYPE_MISMATCH" };
    if (log) {
      expose(f);
      if (read1.has(key) || read1.size < ACTIVE_MAX)
        read1.set(key, f.variant ?? JSON.stringify(f.value));
    }
    const { track: _t, ...out } = f as Details & { track?: boolean };
    return out as EvaluationDetails<T>;
  };

  return {
    ready: () => readyP,
    isEnabled: (key, def = false) => !!read(key, def, true).value,
    getValue: (key, def) => read(key, def, true).value,
    getDetails: (key, def) => read(key, def, true),
    getInt: (key, def) => read(key, def, true, "int").value,
    getEnum: (key, def) => read(key, def, true, "enum").value,
    getConfig: <T extends object>(key: string, def: T) =>
      read(key, def as unknown as FlagValue, true, "config").value as unknown as T,
    peek: (key, def, kind) => read(key, def, false, kind).value,
    peekDetails: (key, def) => read(key, def, false),
    getAll: effective,
    onChange(key, cb) {
      const s = listeners.get(key) ?? new Set();
      listeners.set(key, s);
      s.add(cb);
      return () => void s.delete(cb);
    },
    setOverrides(local) {
      const prev = effective();
      overrides = { ...local };
      notify(prev);
    },
    refresh,
    clear() {
      const prev = effective();
      vals = {};
      members.clear();
      ls.set(d.cacheKey, null);
      notify(prev);
    },
    dropCache() {
      ls.set(d.cacheKey, null);
    },
    cfgVersion(v) {
      if (cfg !== undefined && v !== cfg) void refresh();
      cfg = v;
    },
    // Also called when `disabled()` may have changed (opt-in / opt-out).
    reopen: start,
    active: () => Object.fromEntries(read1),
    destroy() {
      stop?.();
      poll(false);
      clearTimeout(retryT);
      if (typeof document !== "undefined")
        document.removeEventListener("visibilitychange", onVisible);
    },
  };
}
