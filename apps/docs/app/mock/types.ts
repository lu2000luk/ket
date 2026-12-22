// The mock spec of 30 §8.2: what `scripts/data.mjs` writes to `.data/<version>/mock/` from `ket.json` and the
// reference data, read by the in-browser engine (Web Worker), `check:mock` and the tests.

export type Json = null | boolean | number | string | Json[] | { [k: string]: Json };
export type Obj = Record<string, unknown>;
/** A JSON Schema (OpenAPI 3.0 schemas normalized, refs as `c#/$defs/<Name>`). */
export type Schema = Obj;

export interface MockParam {
  name: string;
  in: "path" | "query";
  required: boolean;
  schema: Schema;
  description?: string;
}

export interface MockExample {
  input: Obj;
  note?: string;
  /** the matching response example (`example<i+1>` of the 200 answer) */
  output?: unknown;
}

export interface MockOp {
  id: string;
  tag: string;
  method: string;
  path: string;
  summary: string;
  permission: string | null;
  scope: "environment" | "project" | "org" | null;
  risk: string;
  confirm: string;
  page: { cursor: string; items: string } | null;
  idempotent: boolean;
  longRunning: boolean;
  dryRun: boolean;
  deprecated: boolean;
  secretOutput: boolean;
  /** `security: []`: answers without a key */
  public: boolean;
  errors: string[];
  params: MockParam[];
  /** the JSON body's schema, or null (no body, or a non-JSON one: `bodyType`) */
  body: Schema | null;
  bodyType: string | null;
  /** the Op's flat input (path, query and body fields in one object), what REST, MCP and scripts validate */
  input: Schema;
  response: Schema | null;
  responseType: string | null;
  examples: MockExample[];
}

export interface MockTag {
  tag: string;
  ops: Record<string, MockOp>;
  /** the components these Ops reach */
  schemas: Record<string, Schema>;
  /** operationId → its validator module (`validators/<name>.js`; a big tag has several) */
  validators: Record<string, string>;
}

export interface MockTool {
  name: string;
  op: string;
  toolset: string;
  core: boolean;
  risk: string;
}

export interface MockIndex {
  version: string;
  /** method, path template, operationId, tag */
  routes: [string, string, string, string][];
  /** error code → HTTP status, meaning, cause and fix (`data/errors.json`) */
  errors: Record<string, { status: number; meaning: string; cause?: string; fix?: Obj }>;
  tools: MockTool[];
  toolsets: string[];
  /** the ids the examples use: the mock's own org, project and environment */
  defaults: { org: string; project: string; env: string };
  mcp: {
    server_info: Obj;
    protocol_versions: string[];
    resources: Obj[];
    resource_templates: Obj[];
    prompts: Obj[];
  };
}

/** One compiled request validator (Ajv standalone): `errors` after a failed call. */
export type Validate = ((data: unknown) => boolean) & {
  errors?: { instancePath: string; keyword: string; params: Obj; message?: string }[] | null;
};
