// Build step for the mock (30 §8.2): `ket.json` → one mock spec per tag (routes, params, flat input schema, response
// schema, examples, the `x-ket-*` facts, the components they reach), an index (routes, errors, MCP tool summary,
// defaults), the MCP tool definitions per toolset, and one Ajv standalone module of request validators per tag (no
// Ajv in the browser). Runs in Node from scripts/data.mjs; check:mock and the tests use the same output.
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { gzipSync } from "node:zlib";
import Ajv from "ajv";
import standaloneCode from "ajv/dist/standalone/index.js";
import { isObj, normalize, REF, refsOf } from "./schema.ts";
import type { MockExample, MockIndex, MockOp, MockParam, MockTag, Obj, Schema } from "./types.ts";

const obj = (v: unknown): Obj => (isObj(v) ? v : {});
const arr = (v: unknown): unknown[] => (Array.isArray(v) ? v : []);
const str = (v: unknown): string => (typeof v === "string" ? v : "");

export interface Mock {
  index: MockIndex;
  tags: Record<string, MockTag>;
  /** MCP tool definitions (`tools/list` entries) per toolset, in `mcp.json` order */
  toolsets: Record<string, Obj[]>;
}

const readJson = (file: string): Obj => obj(JSON.parse(readFileSync(file, "utf8")));

/** The mock spec from `ket.json` and the reference data (`mcp.json`, `errors.json`). */
export function buildMock(openapiFile: string, dataDir: string, version = "latest"): Mock {
  const spec = readJson(openapiFile);
  const components = obj(obj(spec.components).schemas);
  const schemas: Record<string, Schema> = Object.fromEntries(
    Object.entries(components).map(([n, s]) => [n, normalize(s)]),
  );
  const ops: MockOp[] = [];
  const routes: MockIndex["routes"] = [];
  const idCounts = {
    org: new Map<string, number>(),
    project: new Map<string, number>(),
    env: new Map<string, number>(),
  };
  for (const [path, item] of Object.entries(obj(spec.paths)))
    for (const [method, raw] of Object.entries(obj(item))) {
      const o = obj(raw);
      const id = str(o.operationId);
      if (!id) continue;
      const op = mockOp(id, method.toUpperCase(), path, o, schemas);
      ops.push(op);
      routes.push([op.method, path, id, op.tag]);
      for (const ex of op.examples) {
        count(idCounts.env, ex.input.env_id);
        count(idCounts.project, ex.input.project_id);
        count(idCounts.org, ex.input.org_id);
      }
    }

  const tags: Record<string, MockTag> = {};
  for (const op of ops) {
    tags[op.tag] ??= { tag: op.tag, ops: {}, schemas: {}, validators: {} };
    tags[op.tag].ops[op.id] = op;
  }
  for (const t of Object.values(tags)) {
    const names = new Set<string>();
    for (const op of Object.values(t.ops)) refsOf([op.input, op.response, op.body], schemas, names);
    t.schemas = Object.fromEntries([...names].sort().map((n) => [n, schemas[n]]));
  }

  const errors: MockIndex["errors"] = {};
  for (const e of arr(readJson(join(dataDir, "errors.json")).errors).map(obj))
    errors[str(e.code)] = {
      status: Number(e.status),
      meaning: str(e.meaning),
      // absent in the data of an older release line
      ...(e.fix ? { cause: str(e.cause), fix: obj(e.fix) } : {}),
    };

  const mcp = readJson(join(dataDir, "mcp.json"));
  const toolsets: Record<string, Obj[]> = {};
  const tools: MockIndex["tools"] = [];
  for (const t of arr(mcp.tools).map(obj)) {
    const meta = obj(t._meta);
    const set = str(meta["io.ket/toolset"]);
    tools.push({
      name: str(t.name),
      op: str(meta["io.ket/op"]),
      toolset: set,
      core: meta["io.ket/core"] === true,
      risk: str(meta["io.ket/risk"]),
    });
    toolsets[set] ??= [];
    toolsets[set].push(t);
  }

  const top = (m: Map<string, number>, fallback: string) =>
    [...m.entries()].sort((a, b) => b[1] - a[1])[0]?.[0] ?? fallback;
  const index: MockIndex = {
    version,
    routes,
    errors,
    tools,
    toolsets: Object.keys(toolsets).sort(),
    defaults: {
      org: top(idCounts.org, "org_01h455vb4pex5vsknk084sn02q"),
      project: top(idCounts.project, "prj_01h455vb4pex5vsknk084sn02q"),
      env: top(idCounts.env, "env_01h455vb4pex5vsknk084sn02q"),
    },
    mcp: {
      server_info: obj(mcp.server_info),
      protocol_versions: arr(mcp.protocol_versions).map(String),
      resources: arr(mcp.resources).map(obj),
      resource_templates: arr(mcp.resource_templates).map(obj),
      prompts: arr(mcp.prompts).map(obj),
    },
  };
  return { index, tags, toolsets };
}

function count(m: Map<string, number>, v: unknown) {
  if (typeof v === "string") m.set(v, (m.get(v) ?? 0) + 1);
}

function mockOp(
  id: string,
  method: string,
  path: string,
  o: Obj,
  schemas: Record<string, Schema>,
): MockOp {
  const params: MockParam[] = arr(o.parameters)
    .map(obj)
    .filter((p) => p.in === "path" || p.in === "query")
    .map((p) => ({
      name: str(p.name),
      in: p.in as "path" | "query",
      required: p.required === true,
      schema: normalize(p.schema),
      ...(p.description ? { description: str(p.description) } : {}),
    }));
  const content = obj(obj(o.requestBody).content);
  const bodyType = Object.keys(content)[0] ?? null;
  const body = content["application/json"]
    ? normalize(obj(content["application/json"]).schema)
    : null;
  const okRaw = obj(obj(o.responses)["200"] ?? obj(o.responses)["201"]);
  const okContent = obj(okRaw.content);
  const responseType = Object.keys(okContent)[0] ?? null;
  const okJson = obj(okContent["application/json"]);
  const response = okContent["application/json"] ? normalize(okJson.schema) : null;
  const outputs = Object.entries(obj(okJson.examples))
    .sort(([a], [b]) => a.localeCompare(b, "en", { numeric: true }))
    .map(([, e]) => obj(e));
  const examples: MockExample[] = arr(o["x-ket-examples"])
    .map(obj)
    .map((ex, i) => ({
      input: obj(ex.input),
      ...(ex.note ? { note: str(ex.note) } : {}),
      ...(outputs[i] && "value" in outputs[i] ? { output: outputs[i].value } : {}),
    }));
  const page = obj(o["x-ket-page"]);
  const scope = str(o["x-ket-scope"]);
  return {
    id,
    tag: str(arr(o.tags)[0]) || "other",
    method,
    path,
    summary: str(o.summary),
    permission: str(o["x-ket-permission"]) || null,
    scope: scope === "environment" || scope === "project" || scope === "org" ? scope : null,
    risk: str(o["x-ket-risk"]) || "read",
    confirm: str(o["x-ket-confirm"]) || "never",
    page: page.items ? { cursor: str(page.cursor) || "next", items: str(page.items) } : null,
    idempotent: o["x-ket-idempotent"] === true,
    longRunning: o["x-ket-long-running"] === true,
    dryRun: o["x-ket-dry-run"] === true,
    deprecated: o.deprecated === true,
    secretOutput: o["x-ket-secret-output"] === true,
    public: Array.isArray(o.security) && o.security.length === 0,
    errors: arr(o["x-ket-errors"]).map(String),
    params,
    body,
    bodyType,
    input: inputSchema(params, body, schemas),
    response,
    responseType,
    examples,
  };
}

/** The flat input of an Op: its path and query params plus the JSON body's fields, as one object schema. */
export function inputSchema(
  params: MockParam[],
  body: Schema | null,
  schemas: Record<string, Schema>,
): Schema {
  const properties: Obj = {};
  const required: string[] = [];
  let additional: unknown = true;
  if (body) {
    const b = typeof body.$ref === "string" ? (schemas[body.$ref.slice(REF.length)] ?? {}) : body;
    Object.assign(properties, obj(b.properties));
    required.push(...arr(b.required).map(String));
    if (b.additionalProperties !== undefined) additional = b.additionalProperties;
  }
  // a required field that may be null can be left out (the server's cast reads it as null)
  for (const [k, v] of Object.entries(properties))
    if (isObj(v) && Array.isArray(v.type) && v.type.includes("null") && required.includes(k))
      required.splice(required.indexOf(k), 1);
  for (const p of params) {
    properties[p.name] = {
      ...p.schema,
      ...(p.description && !p.schema.description ? { description: p.description } : {}),
    };
    if (p.required && !required.includes(p.name)) required.push(p.name);
  }
  return {
    type: "object",
    properties,
    ...(required.length ? { required } : {}),
    ...(additional === true ? {} : { additionalProperties: additional }),
  };
}

// -- validators -----------------------------------------------------------------------------------------------------

/** Formats as regular expressions, so the standalone code inlines them (no runtime import). */
export const FORMATS: Record<string, RegExp | true> = {
  "date-time": /^\d{4}-\d{2}-\d{2}[Tt ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:[Zz]|[+-]\d{2}:?\d{2})?$/,
  date: /^\d{4}-\d{2}-\d{2}$/,
  uuid: /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/,
  email: /^[^\s@]+@[^\s@]+$/,
  uri: /^[a-zA-Z][a-zA-Z0-9+.-]*:\S*$/,
};

/** A fresh Ajv with the components under `c`, as both the standalone build and check:mock use it. */
export function makeAjv(schemas: Record<string, Schema>, standalone: boolean) {
  const ajv = new Ajv({
    strict: false,
    allErrors: true,
    logger: false,
    // defaults fill in before `required` is checked, as the server's cast does
    useDefaults: true,
    // messages come from the keyword and params (engine.ts), which keeps the generated code small
    messages: !standalone,
    // every component compiles once as its own function instead of being inlined into each Op that uses it
    inlineRefs: false,
    formats: FORMATS,
    ...(standalone ? { code: { source: true, esm: true, lines: false } } : {}),
  });
  ajv.addSchema({ $id: "c", $defs: schemas });
  return ajv;
}

// the two Ajv runtime helpers the generated code may call, inlined so the module has no imports
const PRELUDE = `function __equal(a,b){if(a===b)return true;if(a&&b&&typeof a=="object"&&typeof b=="object"){if(Array.isArray(a)!==Array.isArray(b))return false;if(Array.isArray(a)){if(a.length!==b.length)return false;for(var i=0;i<a.length;i++)if(!__equal(a[i],b[i]))return false;return true}var k=Object.keys(a);if(k.length!==Object.keys(b).length)return false;for(var j=0;j<k.length;j++)if(!Object.prototype.hasOwnProperty.call(b,k[j])||!__equal(a[k[j]],b[k[j]]))return false;return true}return a!==a&&b!==b}
function __ucs2length(s){var n=0;for(var _ of s)n++;return n}
`;

/** Request validators for `ops` as an ES module: `export const validators = {"<operationId>": fn, …}`. */
export function validatorModule(ops: MockOp[], schemas: Record<string, Schema>): string {
  const ajv = makeAjv(schemas, true);
  const names: Record<string, string> = {};
  ops.forEach((op, i) => {
    ajv.addSchema(op.input, `op_${i}`);
    names[`op_${i}`] = `op_${i}`;
  });
  let code = standaloneCode(ajv, names)
    .replace(/require\("ajv\/dist\/runtime\/equal"\)\.default/g, "__equal")
    .replace(/require\("ajv\/dist\/runtime\/ucs2length"\)\.default/g, "__ucs2length");
  if (code.includes("require("))
    throw new Error(`validators for ${ops[0]?.tag}: unexpected runtime import`);
  code = code.replace(/^"use strict";/, "");
  const map = ops.map((op, i) => `${JSON.stringify(op.id)}:op_${i}`).join(",");
  return `${PRELUDE}${code}\nexport const validators = {${map}};\n`;
}

// 30 §16: ≤ 60 KB gz per validator chunk; a bigger tag is split into several modules (`<tag>.<n>`)
const CHUNK_GZ = 56 * 1024;

/** A tag's validator modules: name → code; sets `tag.validators` (operationId → module name). */
export function validatorModules(tag: MockTag): Record<string, string> {
  const out: string[][] = [];
  const split = (ops: MockOp[], code = validatorModule(ops, tag.schemas)) => {
    if (ops.length > 1 && gzipSync(code).length > CHUNK_GZ) {
      const half = Math.ceil(ops.length / 2);
      split(ops.slice(0, half));
      split(ops.slice(half));
    } else out.push([ops.map((o) => o.id).join("\n"), code]);
  };
  split(Object.values(tag.ops));
  const modules: Record<string, string> = {};
  tag.validators = {};
  out.forEach(([ids, code], i) => {
    const name = out.length === 1 ? tag.tag : `${tag.tag}.${i}`;
    modules[name] = code;
    for (const id of ids.split("\n")) tag.validators[id] = name;
  });
  return modules;
}

/** Writes `<outDir>/index.json`, `spec/<tag>.json`, `validators/<module>.js` and `mcp/<toolset>.json` (replaced). */
export function writeMock(mock: Mock, outDir: string) {
  rmSync(outDir, { recursive: true, force: true });
  for (const d of ["spec", "validators", "mcp"]) mkdirSync(join(outDir, d), { recursive: true });
  writeFileSync(join(outDir, "index.json"), JSON.stringify(mock.index));
  for (const t of Object.values(mock.tags)) {
    for (const [name, code] of Object.entries(validatorModules(t)))
      writeFileSync(join(outDir, "validators", `${name}.js`), code);
    writeFileSync(join(outDir, "spec", `${t.tag}.json`), JSON.stringify(t));
  }
  for (const [set, defs] of Object.entries(mock.toolsets))
    writeFileSync(join(outDir, "mcp", `${set}.json`), JSON.stringify(defs));
}
