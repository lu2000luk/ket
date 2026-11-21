import type { Props } from "@ket/wire";
import type { EvaluationDetails, FlagValue, KetFlagsClient, KetOptions } from "./types.ts";
import { isObj, storage, timeoutSignal } from "./util.ts";

type Details = EvaluationDetails<FlagValue>;
type Source = "bootstrap" | "cache" | "remote";
type Kind = "int" | "enum";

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
  log(...a: unknown[]): void;
}

export interface FlagsInternal extends KetFlagsClient {
  /** Forgets every value and the cache (reset). */
  clear(): void;
  /** Removes the persisted cache only (opt-out). */
  dropCache(): void;
  /** A `cfg_version` seen on an ingest response; a change means the flags changed. */
  cfgVersion(v: unknown): void;
  destroy(): void;
}

const HOUR = 3_600_000;
const POLL_AFTER = 60_000;
const EXPOSED_MAX = 50_000;
const RETRY_MIN = 2_000;
const RETRY_MAX = 300_000;

const detailsShaped = (v: unknown): v is Details =>
  isObj(v) && "value" in v && typeof v.reason === "string";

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
  let settled = false;
  let loaded = false;
  let lastFetch = 0;
  let cfg: unknown;
  let inflight: Promise<void> | null = null;
  let again = false;
  let retryMs = RETRY_MIN;
  let retryT: ReturnType<typeof setTimeout> | undefined;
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
      const v = next[k] ?? { key: k, value: null, reason: "ERROR", errorCode: "flag_not_found" };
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
  ) => {
    const prev = effective();
    vals = {};
    members.clear();
    for (const [key, f] of Object.entries(flags)) {
      vals[key] = {
        key,
        value: (f.value ?? null) as FlagValue,
        ...(typeof f.variant === "string" ? { variant: f.variant } : {}),
        reason: typeof f.reason === "string" ? f.reason : "STATIC",
        ...(typeof f.ruleId === "string" ? { ruleId: f.ruleId } : {}),
        ...(typeof f.fv === "number" ? { flagVersion: f.fv } : {}),
      };
      if (Array.isArray(f.members))
        members.set(
          key,
          f.members.filter((m): m is string => typeof m === "string"),
        );
      src.set(key, s);
    }
    loaded = true;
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
  const bootMatches =
    !!boot &&
    (d.bootstrap?.anonymousId ?? id0.anon) === id0.anon &&
    (d.bootstrap?.appUserId ?? null) === id0.uid;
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
              { ...v, fv: v.flagVersion, members: c.members?.[k] },
            ]),
          ),
          "cache",
          c.ctx,
        );
    } catch {
      // A corrupt cache is the same as none.
    }
  }

  const run = async () => {
    const ctx = ctxKey();
    const { anon, uid } = d.identity();
    const tok = d.token();
    try {
      const res = await fetch(`${d.host}/f/v1/evaluate`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${d.key}`,
          "content-type": "application/json",
          ...(tok ? { "ket-user-token": tok } : {}),
        },
        signal: timeoutSignal(),
        // Exposures are logged by the SDK on read, through the event queue.
        body: JSON.stringify({
          context: {
            user: { anonymousId: anon, ...(uid ? { appId: uid } : {}) },
            ...(d.appVersion ? { app: { version: d.appVersion } } : {}),
          },
          exposures: "none",
        }),
      });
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
      retryT = setTimeout(() => void refresh(), retryMs);
      (retryT as { unref?: () => void }).unref?.();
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

  if (bootMatches) settle();
  else void refresh();

  const onVisible = () => {
    if (!document.hidden && Date.now() - lastFetch > POLL_AFTER) void refresh();
  };
  if (typeof document !== "undefined") document.addEventListener("visibilitychange", onVisible);

  const expose = (f: Details) => {
    if (f.reason === "OVERRIDE" || /^(ERROR|UNVERIFIED)/.test(f.reason)) return;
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
      ...(f.variant !== undefined ? { $variant: f.variant } : {}),
      $reason: f.reason,
      ...(f.ruleId ? { $rule_id: f.ruleId } : {}),
      ...(f.flagVersion !== undefined ? { $flag_version: f.flagVersion } : {}),
      $unit: unit,
      $eval_source: src.get(f.key) ?? "remote",
    });
  };

  const fits = (key: string, v: FlagValue, def: FlagValue, kind?: Kind) => {
    if (kind === "int") return Number.isSafeInteger(v);
    if (kind === "enum") {
      const m = key in overrides ? undefined : members.get(key);
      return typeof v === "string" && (!m || m.includes(v));
    }
    return def === null || v === null || typeof v === typeof def;
  };

  const read = <T extends FlagValue>(
    key: string,
    def: T,
    log: boolean,
    kind?: Kind,
  ): EvaluationDetails<T> => {
    const f = find(key);
    if (!f)
      return {
        key,
        value: def,
        reason: "ERROR",
        errorCode: loaded || settled ? "flag_not_found" : "not_ready",
      };
    if (!fits(key, f.value, def, kind))
      return { key, value: def, reason: "ERROR", errorCode: "type_mismatch" };
    if (log) expose(f);
    return f as EvaluationDetails<T>;
  };

  return {
    ready: () => readyP,
    isEnabled: (key, def = false) => {
      const f = find(key);
      if (!f) return def;
      expose(f);
      return !!f.value;
    },
    getValue: (key, def) => read(key, def, true).value,
    getDetails: (key, def) => read(key, def, true),
    getInt: (key, def) => read(key, def, true, "int").value,
    getEnum: (key, def) => read(key, def, true, "enum").value,
    peek: (key, def, kind) => read(key, def, false, kind).value,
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
    destroy() {
      clearTimeout(retryT);
      if (typeof document !== "undefined")
        document.removeEventListener("visibilitychange", onVisible);
    },
  };
}
