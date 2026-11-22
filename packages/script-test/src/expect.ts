// A small built-in `expect` (03 §15.3: no vitest dependency for users), over node:assert's deep equality.
import { AssertionError } from "node:assert";
import { inspect, isDeepStrictEqual } from "node:util";

const show = (v: unknown) => inspect(v, { depth: 6, breakLength: 100 });

/** `actual` matches `expected` when every key of `expected` matches (recursively); other values deep-equal. */
export function matches(actual: unknown, expected: unknown): boolean {
  if (expected instanceof RegExp) return typeof actual === "string" && expected.test(actual);
  if (Array.isArray(expected))
    return (
      Array.isArray(actual) &&
      actual.length === expected.length &&
      expected.every((e, i) => matches(actual[i], e))
    );
  if (typeof expected === "object" && expected !== null) {
    if (typeof actual !== "object" || actual === null) return false;
    return Object.entries(expected).every(([k, v]) =>
      matches((actual as Record<string, unknown>)[k], v),
    );
  }
  return Object.is(actual, expected);
}

export interface Matchers {
  not: Matchers;
  toBe(v: unknown): void;
  toEqual(v: unknown): void;
  toMatchObject(v: unknown): void;
  toContain(v: unknown): void;
  toContainEqual(v: unknown): void;
  toHaveLength(n: number): void;
  toMatch(re: RegExp | string): void;
  toBeTruthy(): void;
  toBeFalsy(): void;
  toBeNull(): void;
  toBeUndefined(): void;
  toBeDefined(): void;
  toBeGreaterThan(n: number): void;
  toBeGreaterThanOrEqual(n: number): void;
  toBeLessThan(n: number): void;
  toBeLessThanOrEqual(n: number): void;
  toThrow(m?: RegExp | string): void;
}

export interface AsyncMatchers {
  toThrow(m?: RegExp | string): Promise<void>;
}

function build(actual: unknown, negate: boolean): Matchers {
  const check = (ok: boolean, what: string, expected?: unknown) => {
    if (ok === negate)
      throw new AssertionError({
        message: `expected ${show(actual)} ${negate ? "not " : ""}${what}${expected === undefined ? "" : ` ${show(expected)}`}`,
        actual,
        expected,
        operator: what,
      });
  };
  const num = (f: (a: number) => boolean, what: string, n: number) =>
    check(typeof actual === "number" && f(actual), what, n);
  const m: Matchers = {
    get not() {
      return build(actual, !negate);
    },
    toBe: (v) => check(Object.is(actual, v), "to be", v),
    toEqual: (v) => check(isDeepStrictEqual(actual, v), "to equal", v),
    toMatchObject: (v) => check(matches(actual, v), "to match", v),
    toContain: (v) =>
      check(
        typeof actual === "string"
          ? actual.includes(String(v))
          : Array.isArray(actual) && actual.includes(v),
        "to contain",
        v,
      ),
    toContainEqual: (v) =>
      check(
        Array.isArray(actual) && actual.some((x) => isDeepStrictEqual(x, v)),
        "to contain an element equal to",
        v,
      ),
    toHaveLength: (n) => check((actual as { length?: number })?.length === n, "to have length", n),
    toMatch: (re) =>
      check(
        typeof actual === "string" &&
          (typeof re === "string" ? actual.includes(re) : re.test(actual)),
        "to match",
        re,
      ),
    toBeTruthy: () => check(Boolean(actual), "to be truthy"),
    toBeFalsy: () => check(!actual, "to be falsy"),
    toBeNull: () => check(actual === null, "to be null"),
    toBeUndefined: () => check(actual === undefined, "to be undefined"),
    toBeDefined: () => check(actual !== undefined, "to be defined"),
    toBeGreaterThan: (n) => num((a) => a > n, "to be greater than", n),
    toBeGreaterThanOrEqual: (n) => num((a) => a >= n, "to be >=", n),
    toBeLessThan: (n) => num((a) => a < n, "to be less than", n),
    toBeLessThanOrEqual: (n) => num((a) => a <= n, "to be <=", n),
    toThrow: (msg) => {
      let thrown: unknown;
      let did = false;
      try {
        (actual as () => unknown)();
      } catch (e) {
        did = true;
        thrown = e;
      }
      check(did && messageMatches(thrown, msg), "to throw", msg);
    },
  };
  return m;
}

const messageMatches = (e: unknown, m?: RegExp | string) => {
  if (m === undefined) return true;
  const s = e instanceof Error ? e.message : String(e);
  return typeof m === "string" ? s.includes(m) : m.test(s);
};

export type Expect = (actual: unknown) => Matchers & { rejects: AsyncMatchers };

export const expect: Expect = (actual: unknown) =>
  Object.assign(build(actual, false), {
    rejects: {
      async toThrow(msg?: RegExp | string) {
        let thrown: unknown;
        let did = false;
        try {
          await (typeof actual === "function" ? (actual as () => unknown)() : actual);
        } catch (e) {
          did = true;
          thrown = e;
        }
        if (!did || !messageMatches(thrown, msg))
          throw new AssertionError({
            message: `expected a rejection${msg ? ` matching ${show(msg)}` : ""}`,
            actual: thrown,
          });
      },
    },
  });
