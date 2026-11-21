import type { Props } from "@ket/wire";
import type { EvaluationDetails, FlagValue, KetFlagsClient, KetOptions } from "./types.ts";
import { isObj, storage } from "./util.ts";

type Details = EvaluationDetails<FlagValue>;
type Source = "bootstrap" | "cache" | "remote";

export interface FlagDeps {
  host: string;
  key: string;
  /** localStorage key of the value cache; null when nothing may be stored. */
  cacheKey: string | null;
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
  /** A `cfg_version` seen on an ingest response; a change means the flags changed. */
  cfgVersion(v: unknown): void;
  destroy(): void;
}

const HOUR = 3_600_000;
const POLL_AFTER = 60_000;

const detailsShaped = (v: unknown): v is Details =>
  isObj(v) && "value" in v && typeof v.reason === "string";

/** Remote evaluation, bootstrap hydration and a persisted cache (05 §6.2, §6.5, §19). */
export function createFlags(d: FlagDeps): FlagsInternal {
  const ls = storage("localStorage");
  const ctxKey = () => `${d.identity().anon}|${d.identity().uid ?? ""}`;
  let vals: Record<string, Details> = {};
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

  const notify = (prev: Record<string, Details>) => {
    for (const [k, v] of Object.entries(effective())) {
      const p = prev[k];
      if (p && p.value === v.value && p.variant === v.variant && p.flagVersion === v.flagVersion)
        continue;
      for (const cb of [...(listeners.get(k) ?? []), ...(listeners.get("*") ?? [])]) cb(v);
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
    for (const [key, f] of Object.entries(flags)) {
      vals[key] = {
        key,
        value: (f.value ?? null) as FlagValue,
        ...(typeof f.variant === "string" ? { variant: f.variant } : {}),
        reason: typeof f.reason === "string" ? f.reason : "STATIC",
        ...(typeof f.ruleId === "string" ? { ruleId: f.ruleId } : {}),
        ...(typeof f.fv === "number" ? { flagVersion: f.fv } : {}),
      };
      src.set(key, s);
    }
    loaded = true;
    if (s === "remote" && d.cacheKey)
      ls.set(d.cacheKey, JSON.stringify({ ctx, version, flags: vals }));
    notify(prev);
  };

  // Hydrate: bootstrap wins, else the persisted cache for the same identity.
  const boot = d.bootstrap?.flags;
  const id0 = d.identity();
  const bootMatches =
    !!boot &&
    (d.bootstrap?.anonymousId ?? id0.anon) === id0.anon &&
    (d.bootstrap?.appUserId ?? null) === id0.uid;
  if (boot) {
    apply(
      Object.fromEntries(
        Object.entries(boot).map(([k, v]) => [k, detailsShaped(v) ? v : { value: v }]),
      ) as Record<string, Record<string, unknown>>,
      "bootstrap",
      ctxKey(),
    );
  } else if (d.cacheKey) {
    try {
      const c = JSON.parse(ls.get(d.cacheKey) ?? "null");
      if (c?.ctx === ctxKey())
        apply(
          Object.fromEntries(
            Object.entries(c.flags as Record<string, Details>).map(([k, v]) => [
              k,
              { ...v, fv: v.flagVersion },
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
      apply(j.flags ?? {}, "remote", ctx, j.version);
    } catch (e) {
      d.log("flag evaluation failed", e);
    }
  };

  const refresh = (): Promise<void> => {
    if (inflight) {
      again = true;
      return inflight;
    }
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

  if (boot && bootMatches) settle();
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
    exposed.set(id, now);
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

  const read = <T extends FlagValue>(key: string, def: T, log: boolean): EvaluationDetails<T> => {
    const f = find(key);
    if (!f)
      return {
        key,
        value: def,
        reason: "ERROR",
        errorCode: loaded || settled ? "flag_not_found" : "not_ready",
      };
    if (def !== null && f.value !== null && typeof f.value !== typeof def)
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
    peek: (key, def) => read(key, def, false).value,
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
      if (d.cacheKey) ls.set(d.cacheKey, null);
      notify(prev);
    },
    cfgVersion(v) {
      if (cfg !== undefined && v !== cfg) void refresh();
      cfg = v;
    },
    destroy() {
      if (typeof document !== "undefined")
        document.removeEventListener("visibilitychange", onVisible);
    },
  };
}
