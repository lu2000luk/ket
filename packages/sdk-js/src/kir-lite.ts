// The in-app trigger micro-evaluator (05 §11.6, ≤ 1.5 KB gz): runs the KIR of a message's trigger `where`, which Ket
// compiles from KEX over `ctx`, `device` and `app` only and limits to these opcodes (`Ket.Messaging.InApp.Spec`).
// Semantics follow `@ket/flags-core`; anything it cannot evaluate (a wrong type, an unknown opcode) is no match.
type Kir = unknown;
type Env = { ctx: unknown; re: Record<string, string>; bound: Record<string, unknown> };

const fail = (): never => {
  throw Error("kex");
};
const isObj = (v: unknown): v is Record<string, unknown> =>
  typeof v === "object" && v !== null && !Array.isArray(v);

/** True when `where` (KIR) holds for `ctx`; a missing `where` always holds. */
export function matchWhere(where: Kir, regex: Record<string, string> | undefined, ctx: unknown) {
  if (where == null) return true;
  try {
    return ev(where, { ctx, re: regex ?? {}, bound: {} }) === true;
  } catch {
    return false;
  }
}

function look(p: Kir, e: Env): unknown {
  const s = typeof p === "string" ? p.split(".") : Array.isArray(p) ? (p as string[]) : fail();
  let cur: unknown = Object.hasOwn(e.bound, s[0]) ? e.bound[s[0]] : e.ctx;
  for (let i = Object.hasOwn(e.bound, s[0]) ? 1 : 0; i < s.length; i++) {
    if (!isObj(cur) || !Object.hasOwn(cur, s[i])) return null;
    cur = cur[s[i]];
  }
  return cur ?? null;
}

function eq(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (Array.isArray(a) && Array.isArray(b))
    return a.length === b.length && a.every((x, i) => eq(x, b[i]));
  if (isObj(a) && isObj(b)) {
    const k = Object.keys(a);
    return k.length === Object.keys(b).length && k.every((x) => eq(a[x], b[x]));
  }
  return false;
}

const bool = (v: unknown) => (typeof v === "boolean" ? v : fail());
const str = (v: unknown) => (typeof v === "string" ? v : fail());

function cmp(a: unknown, b: unknown) {
  if (typeof a !== typeof b || (typeof a !== "number" && typeof a !== "string")) fail();
  return (a as number) < (b as number) ? -1 : (a as number) > (b as number) ? 1 : 0;
}

function ev(n: Kir, e: Env): unknown {
  if (!Array.isArray(n)) return n;
  const [op] = n;
  const a = (i: number) => ev(n[i], e);
  switch (op) {
    case "v":
      return look(n[1], e);
    case "has":
      return look(n[1], e) !== null;
    case "list":
      return n.slice(1).map((x) => ev(x, e));
    case "==":
      return eq(a(1), a(2));
    case "!=":
      return !eq(a(1), a(2));
    case "<":
      return cmp(a(1), a(2)) < 0;
    case "<=":
      return cmp(a(1), a(2)) <= 0;
    case ">":
      return cmp(a(1), a(2)) > 0;
    case ">=":
      return cmp(a(1), a(2)) >= 0;
    case "in": {
      const x = a(1);
      const l = a(2);
      return Array.isArray(l) ? l.some((y) => eq(y, x)) : fail();
    }
    case "and":
      for (let i = 1; i < n.length; i++) if (!bool(a(i))) return false;
      return true;
    case "or":
      for (let i = 1; i < n.length; i++) if (bool(a(i))) return true;
      return false;
    case "not":
      return !bool(a(1));
    case "?:":
      return bool(a(1)) ? a(2) : a(3);
    case "neg": {
      const x = a(1);
      return typeof x === "number" ? -x : fail();
    }
    case "+": {
      const x = a(1);
      const y = a(2);
      if (typeof x === "string" && typeof y === "string") return x + y;
      return arith(op, x, y);
    }
    case "-":
    case "*":
    case "/":
    case "%":
      return arith(op, a(1), a(2));
    case "fn":
      return fn(n, e);
    case "re":
      return new RegExp(e.re[str(n[2])] ?? fail(), "u").test(str(a(1)));
    case "exists":
    case "all": {
      const l = a(1);
      if (!Array.isArray(l)) fail();
      const x = str(n[2]);
      const prev = e.bound;
      try {
        for (const el of l as unknown[]) {
          e.bound = { ...prev, [x]: el };
          if (bool(ev(n[3], e)) === (op === "exists")) return op === "exists";
        }
      } finally {
        e.bound = prev;
      }
      return op === "all";
    }
    default:
      return fail();
  }
}

function arith(op: string, x: unknown, y: unknown) {
  if (typeof x !== "number" || typeof y !== "number") fail();
  const a = x as number;
  const b = y as number;
  if ((op === "/" || op === "%") && b === 0) fail();
  return op === "+" ? a + b : op === "-" ? a - b : op === "*" ? a * b : op === "/" ? a / b : a % b;
}

function fn(n: unknown[], e: Env): unknown {
  const name = n[1];
  if (name === "now") return Date.now();
  const s = ev(n[2], e);
  if (name === "size") return Array.isArray(s) ? s.length : [...str(s)].length;
  if (name === "lower") return str(s).toLowerCase();
  if (name === "upper") return str(s).toUpperCase();
  const p = str(ev(n[3], e));
  if (name === "startsWith") return str(s).startsWith(p);
  if (name === "endsWith") return str(s).endsWith(p);
  if (name === "contains") return str(s).includes(p);
  return fail();
}
