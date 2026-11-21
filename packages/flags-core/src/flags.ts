// Flag evaluation (05 §4.4): the same algorithm as Ket.Flags.Eval, proven by packages/flag-vectors/flags.json.
// Steps 1–8; the hook (9) is server-only and exposures (10) belong to the SDK, using the fields returned here.
import { bucket } from "./hash.ts";
import { evalCondition, type Kir, type Loaded, load, type Payload, validate } from "./index.ts";

export type FlagType = "boolean" | "string" | "number" | "integer" | "enum" | "json" | "branch";
/** A fixed serve, or a rollout (0..100000) and a split of [variant, weight] with weights summing to 100000. */
export type Serve = { serve: string } | { rollout?: number; split: [string, number][] };
export type Rule = { id: string; if: Kir; salt?: string } & Serve;

/** A flag of the §4.3 payload; a `server`-locality flag is a stub (key, type, fv, locality, enum, clientVisible). */
export interface FlagDef {
  key: string;
  type: FlagType;
  fv: number;
  locality: "local" | "server";
  enum?: string[];
  id?: string;
  salt?: string;
  enabled?: boolean;
  variants?: [string, unknown][];
  off?: string;
  prereq?: [string, string[]][];
  targets?: [string, ["set", string]][];
  rules?: Rule[];
  default?: Serve;
  bucketBy?: string;
  track?: boolean;
  exp?: { id: string; rule: string } | null;
  archived?: boolean;
  /**
   * Seen by pk callers (05 §6.2). Ket sends it on every flag, stubs included; SDKs build `bootstrap()`
   * blobs locally from the flags that carry `true` (older payloads without it make them ask Ket).
   */
  clientVisible?: boolean;
}

export interface FlagPayload extends Payload {
  v: number;
  env?: string;
  version?: number;
  generatedAt?: number;
  flags: FlagDef[];
}

export interface EvaluationDetails {
  key: string;
  value: unknown;
  variant?: string;
  reason: string;
  reasonDetail?: string;
  ruleId?: string;
  flagVersion?: number;
  errorCode?: string;
  // exposure fields (§7.1)
  flagId?: string;
  experimentId?: string;
  unit?: string;
  track?: boolean;
}

export interface FlagEvalOptions {
  /** Caller default, served on any error. */
  default?: unknown;
  /** Typed accessor; another type (for enum: a value or default outside the members) → TYPE_MISMATCH. */
  type?: "boolean" | "string" | "number" | "integer" | "enum" | "json";
  /** Epoch ms for now(). Default Date.now(). */
  now?: number;
}

interface LoadedRule {
  id: string;
  ok: boolean;
  if: Kir;
  salt?: string;
  serve?: string;
  rollout: number;
  split: [string, number][];
}

interface LoadedFlag {
  def: FlagDef;
  variants: Map<string, unknown>;
  rules: LoadedRule[];
  dflt: LoadedRule;
}

export interface LoadedFlags {
  flags: Map<string, LoadedFlag>;
  loaded: Loaded;
}

const MAX_PREREQ_DEPTH = 5;

const serve = (s: Serve, id: string, cond: Kir, ok: boolean, salt?: string): LoadedRule =>
  "serve" in s
    ? { id, ok, if: cond, salt, serve: s.serve, rollout: 100000, split: [] }
    : { id, ok, if: cond, salt, rollout: s.rollout ?? 100000, split: s.split };

/** Prepares a payload once (sets, regexes, rule validation). Throws on a payload that is not an object with flags. */
export function loadFlags(payload: FlagPayload): LoadedFlags {
  const l = load(payload);
  if (!l.ok) throw new Error(l.error);
  const flags = new Map<string, LoadedFlag>();
  for (const def of payload.flags) {
    // a rule whose KIR does not validate never matches (OD-47); stubs (no variants) are never evaluated here
    const rules = (def.rules ?? []).map((r) =>
      serve(r, r.id, r.if, validate(r.if, l.loaded) === null, r.salt),
    );
    flags.set(def.key, {
      def,
      variants: new Map(def.variants ?? []),
      rules,
      dflt: serve(def.default ?? { serve: def.off ?? "" }, "$default", true, true),
    });
  }
  return { flags, loaded: l.loaded };
}

interface Env {
  l: LoadedFlags;
  ctx: Record<string, unknown>;
  now: number;
  dflt: unknown;
  memo: Map<string, EvaluationDetails>;
}

export function evaluateFlag(
  l: LoadedFlags,
  key: string,
  ctx: Record<string, unknown>,
  opts: FlagEvalOptions = {},
): EvaluationDetails {
  const env: Env = { l, ctx, now: opts.now ?? Date.now(), dflt: opts.default, memo: new Map() };
  return typed(memo(env, key, 0), l.flags.get(key)?.def, opts);
}

/** Every flag for one context (no typed check); prerequisites are evaluated once. */
export function evaluateAllFlags(
  l: LoadedFlags,
  ctx: Record<string, unknown>,
  opts: FlagEvalOptions = {},
): Record<string, EvaluationDetails> {
  const env: Env = { l, ctx, now: opts.now ?? Date.now(), dflt: opts.default, memo: new Map() };
  const out: Record<string, EvaluationDetails> = {};
  for (const k of l.flags.keys()) out[k] = memo(env, k, 0);
  return out;
}

function memo(env: Env, key: string, depth: number): EvaluationDetails {
  let r = env.memo.get(key);
  if (!r) {
    r = step(env, key, depth);
    env.memo.set(key, r);
  }
  return r;
}

const error = (key: string, value: unknown, code: string, fv?: number): EvaluationDetails => ({
  key,
  value,
  reason: "ERROR",
  errorCode: code,
  ...(fv === undefined ? {} : { flagVersion: fv }),
});

function step(env: Env, key: string, depth: number): EvaluationDetails {
  const f = env.l.flags.get(key);
  if (!f) return error(key, env.dflt, "FLAG_NOT_FOUND");
  const d = f.def;
  if (!d.variants) return error(key, env.dflt, "NEEDS_REMOTE", d.fv);
  const u = unit(d.bucketBy ?? "user", env.ctx);
  const r = d.enabled === true ? prereqs(env, f, u, depth) : hit(f, d.off, "DISABLED", u);
  if (d.archived === true) r.reason = "STATIC";
  return r;
}

function prereqs(env: Env, f: LoadedFlag, u: string | undefined, depth: number) {
  for (const [k, allowed] of f.def.prereq ?? []) {
    const ok =
      depth < MAX_PREREQ_DEPTH && allowed.includes(memo(env, k, depth + 1).variant as string);
    if (!ok) return hit(f, f.def.off, "DEFAULT", u, "PREREQUISITE_FAILED");
  }
  for (const [v, [, id]] of f.def.targets ?? [])
    if (u !== undefined && env.l.loaded.sets.get(id)?.has(u))
      return hit(f, v, "TARGETING_MATCH", u, "TARGET");
  let missed = false;
  for (const r of f.rules) {
    if (!r.ok) continue;
    const c = evalCondition(r.if, env.ctx, env.l.loaded, { now: env.now, unit: u });
    if (!c.ok || !c.value) continue;
    const p = pick(f, r, u);
    if (p === "missing") missed = true;
    else if (p) return hit(f, p, r.serve ? "TARGETING_MATCH" : "SPLIT", u, undefined, r.id);
  }
  const p = pick(f, f.dflt, u);
  if (p === "missing") return hit(f, f.def.off, "DEFAULT", u, "MISSING_UNIT");
  if (p && !f.dflt.serve) return hit(f, p, "SPLIT", u, undefined, "$default");
  return hit(f, p || f.def.off, "DEFAULT", u, missed ? "MISSING_UNIT" : undefined);
}

function pick(f: LoadedFlag, r: LoadedRule, u: string | undefined): string | "missing" | null {
  if (r.serve) return r.serve;
  if (u === undefined) return "missing";
  const salt = f.def.salt as string;
  if (bucket(r.salt ?? salt, "r", u) >= r.rollout) return null;
  // cumulative ranges in list order: variant i owns [Σw<i, Σw≤i)
  const b = bucket(salt, "v", u);
  let acc = 0;
  for (const [v, w] of r.split) {
    acc += w;
    if (b < acc) return v;
  }
  return null;
}

function hit(
  f: LoadedFlag,
  variant: string | undefined,
  reason: string,
  u: string | undefined,
  reasonDetail?: string,
  ruleId?: string,
): EvaluationDetails {
  const d = f.def;
  const r: EvaluationDetails = {
    key: d.key,
    value: variant === undefined ? null : (f.variants.get(variant) ?? null),
    variant,
    reason,
    flagVersion: d.fv,
    flagId: d.id,
    track: d.track !== false,
  };
  if (reasonDetail) r.reasonDetail = reasonDetail;
  if (ruleId) r.ruleId = ruleId;
  if (d.exp && ruleId && d.exp.rule === ruleId) r.experimentId = d.exp.id;
  if (u !== undefined) r.unit = u;
  return r;
}

// bucketing unit (§4.1–4.2): strings, or safe integers in base 10; empty = missing
function unit(by: string, ctx: Record<string, unknown>): string | undefined {
  if (by === "anonymous") return unitStr(get(ctx, ["user", "anonymousId"]));
  if (by === "usr") return unitStr(get(ctx, ["user", "id"]));
  if (by.startsWith("attr:")) return unitStr(get(ctx, by.slice(5).split(".")));
  return unitStr(get(ctx, ["user", "appId"])) ?? unitStr(get(ctx, ["user", "anonymousId"]));
}

function unitStr(v: unknown): string | undefined {
  if (typeof v === "string" && v !== "") return v;
  if (Number.isSafeInteger(v)) return String(v);
  return undefined;
}

function get(v: unknown, path: string[]): unknown {
  for (const k of path) {
    if (typeof v !== "object" || v === null || Array.isArray(v) || !Object.hasOwn(v, k))
      return undefined;
    v = (v as Record<string, unknown>)[k];
  }
  return v;
}

/** The typed-accessor check `evaluateFlag` applies (R-14), for results that came from Ket instead. */
export function typed(
  r: EvaluationDetails,
  d: FlagDef | undefined,
  opts: FlagEvalOptions,
): EvaluationDetails {
  if (r.reason === "ERROR" || !opts.type || opts.type === "json") return r;
  const v = r.value;
  const ok =
    opts.type === "integer"
      ? Number.isSafeInteger(v)
      : opts.type === "enum"
        ? typeof v === "string" && !!d?.enum?.includes(v) && d.enum.includes(opts.default as string)
        : typeof v === opts.type;
  if (ok) return r;
  const e = error(r.key, opts.default, "TYPE_MISMATCH", r.flagVersion);
  if (r.flagId) e.flagId = r.flagId;
  return e;
}
