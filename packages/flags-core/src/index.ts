// KIR interpreter (05 §3.6–3.7): the same semantics as Ket.Flags.KIR.Eval, proven by packages/flag-vectors.
// KEX is compiled on the server; SDKs only evaluate KIR. Any runtime error makes the condition fail (OD-47).
import { bucket } from "./hash.ts";
import { compareSemver, parseSemver, type Semver } from "./semver.ts";

export { bucket, murmur3 } from "./hash.ts";
export { compareSemver, parseSemver, type Semver } from "./semver.ts";

/** A KIR node: a JSON scalar literal, or `[opcode, ...args]`. */
export type Kir = null | boolean | number | string | Kir[];

/** The parts of a rule payload (05 §4.3) that KIR nodes point into. */
export interface Payload {
  sets?: Record<string, unknown[]>;
  regex?: Record<string, string>;
  segments?: Record<string, Kir>;
}

export interface Loaded {
  sets: Map<string, Set<unknown>>;
  regex: Map<string, RegExp>;
  segments: Record<string, Kir>;
}

export interface EvalOptions {
  /** Epoch ms for now(), one value per evaluation. Default Date.now(). */
  now?: number;
  /** Bucketing unit (from the flag's bucketBy) for bucket/layer. */
  unit?: string;
}

export type ConditionResult = { ok: true; value: boolean } | { ok: false; error: string };

export class KexError extends Error {}

const MAX_DEPTH = 64;
const MAX_ITER = 100;

/** Prepares payload sets and regexes once; pass the result to every evaluation. */
export function load(payload: Payload = {}): Loaded {
  const regex = new Map<string, RegExp>();
  for (const [id, src] of Object.entries(payload.regex ?? {})) {
    try {
      regex.set(id, new RegExp(src, "u"));
    } catch {
      // left out: a node using it fails at evaluation
    }
  }
  const sets = new Map(Object.entries(payload.sets ?? {}).map(([id, v]) => [id, new Set(v)]));
  return { sets, regex, segments: payload.segments ?? {} };
}

interface Env {
  ctx: unknown;
  loaded: Loaded;
  now: number;
  unit: string | undefined;
  bound: Map<string, unknown>;
}

/** Evaluates a node to its value; throws KexError on any runtime error. */
export function evaluate(
  node: Kir,
  ctx: unknown,
  loaded = load(),
  opts: EvalOptions = {},
): unknown {
  const env = { ctx, loaded, now: opts.now ?? Date.now(), unit: opts.unit, bound: new Map() };
  return ev(node, env, 0);
}

/** A rule condition: `{ok: true, value}` or `{ok: false, error}` (the rule does not match). Never throws. */
export function evalCondition(
  node: Kir,
  ctx: unknown,
  loaded = load(),
  opts: EvalOptions = {},
): ConditionResult {
  try {
    const value = evaluate(node, ctx, loaded, opts);
    return typeof value === "boolean"
      ? { ok: true, value }
      : { ok: false, error: "condition is not a bool" };
  } catch (e) {
    return { ok: false, error: e instanceof KexError ? e.message : "internal evaluator error" };
  }
}

const fail = (msg: string): never => {
  throw new KexError(msg);
};

const ARITY: Record<string, number> = {
  v: 1,
  has: 1,
  "==": 2,
  "!=": 2,
  "<": 2,
  "<=": 2,
  ">": 2,
  ">=": 2,
  "v<": 2,
  "v<=": 2,
  "v>": 2,
  "v>=": 2,
  "v==": 2,
  in: 2,
  not: 1,
  "?:": 3,
  "+": 2,
  "-": 2,
  "*": 2,
  "/": 2,
  "%": 2,
  neg: 1,
  re: 2,
  exists: 3,
  all: 3,
  bucket: 1,
  layer: 3,
  seg: 1,
};
const FN_ARITY: Record<string, number> = {
  size: 1,
  startsWith: 2,
  endsWith: 2,
  contains: 2,
  lower: 1,
  upper: 1,
  now: 0,
};

function ev(n: Kir, e: Env, depth: number): unknown {
  if (!Array.isArray(n)) return n;
  if (depth > MAX_DEPTH) fail(`KIR nested deeper than ${MAX_DEPTH}`);
  const op = n[0];
  if (typeof op !== "string") return fail("not a KIR node");
  if (Object.hasOwn(ARITY, op) && n.length !== ARITY[op] + 1) fail(`wrong arity for ${op}`);
  const d = depth + 1;
  const arg = (i: number) => ev(n[i], e, d);
  switch (op) {
    case "v":
      return lookup(n[1], e);
    case "has":
      return lookup(n[1], e) !== null;
    case "list":
      return n.slice(1).map((x) => ev(x, e, d));
    case "==":
      return equal(arg(1), arg(2));
    case "!=":
      return !equal(arg(1), arg(2));
    case "<":
    case "<=":
    case ">":
    case ">=":
      return order(op, compare(arg(1), arg(2)));
    case "v<":
    case "v<=":
    case "v>":
    case "v>=":
    case "v==":
      return order(op.slice(1), compareSemver(semver(arg(1)), semver(arg(2))));
    case "in":
      return member(n, e, d);
    case "and":
    case "or": {
      if (n.length < 2) fail(`${op} needs arguments`);
      const stop = op === "or";
      for (let i = 1; i < n.length; i++) if (bool(arg(i)) === stop) return stop;
      return !stop;
    }
    case "not":
      return !bool(arg(1));
    case "?:":
      return bool(arg(1)) ? arg(2) : arg(3);
    case "+":
    case "-":
    case "*":
    case "/":
    case "%":
      return arith(op, arg(1), arg(2));
    case "neg":
      return arith("-", 0, arg(1));
    case "fn":
      return fn(n, e, d);
    case "re": {
      const s = arg(1);
      const re = e.loaded.regex.get(n[2] as string);
      if (!re) return fail(`unknown regex ${n[2]}`);
      if (typeof s !== "string") return fail("matches() needs a string");
      return re.test(s);
    }
    case "exists":
    case "all":
      return iterate(op, n, e, d);
    case "bucket":
      return bucket(str(n[1]), "b", unit(e));
    case "layer": {
      const b = bucket(str(n[1]), "l", unit(e));
      return b >= (n[2] as number) && b < (n[3] as number);
    }
    case "seg": {
      const id = str(n[1]);
      if (!Object.hasOwn(e.loaded.segments, id)) fail(`unknown segment ${id}`);
      return ev(e.loaded.segments[id], e, d);
    }
    default:
      // includes "set" outside `in` and "srv" (server-only data never reaches an SDK)
      return fail(`unknown opcode ${op}`);
  }
}

const pathCache = new Map<string, string[]>();

function segments(p: Kir): string[] {
  if (typeof p === "string" && p !== "") {
    let s = pathCache.get(p);
    if (!s) {
      s = p.split(".");
      pathCache.set(p, s);
    }
    return s;
  }
  if (Array.isArray(p) && p.length > 0 && p.every((x) => typeof x === "string"))
    return p as string[];
  return fail("bad path");
}

function lookup(p: Kir, e: Env): unknown {
  const segs = segments(p);
  let i = 0;
  let cur: unknown = e.ctx;
  if (e.bound.has(segs[0])) {
    cur = e.bound.get(segs[0]);
    i = 1;
  }
  for (; i < segs.length; i++) {
    if (!isObject(cur) || !Object.hasOwn(cur, segs[i])) return null;
    cur = cur[segs[i]];
  }
  return cur === undefined ? null : cur;
}

const isObject = (v: unknown): v is Record<string, unknown> =>
  typeof v === "object" && v !== null && !Array.isArray(v);

function equal(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (a == null || b == null) return a == null && b == null;
  if (Array.isArray(a))
    return Array.isArray(b) && a.length === b.length && a.every((x, i) => equal(x, b[i]));
  if (isObject(a) && isObject(b)) {
    const keys = Object.keys(a);
    return (
      keys.length === Object.keys(b).length &&
      keys.every((k) => Object.hasOwn(b, k) && equal(a[k], b[k]))
    );
  }
  return false;
}

function compare(a: unknown, b: unknown): number {
  if (typeof a === "number" && typeof b === "number") return a < b ? -1 : a > b ? 1 : 0;
  if (typeof a === "string" && typeof b === "string") return codePointCompare(a, b);
  return fail(`cannot order ${typeOf(a)} and ${typeOf(b)}`);
}

// UTF-16 order differs from code point order only where a surrogate meets U+E000..U+FFFF
function codePointCompare(a: string, b: string): number {
  const n = Math.min(a.length, b.length);
  for (let i = 0; i < n; i++) {
    const x = a.charCodeAt(i);
    const y = b.charCodeAt(i);
    if (x !== y) {
      const sx = x >= 0xd800 && x <= 0xdfff;
      const sy = y >= 0xd800 && y <= 0xdfff;
      return sx === sy ? x - y : sx ? 1 : -1;
    }
  }
  return a.length - b.length;
}

function order(op: string, c: number): boolean {
  switch (op) {
    case "<":
      return c < 0;
    case "<=":
      return c <= 0;
    case ">":
      return c > 0;
    case ">=":
      return c >= 0;
    default:
      return c === 0;
  }
}

function semver(v: unknown): Semver {
  return parseSemver(v) ?? fail(`invalid semver ${JSON.stringify(v)}`);
}

function member(n: Kir[], e: Env, d: number): boolean {
  const a = ev(n[1], e, d);
  const r = n[2];
  if (Array.isArray(r) && r[0] === "set") {
    const set = e.loaded.sets.get(str(r[1]));
    return set ? set.has(a) : fail(`unknown set ${r[1]}`);
  }
  const list = ev(r, e, d);
  if (!Array.isArray(list)) return fail(`in needs a list, got ${typeOf(list)}`);
  return list.some((x) => equal(x, a));
}

function bool(v: unknown): boolean {
  return typeof v === "boolean" ? v : fail(`expected a bool, got ${typeOf(v)}`);
}

function str(v: Kir): string {
  return typeof v === "string" ? v : fail("expected a string argument");
}

function arith(op: string, a: unknown, b: unknown): unknown {
  if (op === "+" && typeof a === "string" && typeof b === "string") return a + b;
  if (typeof a !== "number" || typeof b !== "number")
    return fail(`cannot apply ${op} to ${typeOf(a)} and ${typeOf(b)}`);
  let r: number;
  if (op === "+") r = a + b;
  else if (op === "-") r = a - b;
  else if (op === "*") r = a * b;
  else if (b === 0) return fail(op === "/" ? "division by zero" : "modulo by zero");
  else if (op === "/") r = a / b;
  else if (Number.isInteger(a) && Number.isInteger(b)) r = a % b;
  else return fail("% needs integers");
  return Number.isFinite(r) ? r : fail("number overflow");
}

function fn(n: Kir[], e: Env, d: number): unknown {
  const name = n[1] as string;
  if (!Object.hasOwn(FN_ARITY, name) || n.length !== FN_ARITY[name] + 2) fail(`bad fn ${name}`);
  if (name === "now") return e.now;
  const a = ev(n[2], e, d);
  if (name === "size") {
    if (Array.isArray(a)) return a.length;
    if (typeof a !== "string") return fail("size() needs a string or list");
    let count = 0;
    for (const _ of a) count++;
    return count;
  }
  if (typeof a !== "string") return fail(`${name}() needs a string`);
  if (name === "lower" || name === "upper") return caseMap(a, name === "upper");
  const p = ev(n[3], e, d);
  if (typeof p !== "string") return fail(`${name}() needs a string argument`);
  return name === "startsWith"
    ? a.startsWith(p)
    : name === "endsWith"
      ? a.endsWith(p)
      : a.includes(p);
}

// per code point; a mapping that expands to several code points (ß → SS) leaves the code point as is
function caseMap(s: string, up: boolean): string {
  let out = "";
  for (const ch of s) {
    const m = up ? ch.toUpperCase() : ch.toLowerCase();
    const single = m.length === 1 || (m.length === 2 && (m.codePointAt(0) as number) > 0xffff);
    out += single ? m : ch;
  }
  return out;
}

function iterate(op: string, n: Kir[], e: Env, d: number): boolean {
  const list = ev(n[1], e, d);
  if (!Array.isArray(list)) return fail(`${op} needs a list, got ${typeOf(list)}`);
  if (list.length > MAX_ITER) return fail(`${op} over more than ${MAX_ITER} elements`);
  const x = str(n[2]);
  const had = e.bound.has(x);
  const prev = e.bound.get(x);
  const want = op === "exists";
  try {
    for (const el of list) {
      e.bound.set(x, el);
      if (bool(ev(n[3], e, d)) === want) return want;
    }
    return !want;
  } finally {
    if (had) e.bound.set(x, prev);
    else e.bound.delete(x);
  }
}

function unit(e: Env): string {
  return typeof e.unit === "string" && e.unit !== "" ? e.unit : fail("missing bucketing unit");
}

function typeOf(v: unknown): string {
  if (v == null) return "null";
  if (Array.isArray(v)) return "list";
  return typeof v === "object" ? "map" : typeof v;
}
