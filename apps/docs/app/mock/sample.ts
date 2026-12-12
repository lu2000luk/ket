// Deterministic schema samples (30 §8.3, answer 3): seeded by the operationId, enums take their first value,
// formats and id fields get valid values, arrays one item (or `minItems`), objects every property to a depth limit.
import { hash, prng, typeId } from "./ids.ts";
import { isObj, mainType, resolve } from "./schema.ts";
import type { Obj, Schema } from "./types.ts";

export interface SampleCtx {
  schemas: Record<string, Schema>;
  rand: () => number;
  /** the time ids and timestamps use */
  now: number;
}

export const sampleCtx = (seed: string, schemas: Record<string, Schema>): SampleCtx => ({
  schemas,
  rand: prng(hash(seed)),
  now: Date.UTC(2026, 0, 1),
});

const ID_IN_TEXT = /`([a-z]{2,8})_(?:\.\.\.|…)`/;

/** The TypeID prefix a field's description names (`Environment id (\`env_...\`)`), or null. */
export const idPrefix = (s: Schema): string | null =>
  ID_IN_TEXT.exec(typeof s.description === "string" ? s.description : "")?.[1] ?? null;

export function sample(s0: Schema | undefined, ctx: SampleCtx, name = "", depth = 0): unknown {
  const s = resolve(s0, ctx.schemas);
  if (s.default !== undefined) return s.default;
  if (s.const !== undefined) return s.const;
  if (Array.isArray(s.enum)) return s.enum.find((v) => v !== null) ?? null;
  for (const k of ["oneOf", "anyOf"] as const)
    if (Array.isArray(s[k])) {
      const first = (s[k] as Schema[]).find((x) => x.type !== "null");
      return first ? sample(first, ctx, name, depth) : null;
    }
  if (Array.isArray(s.allOf)) {
    const out: Obj = {};
    for (const part of s.allOf as Schema[]) {
      const v = sample(part, ctx, name, depth);
      if (isObj(v)) Object.assign(out, v);
    }
    return out;
  }
  const t = mainType(s);
  switch (t) {
    case "string":
      return sampleString(s, ctx, name);
    case "integer":
    case "number": {
      const min =
        typeof s.minimum === "number"
          ? s.minimum
          : typeof s.exclusiveMinimum === "number"
            ? s.exclusiveMinimum + 1
            : null;
      const max =
        typeof s.maximum === "number"
          ? s.maximum
          : typeof s.exclusiveMaximum === "number"
            ? s.exclusiveMaximum - 1
            : null;
      const lo = min ?? (max !== null ? Math.min(0, max) : 0);
      const hi = max ?? lo + 100;
      const v = lo + Math.floor(ctx.rand() * (hi - lo + 1));
      return v;
    }
    case "boolean":
      return false;
    case "array": {
      if (depth > 5) return [];
      const n = typeof s.minItems === "number" ? Math.max(1, s.minItems) : 1;
      return Array.from({ length: n }, () => sample(s.items as Schema, ctx, name, depth + 1));
    }
    case "object": {
      const out: Obj = {};
      if (depth > 5) return out;
      for (const [k, v] of Object.entries((s.properties as Obj) ?? {}))
        out[k] = sample(v as Schema, ctx, k, depth + 1);
      return out;
    }
    default:
      return null;
  }
}

function sampleString(s: Schema, ctx: SampleCtx, name: string): string {
  const prefix = idPrefix(s);
  if (prefix) return typeId(prefix, ctx.now, ctx.rand);
  switch (s.format) {
    case "date-time":
      return new Date(ctx.now).toISOString();
    case "date":
      return new Date(ctx.now).toISOString().slice(0, 10);
    case "uuid": {
      const h = Array.from({ length: 32 }, () => Math.floor(ctx.rand() * 16).toString(16)).join("");
      return `${h.slice(0, 8)}-${h.slice(8, 12)}-4${h.slice(13, 16)}-a${h.slice(17, 20)}-${h.slice(20, 32)}`;
    }
    case "email":
      return "ada@example.com";
    case "uri":
      return "https://example.com";
  }
  const min = typeof s.minLength === "number" ? s.minLength : 0;
  const max = typeof s.maxLength === "number" ? s.maxLength : 64;
  let v = name ? name.replace(/_/g, "-") : "example";
  if (typeof s.pattern === "string" && !safeMatch(s.pattern, v)) v = fromPattern(s.pattern, v);
  while (v.length < min) v += "x";
  return v.slice(0, Math.max(max, min));
}

function safeMatch(pattern: string, v: string): boolean {
  try {
    return new RegExp(pattern, "u").test(v);
  } catch {
    return true;
  }
}

// the common shapes Ket's patterns take; anything else keeps the plain value
function fromPattern(pattern: string, fallback: string): string {
  for (const c of [
    "example",
    "example-1",
    "a",
    "1",
    "ab",
    "a1",
    "x-1",
    "2026-01-01",
    "#aabbcc",
    "00:00",
  ])
    if (safeMatch(pattern, c)) return c;
  return fallback;
}
