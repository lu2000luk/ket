// OpenAPI 3.0 schemas → JSON Schema for Ajv and the samplers (30 §8.2): `nullable` becomes a `null` type (or an
// `anyOf` next to a `$ref`), `$ref` siblings are dropped as OpenAPI 3.0 does, refs point at `c#/$defs/<Name>`, and
// the `x-*`/`example` noise goes. Also the ref resolver the engine, forms and samplers share.
import type { Obj, Schema } from "./types.ts";

const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);
const MAPS = new Set(["properties", "patternProperties", "$defs", "definitions"]);
const ONE = new Set(["items", "not", "additionalProperties", "propertyNames", "contains"]);
const MANY = new Set(["allOf", "anyOf", "oneOf", "prefixItems"]);
const DROP = new Set(["example", "examples", "xml", "externalDocs", "discriminator", "title"]);
const IGNORED_FORMATS = new Set(["binary", "byte", "password"]);
export const REF = "c#/$defs/";

export function normalize(s: unknown): Schema {
  if (!isObj(s)) return {};
  if (typeof s.$ref === "string") {
    const ref = { $ref: s.$ref.replace("#/components/schemas/", REF) };
    return s.nullable === true ? { anyOf: [ref, { type: "null" }] } : ref;
  }
  const out: Obj = {};
  for (const [k, v] of Object.entries(s)) {
    if (k.startsWith("x-") || DROP.has(k) || k === "nullable") continue;
    if (MAPS.has(k) && isObj(v))
      out[k] = Object.fromEntries(Object.entries(v).map(([n, x]) => [n, normalize(x)]));
    else if (ONE.has(k) && isObj(v)) out[k] = normalize(v);
    else if (MANY.has(k) && Array.isArray(v)) out[k] = v.map(normalize);
    else if (k === "format" && (typeof v !== "string" || IGNORED_FORMATS.has(v))) continue;
    else out[k] = v;
  }
  // OpenAPI 3.0 boolean exclusive bounds → JSON Schema numbers
  for (const [ex, bound] of [
    ["exclusiveMinimum", "minimum"],
    ["exclusiveMaximum", "maximum"],
  ] as const)
    if (typeof out[ex] === "boolean") {
      if (out[ex] && typeof out[bound] === "number") {
        out[ex] = out[bound];
        delete out[bound];
      } else delete out[ex];
    }
  // nullable without a type (an `allOf` wrapper, a bare object): null or the schema
  if (
    s.nullable === true &&
    out.type === undefined &&
    Object.keys(out).some((k) => k !== "description")
  )
    return { anyOf: [out, { type: "null" }] };
  if (s.nullable === true && out.type !== undefined) {
    out.type = Array.isArray(out.type) ? [...out.type, "null"] : [out.type, "null"];
    if (Array.isArray(out.enum) && !out.enum.includes(null)) out.enum = [...out.enum, null];
  }
  return out;
}

/** The component names a schema reaches through refs (transitively, via `schemas`). */
export function refsOf(s: unknown, schemas: Record<string, Schema>, into = new Set<string>()) {
  if (Array.isArray(s)) for (const x of s) refsOf(x, schemas, into);
  else if (isObj(s)) {
    if (typeof s.$ref === "string" && s.$ref.startsWith(REF)) {
      const name = s.$ref.slice(REF.length);
      if (!into.has(name)) {
        into.add(name);
        refsOf(schemas[name], schemas, into);
      }
    }
    for (const [k, v] of Object.entries(s))
      if (k !== "enum" && k !== "default") refsOf(v, schemas, into);
  }
  return into;
}

/** Follows `$ref`s (and a single-schema `anyOf` with `null`) to the schema that describes a value. */
export function resolve(s: Schema | undefined, schemas: Record<string, Schema>, depth = 0): Schema {
  if (!s || depth > 20) return {};
  if (typeof s.$ref === "string")
    return resolve(schemas[s.$ref.slice(REF.length)], schemas, depth + 1);
  if (Array.isArray(s.anyOf)) {
    const real = (s.anyOf as Schema[]).filter((x) => x.type !== "null");
    if (real.length === 1) return resolve(real[0], schemas, depth + 1);
  }
  if (Array.isArray(s.allOf) && s.allOf.length === 1 && !s.properties && !s.type)
    return resolve(s.allOf[0] as Schema, schemas, depth + 1);
  return s;
}

/** Whether `null` is allowed (`type: [..., "null"]` or an `anyOf` with a null branch). */
export function nullable(s: Schema): boolean {
  if (Array.isArray(s.type)) return s.type.includes("null");
  return Array.isArray(s.anyOf) && (s.anyOf as Schema[]).some((x) => x.type === "null");
}

/** The schema's main type: the first non-null one, `object` for properties, else null (any). */
export function mainType(s: Schema): string | null {
  const t = Array.isArray(s.type) ? (s.type as string[]).find((x) => x !== "null") : s.type;
  if (typeof t === "string") return t;
  if (isObj(s.properties)) return "object";
  if (isObj(s.items)) return "array";
  return null;
}

/** Whether `v` has the JSON type `s` names (shallow; `any` matches everything). */
export function typeMatches(v: unknown, s: Schema): boolean {
  if (v === null) return nullable(s) || mainType(s) === null;
  const t = mainType(s);
  if (t === null) return true;
  if (t === "integer") return Number.isInteger(v);
  if (t === "number") return typeof v === "number";
  if (t === "array") return Array.isArray(v);
  if (t === "object") return isObj(v);
  return typeof v === t;
}

export { isObj };
