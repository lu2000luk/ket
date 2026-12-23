// Every literal Op input the dashboard sends, checked against the Op's input schema in server/priv/openapi/ket.json
// (owner, 2026-11-30: the Git page asked git_refs.list for 500 refs, the maximum is 200, and the page broke with
// "invalid input"). Reads the sources as text: the first argument of useOpQuery / useOpPages / api.op, and the
// argument of `x.mutate(...)` / `x.mutateAsync(...)` where `const x = useOpMutation("op")` in the same file. Only
// literal values are checked (numbers, strings, booleans): maximum/minimum, enum, maxLength/minLength, the type;
// required fields when the object has no spread.
import { readdirSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";
import { describe, expect, it } from "vitest";
import { DEFAULT_LIMITS } from "@/components/peering/share-editor";
import { LIMITS } from "@/components/settings/telemetry";

type Schema = {
  type?: string;
  enum?: unknown[];
  maximum?: number;
  minimum?: number;
  description?: string;
  maxLength?: number;
  minLength?: number;
  $ref?: string;
  properties?: Record<string, Schema>;
  required?: string[];
  additionalProperties?: boolean | Schema;
};
type OpSpec = { props: Record<string, Schema>; required: Set<string>; closed: boolean };

const ROOT = join(process.cwd(), "src");
const spec = JSON.parse(
  readFileSync(join(process.cwd(), "../../server/priv/openapi/ket.json"), "utf8"),
) as {
  paths: Record<string, Record<string, Record<string, unknown>>>;
  components: { schemas: Record<string, Schema> };
};

const deref = (s: Schema | undefined): Schema | undefined => {
  let cur = s;
  for (let i = 0; cur?.$ref && i < 10; i++)
    cur = spec.components.schemas[cur.$ref.replace("#/components/schemas/", "")];
  return cur;
};

/** op name → its input fields (path and query parameters plus the JSON body's properties). */
function opSpecs(): Map<string, OpSpec> {
  const out = new Map<string, OpSpec>();
  for (const methods of Object.values(spec.paths))
    for (const op of Object.values(methods)) {
      const name = op.operationId as string | undefined;
      if (!name) continue;
      const s: OpSpec = { props: {}, required: new Set(), closed: false };
      for (const p of (op.parameters ?? []) as {
        name: string;
        required?: boolean;
        schema: Schema;
      }[]) {
        s.props[p.name] = deref(p.schema) ?? {};
        if (p.required) s.required.add(p.name);
      }
      const body = deref(
        (op.requestBody as { content?: Record<string, { schema?: Schema }> } | undefined)
          ?.content?.["application/json"]?.schema,
      );
      for (const [k, v] of Object.entries(body?.properties ?? {})) s.props[k] = deref(v) ?? {};
      for (const k of body?.required ?? []) s.required.add(k);
      s.closed = body?.additionalProperties === false;
      out.set(name, s);
    }
  return out;
}

// ---- a small reader for the literal objects in TS/TSX source ----------------------------------------------------

/** The index just past the bracket that closes the one at `i` (strings, templates and comments skipped). */
function matching(src: string, i: number): number {
  let depth = 0;
  for (let j = i; j < src.length; j++) {
    const c = src[j];
    if (c === '"' || c === "'" || c === "`") {
      for (j++; j < src.length && src[j] !== c; j++) if (src[j] === "\\") j++;
    } else if (c === "/" && (src[j + 1] === "/" || src[j + 1] === "*")) {
      const k = src[j + 1] === "/" ? src.indexOf("\n", j) : src.indexOf("*/", j) + 1;
      if (k <= 0) return -1;
      j = k;
    } else if (c === "(" || c === "[" || c === "{") depth++;
    else if (c === ")" || c === "]" || c === "}") {
      depth--;
      if (depth === 0) return j + 1;
    }
  }
  return -1;
}

/** Splits the inside of `{...}` at its top-level commas. */
function topLevel(body: string): string[] {
  const parts: string[] = [];
  let start = 0;
  for (let j = 0; j < body.length; j++) {
    const c = body[j];
    if (c === '"' || c === "'" || c === "`") {
      let k = j + 1;
      for (; k < body.length && body[k] !== c; k++) if (body[k] === "\\") k++;
      j = k;
    } else if (c === "/" && body[j + 1] === "/") {
      const k = body.indexOf("\n", j);
      j = k < 0 ? body.length : k;
    } else if (c === "(" || c === "[" || c === "{") {
      const end = matching(body, j);
      if (end > 0) j = end - 1;
    } else if (c === ",") {
      parts.push(body.slice(start, j));
      start = j + 1;
    }
  }
  parts.push(body.slice(start));
  return parts.map((p) => p.replace(/\/\/.*$/gm, "").trim()).filter(Boolean);
}

const NONE = Symbol("not a literal");
function literal(text: string): unknown {
  const v = text.trim();
  if (/^-?\d[\d_]*(\.\d+)?$/.test(v)) return Number(v.replaceAll("_", ""));
  if (v === "true" || v === "false") return v === "true";
  if (/^"(?:[^"\\]|\\.)*"$/.test(v)) return JSON.parse(v);
  if (/^'(?:[^'\\]|\\.)*'$/.test(v)) return v.slice(1, -1);
  if (/^`[^`$]*`$/.test(v)) return v.slice(1, -1);
  return NONE;
}

type Lit = { keys: Map<string, unknown>; spread: boolean };
function readObject(text: string): Lit {
  const keys = new Map<string, unknown>();
  let spread = false;
  for (const part of topLevel(text.slice(1, -1))) {
    if (part.startsWith("...")) {
      spread = true;
      continue;
    }
    const m = /^(?:"([^"]+)"|'([^']+)'|([\w$]+))\s*:\s*([\s\S]+)$/.exec(part);
    if (m) keys.set(m[1] ?? m[2] ?? m[3], literal(m[4]));
    else if (/^[\w$]+$/.test(part)) keys.set(part, NONE);
    else spread = true; // computed keys, methods: not checkable
  }
  return { keys, spread };
}

type Violation = { file: string; line: number; op: string; problem: string };

/** The problems of one literal input against the Op's schema. */
function check(s: OpSpec, lit: Lit): string[] {
  const out: string[] = [];
  for (const [k, v] of lit.keys) {
    const f = s.props[k];
    if (!f) {
      if (s.closed) out.push(`${k}: not an input of the Op`);
      continue;
    }
    if (v === NONE) continue;
    if (f.enum && !f.enum.includes(v))
      out.push(`${k}: ${JSON.stringify(v)} is not one of ${f.enum.join(", ")}`);
    if (typeof v === "number") {
      if (f.type === "string") out.push(`${k}: a number where a string is expected`);
      if (f.type === "integer" && !Number.isInteger(v)) out.push(`${k}: ${v} is not an integer`);
      if (f.maximum !== undefined && v > f.maximum) out.push(`${k}: ${v} > maximum ${f.maximum}`);
      if (f.minimum !== undefined && v < f.minimum) out.push(`${k}: ${v} < minimum ${f.minimum}`);
    }
    if (typeof v === "string") {
      if (f.type === "integer" || f.type === "number" || f.type === "boolean")
        out.push(`${k}: a string where ${f.type} is expected`);
      if (f.maxLength !== undefined && v.length > f.maxLength)
        out.push(`${k}: longer than ${f.maxLength}`);
      if (f.minLength !== undefined && v.length < f.minLength)
        out.push(`${k}: shorter than ${f.minLength}`);
    }
    if (typeof v === "boolean" && f.type && f.type !== "boolean")
      out.push(`${k}: a boolean where ${f.type} is expected`);
  }
  if (!lit.spread)
    for (const r of s.required) if (!lit.keys.has(r)) out.push(`${r}: required, missing`);
  return out;
}

const GENERIC = "(?:<(?:[^<>()]|<(?:[^<>()]|<[^<>()]*>)*>)*>)?";
const QUERY = new RegExp(String.raw`\b(?:useOpQuery|useOpPages|api\.op)\s*${GENERIC}\s*\(`, "g");
const MUTATION = new RegExp(
  String.raw`(?:const|let)\s+([\w$]+)\s*=\s*useOpMutation\s*${GENERIC}\s*\(\s*["'\`]([\w.]+)["'\`]`,
  "g",
);

function files(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((d) =>
    d.isDirectory()
      ? files(join(dir, d.name))
      : /\.tsx?$/.test(d.name) && !/\.(test|gen)\.tsx?$/.test(d.name)
        ? [join(dir, d.name)]
        : [],
  );
}

/** Every violation in the dashboard's sources, and how many literal inputs were read. */
function scan(): { violations: Violation[]; checked: number } {
  const specs = opSpecs();
  const out: Violation[] = [];
  let checked = 0;
  for (const path of files(ROOT)) {
    const src = readFileSync(path, "utf8");
    const file = relative(ROOT, path).replaceAll("\\", "/");
    const lineOf = (i: number) => src.slice(0, i).split("\n").length;
    const visit = (op: string, at: number, objStart: number) => {
      const s = specs.get(op);
      if (!s) {
        out.push({ file, line: lineOf(at), op, problem: "no such Op in ket.json" });
        return;
      }
      if (src[objStart] !== "{") return;
      const end = matching(src, objStart);
      if (end < 0) return;
      checked++;
      for (const problem of check(s, readObject(src.slice(objStart, end))))
        out.push({ file, line: lineOf(at), op, problem });
    };

    for (const m of src.matchAll(QUERY)) {
      const rest = src.slice(m.index + m[0].length);
      const name = /^\s*["'`]([\w.]+)["'`]\s*(,\s*)?/.exec(rest);
      if (!name) continue;
      visit(name[1], m.index, m.index + m[0].length + name[0].length);
    }
    const muts = new Map<string, Set<string>>();
    for (const m of src.matchAll(MUTATION)) {
      if (!muts.has(m[1])) muts.set(m[1], new Set());
      muts.get(m[1])?.add(m[2]);
    }
    for (const [v, ops] of muts) {
      if (ops.size !== 1) continue; // the same name for two mutations in one file: ambiguous
      const op = [...ops][0];
      const call = new RegExp(String.raw`\b${v.replace("$", "\\$")}\.mutate(?:Async)?\(\s*`, "g");
      for (const m of src.matchAll(call)) visit(op, m.index, m.index + m[0].length);
    }
  }
  return { violations: out, checked };
}

describe("literal Op inputs match the Op schemas (server/priv/openapi/ket.json)", () => {
  it("reads limits, enums and required fields from the spec", () => {
    const s = opSpecs().get("git_refs.list");
    expect(s?.props.limit.maximum).toBe(200);
    expect(s?.required.has("project_id")).toBe(true);
  });

  it("finds a limit over the maximum, a bad enum and a missing required field", () => {
    const s: OpSpec = {
      props: { limit: { type: "integer", maximum: 200 }, kind: { enum: ["a", "b"] }, id: {} },
      required: new Set(["id"]),
      closed: false,
    };
    expect(check(s, readObject(`{ limit: 500, kind: "c" }`))).toEqual([
      "limit: 500 > maximum 200",
      'kind: "c" is not one of a, b',
      "id: required, missing",
    ]);
    expect(check(s, readObject(`{ ...base, limit: 200, kind: cond ? "a" : "c" }`))).toEqual([]);
  });

  it("the limits the forms copy are the server's", () => {
    const share = opSpecs().get("ket_shares.create")?.props.limits;
    const server = Object.entries(deref(share)?.properties ?? {}).map(([k, p]) => [
      k,
      [Number(p.description?.replace("default ", "")), p.minimum, p.maximum],
    ]);
    expect(Object.fromEntries(server)).toEqual(DEFAULT_LIMITS);
    const otel = opSpecs().get("otel_settings.update")?.props ?? {};
    for (const [name, min, max] of LIMITS)
      expect([name, otel[name]?.minimum, otel[name]?.maximum]).toEqual([name, min, max]);
  });

  it("every literal input in apps/web is valid", () => {
    const { violations, checked } = scan();
    // the reader still finds the dashboard's calls (a regex that stopped matching would pass silently)
    expect(checked).toBeGreaterThan(400);
    expect(violations.map((v) => `${v.file}:${v.line} ${v.op}: ${v.problem}`)).toEqual([]);
  });
});
