// Generates src/generated.ts (the Op types and route table of @ket/api) from server/priv/openapi/ket.json, the
// document `KetWeb.ApiSpec` writes. `node scripts/generate.mjs` writes it, `--check` fails when it is stale.
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
export const SPEC = join(here, "../../../server/priv/openapi/ket.json");
export const OUT = join(here, "../src/generated.ts");

const METHODS = ["get", "post", "put", "patch", "delete"];
const ident = (k) => (/^[A-Za-z_$][\w$]*$/.test(k) ? k : JSON.stringify(k));
const comment = (text, pad) => {
  if (!text) return "";
  const one = text.replace(/\s+/g, " ").replace(/\*\//g, "*\\/").trim();
  return `${pad}/** ${one} */\n`;
};
const schemaRef = (ref) => `Schemas[${JSON.stringify(ref.split("/").pop())}]`;

function type(s, pad) {
  if (!s || typeof s !== "object") return "unknown";
  let t;
  if (s.$ref) t = schemaRef(s.$ref);
  else if (s.oneOf || s.anyOf)
    t = (s.oneOf || s.anyOf).map((x) => paren(type(x, pad), "&")).join(" | ");
  else if (s.allOf) t = s.allOf.map((x) => paren(type(x, pad), "|&")).join(" & ");
  else if (s.enum) t = s.enum.map((v) => JSON.stringify(v)).join(" | ");
  else if (s.type === "string") t = "string";
  else if (s.type === "integer" || s.type === "number") t = "number";
  else if (s.type === "boolean") t = "boolean";
  else if (s.type === "array") t = `Array<${type(s.items, pad)}>`;
  else if (s.properties) t = object(s, pad);
  else if (s.additionalProperties && typeof s.additionalProperties === "object")
    t = `{ [key: string]: ${type(s.additionalProperties, pad)} }`;
  else if (s.type === "object") t = "{ [key: string]: unknown }";
  else t = "unknown";
  return s.nullable && t !== "unknown" ? `${t} | null` : t;
}

const paren = (t, ops) => ([...ops].some((o) => t.includes(` ${o} `)) ? `(${t})` : t);

function object(s, pad) {
  const required = new Set(s.required || []);
  const inner = `${pad}  `;
  const keys = Object.keys(s.properties).sort();
  if (keys.length === 0) return "{ [key: string]: unknown }";
  const body = keys
    .map((k) => {
      const p = s.properties[k];
      const opt = required.has(k) ? "" : "?";
      return `${comment(p?.description, inner)}${inner}${ident(k)}${opt}: ${type(p, inner)};\n`;
    })
    .join("");
  return `{\n${body}${pad}}`;
}

const queryKind = (s) => {
  if (!s) return "string";
  if (s.type === "integer" || s.type === "number") return "number";
  if (s.type === "boolean") return "boolean";
  if (s.type === "array" || s.type === "object" || s.$ref) return "json";
  return "string";
};

/** The generated module for the OpenAPI document text `specText`. */
export function generate(specText) {
  const spec = JSON.parse(specText);
  const ops = [];
  for (const [path, item] of Object.entries(spec.paths)) {
    for (const method of METHODS) {
      const op = item[method];
      // the Op operations: the edge routes and the api.* plumbing are not Ops
      if (!op || !path.startsWith("/api/v1/") || /^(edge|api)\./.test(op.operationId)) continue;
      ops.push({ path, method, op });
    }
  }
  ops.sort((a, b) => (a.op.operationId < b.op.operationId ? -1 : 1));

  const schemas = Object.keys(spec.components?.schemas || {})
    .sort()
    .map((name) => {
      const s = spec.components.schemas[name];
      return `${comment(s.description, "  ")}  ${ident(name)}: ${type(s, "  ")};\n`;
    })
    .join("");

  const entries = [];
  const table = [];
  for (const { path, method, op } of ops) {
    const params = op.parameters || [];
    const body = op.requestBody?.content?.["application/json"]?.schema;
    const input = { type: "object", properties: {}, required: [] };
    for (const p of params) {
      input.properties[p.name] = {
        ...(p.schema || { type: "string" }),
        description: p.description,
      };
      if (p.required) input.required.push(p.name);
    }
    for (const [k, v] of Object.entries(body?.properties || {})) input.properties[k] = v;
    input.required.push(...(body?.required || []));

    const content = op.responses?.["200"]?.content || {};
    const stream = "text/event-stream" in content;
    const output = (content["application/json"] || content["text/event-stream"])?.schema;
    const page = op["x-ket-page"]?.items ?? null;

    const extra =
      (page ? `; page: ${JSON.stringify(page)}` : "") + (stream ? "; stream: true" : "");
    entries.push(
      `${comment(op.summary, "  ")}  ${JSON.stringify(op.operationId)}: {\n` +
        `    input: ${type(input, "    ")};\n` +
        `    output: ${type(output, "    ")}${extra};\n` +
        "  };\n",
    );

    const query = Object.fromEntries(
      params.filter((p) => p.in === "query").map((p) => [p.name, queryKind(p.schema)]),
    );
    const route = {
      method: method.toUpperCase(),
      path,
      pathParams: params.filter((p) => p.in === "path").map((p) => p.name),
      query,
      body: Boolean(body),
      stream,
      page,
      permission: op["x-ket-permission"] ?? null,
      scope: op["x-ket-scope"] ?? null,
      risk: op["x-ket-risk"] ?? null,
      confirm: op["x-ket-confirm"] ?? null,
      dryRun: op["x-ket-dry-run"] === true,
      idempotent: op["x-ket-idempotent"] === true,
      longRunning: op["x-ket-long-running"] === true,
      sensitive: op["x-ket-sensitive"] === true,
      secretOutput: op["x-ket-secret-output"] === true,
      approval: op["x-ket-approval"] === true,
      deprecated: op.deprecated === true,
      sunset: op["x-ket-sunset"] ?? null,
      errors: op["x-ket-errors"] ?? [],
    };
    table.push(`  ${JSON.stringify(op.operationId)}: ${JSON.stringify(route)},\n`);
  }

  return `// Generated by packages/api-client/scripts/generate.mjs from server/priv/openapi/ket.json (OpenAPI ${spec.openapi},
// ${ops.length} Ops). Do not edit: \`pnpm --filter @ket/api generate\` after regenerating the document.

/** The component schemas of the document, by name. */
export interface Schemas {
${schemas}}

/** Every Op of the app API by name (\`operationId\`): its input (path, query and body fields in one object) and output. */
export interface Ops {
${entries.join("")}}

/** How a query value is written: as text, a number, a boolean or JSON text. */
export type QueryKind = "string" | "number" | "boolean" | "json";

/** Where and how an Op is called, plus the Op facts of its \`x-ket-*\` extensions. */
export interface Route {
  readonly method: "GET" | "POST" | "PUT" | "PATCH" | "DELETE";
  /** \`/api/v1/...\` with \`{param}\` placeholders */
  readonly path: string;
  readonly pathParams: readonly string[];
  /** GET/DELETE input fields sent as query params, with how each is written */
  readonly query: Readonly<Record<string, QueryKind>>;
  /** POST/PUT/PATCH: the other input fields are a JSON body */
  readonly body: boolean;
  /** answers \`text/event-stream\` */
  readonly stream: boolean;
  /** list Ops: the output field holding the page's items (\`next\` is the cursor) */
  readonly page: string | null;
  readonly permission: string | null;
  readonly scope: string | null;
  readonly risk: string | null;
  readonly confirm: string | null;
  readonly dryRun: boolean;
  /** a retry with the same input applies nothing twice */
  readonly idempotent: boolean;
  readonly longRunning: boolean;
  /** sudo mode: a dashboard session gets \`403 reauth_required\` unless it re-entered its password lately */
  readonly sensitive: boolean;
  /** the output holds a secret shown once: an \`Idempotency-Key\` retry is a \`conflict\` */
  readonly secretOutput: boolean;
  /** may wait for a second member's approval (\`409 approval_required\`) */
  readonly approval: boolean;
  readonly deprecated: boolean;
  /** the sunset date (\`YYYY-MM-DD\`) of a deprecated Op */
  readonly sunset: string | null;
  /** the \`Ket.Error\` codes the Op can answer */
  readonly errors: readonly string[];
}

/** The route of every Op. */
export const routes: { readonly [N in keyof Ops]: Route } = {
${table.join("")}};
`;
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const text = generate(readFileSync(SPEC, "utf8"));
  if (process.argv.includes("--check")) {
    let current = "";
    try {
      current = readFileSync(OUT, "utf8");
    } catch {}
    if (current !== text) {
      console.error(
        "packages/api-client/src/generated.ts is stale: run `pnpm --filter @ket/api generate`",
      );
      process.exit(1);
    }
    console.log("@ket/api generated.ts is current");
  } else {
    writeFileSync(OUT, text);
    console.log(`wrote ${OUT}`);
  }
}
