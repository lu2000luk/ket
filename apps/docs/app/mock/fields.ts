// The try-it forms' fields (30 §8.4): an Op's flat input schema (or an MCP tool's `inputSchema`) as typed inputs —
// strings, numbers, booleans, enum selects — with nested objects and arrays edited as JSON.
import { mainType, nullable, resolve } from "./schema.ts";
import type { MockParam, Obj, Schema } from "./types.ts";

export interface Field {
  name: string;
  in: "path" | "query" | "body";
  type: "string" | "integer" | "number" | "boolean" | "enum" | "json";
  required: boolean;
  nullable: boolean;
  enum?: (string | number | boolean)[];
  description?: string;
  default?: unknown;
}

export function fieldsOf(
  input: Obj,
  schemas: Record<string, Schema>,
  params: MockParam[],
): Field[] {
  const s = resolve(input, schemas);
  const props = (s.properties ?? {}) as Record<string, Schema>;
  const required = new Set(Array.isArray(s.required) ? (s.required as string[]) : []);
  const where = new Map(params.map((p) => [p.name, p.in]));
  const out: Field[] = Object.entries(props).map(([name, raw]) => {
    const p = resolve(raw, schemas);
    const t = mainType(p);
    const values = Array.isArray(p.enum) ? (p.enum as unknown[]).filter((v) => v !== null) : null;
    const f: Field = {
      name,
      in: where.get(name) ?? "body",
      type: values?.length
        ? "enum"
        : t === "string" || t === "integer" || t === "number" || t === "boolean"
          ? t
          : "json",
      required: required.has(name) || where.get(name) === "path",
      nullable: nullable(p),
    };
    if (values?.length) f.enum = values as Field["enum"];
    const d = (typeof raw.description === "string" ? raw.description : p.description) as
      | string
      | undefined;
    if (d) f.description = d;
    if (p.default !== undefined) f.default = p.default;
    return f;
  });
  const rank = (f: Field) => (f.in === "path" ? 0 : f.required ? 1 : 2);
  return out.sort((a, b) => rank(a) - rank(b));
}

/** A field's text in the form for a value (JSON fields as pretty JSON). */
export function fieldText(f: Field, v: unknown): string {
  if (v === undefined || v === null) return "";
  if (f.type === "json") return JSON.stringify(v, null, 2);
  return String(v);
}

/** The form's values → the Op's input, or the fields whose text does not parse. */
export function formInput(
  fields: Field[],
  values: Record<string, string>,
): { input: Obj; errors: Record<string, string> } {
  const input: Obj = {};
  const errors: Record<string, string> = {};
  for (const f of fields) {
    const raw = values[f.name] ?? "";
    if (raw.trim() === "") continue;
    switch (f.type) {
      case "integer":
      case "number": {
        const n = Number(raw);
        if (!Number.isFinite(n) || (f.type === "integer" && !Number.isInteger(n)))
          errors[f.name] = `not ${f.type === "integer" ? "an integer" : "a number"}`;
        else input[f.name] = n;
        break;
      }
      case "boolean":
        input[f.name] = raw === "true";
        break;
      case "enum":
        input[f.name] = f.enum?.find((v) => String(v) === raw) ?? raw;
        break;
      case "json":
        try {
          input[f.name] = JSON.parse(raw);
        } catch {
          errors[f.name] = "not valid JSON";
        }
        break;
      default:
        input[f.name] = raw;
    }
  }
  return { input, errors };
}
