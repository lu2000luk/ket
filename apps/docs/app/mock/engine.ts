// The mock engine (30 §8.1–§8.3): answers REST requests and Op calls the way Ket's `KetWeb.OpsRouter` and
// `Ket.Ops.run/4` do, from the version's own mock spec, entirely in memory. Routing (a literal segment wins over a
// parameter), auth with the mock keys, input assembly and query casting, validation in Ket's `invalid_input`
// problem shape, `Idempotency-Key` replay, the confirm gate for agents, dry runs, the error picker, then the
// answer: the stateful store, else the best-matching example, else a deterministic schema sample.
import { prng, typeId } from "./ids.ts";
import { sample, sampleCtx } from "./sample.ts";
import { isObj, mainType, resolve } from "./schema.ts";
import { fitTo, type Resource, resources, type StoreState, storeAnswer, verbOf } from "./store.ts";
import type { MockIndex, MockOp, MockTag, Obj, Schema, Validate } from "./types.ts";

export type Actor =
  | { kind: "sk"; env: string }
  | { kind: "member" }
  | { kind: "agent" }
  | { kind: "public" };

/** The keys the mock knows (the REST panel's choices; code samples show placeholders instead). */
export const MOCK_KEYS = {
  ket_sk_mock: "Secret key",
  ket_sk_mock_other_env: "Secret key, other environment",
  ket_pat_mock: "Member token",
} as const;

export interface EngineState {
  store: StoreState;
  /** `<token> <Idempotency-Key>` → the stored answer */
  idem: Record<
    string,
    { digest: string; status: number; headers: Record<string, string>; body: unknown }
  >;
}

export interface EngineDeps {
  index: MockIndex;
  tag: (name: string) => Promise<MockTag>;
  /** a validator module by name (`MockTag.validators`) */
  validators: (module: string) => Promise<Record<string, Validate>>;
  now?: () => number;
  seed?: number;
  state?: EngineState;
}

export interface RestRequest {
  method: string;
  /** path and query, e.g. `/api/v1/environments/env_…/flags?limit=5` */
  url: string;
  headers?: Record<string, string>;
  body?: string;
}

export interface Simulate {
  /** answer with this error code of the Op's `x-ket-errors` */
  error?: string;
  /** simulated latency in ms (the worker waits; the engine only reports it) */
  latency?: number;
}

export interface MockResponse {
  status: number;
  headers: Record<string, string>;
  body: unknown;
  op: string | null;
  latency: number;
}

export interface Problem {
  type: string;
  title: string;
  status: number;
  code: string;
  /** why it happened and how to fix it */
  cause?: string;
  fix?: Obj;
  details: Obj;
  request_id?: string;
}

export interface CallOptions {
  actor: Actor;
  /** a human approved this call (MCP confirmation flow) */
  confirmed?: boolean;
  error?: string;
}

export type CallResult =
  | { ok: true; output: unknown; status: number; contentType: string }
  | { ok: false; error: Problem };

interface Route {
  method: string;
  re: RegExp;
  names: string[];
  literal: string;
  op: string;
  tag: string;
}

const NO_BODY = new Set(["GET", "DELETE", "HEAD"]);
const PROBLEM = "application/problem+json";

export function createEngine(deps: EngineDeps) {
  const { index } = deps;
  const now = deps.now ?? (() => Date.now());
  const rand = prng(deps.seed ?? 1);
  let state: EngineState = deps.state ?? { store: { lists: {} }, idem: {} };
  const tags = new Map<string, Promise<MockTag>>();
  const modules = new Map<string, Promise<Record<string, Validate>>>();
  const res = new Map<string, Map<string, Resource>>();
  const routes: Route[] = index.routes.map(([method, path, op, tag]) => {
    const names: string[] = [];
    const plain = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const segs = path.split("/").map((s) => {
      // a parameter may carry a literal suffix: `{token}.json`
      const m = /^\{(\w+)\}(.*)$/.exec(s);
      if (!m) return plain(s);
      names.push(m[1]);
      return `([^/]+)${plain(m[2])}`;
    });
    // literal segments first, then a parameter with a suffix: /flags/archived beats /flags/{key}
    const literal = path
      .split("/")
      .map((s) => (!s.startsWith("{") ? "2" : s.endsWith("}") ? "0" : "1"))
      .join("");
    return { method, re: new RegExp(`^${segs.join("/")}$`), names, literal, op, tag };
  });
  const byOp = new Map(routes.map((r) => [r.op, r]));

  const loadTag = (name: string) => {
    let t = tags.get(name);
    if (!t) {
      t = deps.tag(name);
      tags.set(name, t);
    }
    return t;
  };
  async function opSpec(id: string): Promise<{ op: MockOp; tag: MockTag }> {
    const r = byOp.get(id);
    if (!r) throw new Error(`unknown Op ${id}`);
    const tag = await loadTag(r.tag);
    return { op: tag.ops[id], tag };
  }
  async function validator(tag: MockTag, id: string): Promise<Validate | null> {
    const name = tag.validators[id];
    if (!name) return null;
    let m = modules.get(name);
    if (!m) {
      m = deps.validators(name);
      modules.set(name, m);
    }
    return (await m)[id] ?? null;
  }
  const resourcesOf = (tag: MockTag) => {
    let r = res.get(tag.tag);
    if (!r) {
      r = resources(tag);
      res.set(tag.tag, r);
    }
    return r;
  };

  const requestId = () => typeId("req", now(), rand);
  const problem = (code: string, title: string, details: Obj = {}): Problem => {
    const { status = 500, cause, fix } = index.errors[code] ?? {};
    return {
      type: `urn:ket:error:${code}`,
      title,
      status,
      code,
      ...(cause && fix ? { cause, fix } : {}),
      details,
    };
  };
  const meaning = (code: string) => (index.errors[code]?.meaning ?? code).replace(/`/g, "");

  /** The error picker's answer: exactly the documented code, with the details Ket puts on it. */
  function simulated(op: MockOp, code: string): Problem {
    const details: Obj = {};
    if (code === "invalid_input") {
      const req = (op.input.required as string[] | undefined)?.[0];
      details.errors = [{ path: `/${req ?? "input"}`, message: "is required" }];
    } else if (code === "confirmation_required") details.confirm = confirmDetails(op, {});
    else if (code === "forbidden" && op.permission) details.permission = op.permission;
    return problem(code, meaning(code), details);
  }

  function confirmDetails(op: MockOp, input: Obj): Obj {
    return {
      policy: op.risk === "egress" || op.risk === "irreversible" ? "url" : "form",
      op: op.id,
      risk: op.risk,
      org_id: index.defaults.org,
      project_id: input.project_id ?? index.defaults.project,
      env_id: op.scope === "environment" ? (input.env_id ?? null) : null,
    };
  }

  // 07 §4.7: what the confirm gate asks of a model; the mock's environment is not a production one
  function confirmNeeded(op: MockOp): boolean {
    if (op.confirm === "always" || ["destructive", "egress", "irreversible"].includes(op.risk))
      return true;
    const production = op.scope !== "environment";
    return production && (op.risk === "write" || op.confirm === "production");
  }

  /** Validation → Ket's `invalid_input` details (`errors: [{path, message}]`), or null when valid. */
  async function invalid(tag: MockTag, op: MockOp, input: Obj): Promise<Problem | null> {
    const v = await validator(tag, op.id);
    if (!v || v(input)) return null;
    const errors = (v.errors ?? []).map((e) => {
      const p = e.params as Obj;
      if (e.keyword === "required")
        return { path: `${e.instancePath}/${p.missingProperty}`, message: "is required" };
      if (e.keyword === "additionalProperties")
        return {
          path: `${e.instancePath}/${p.additionalProperty}`,
          message: "is not a known field",
        };
      return { path: e.instancePath || "/", message: e.message ?? message(e.keyword, p) };
    });
    return problem("invalid_input", `invalid input for ${op.id}`, { errors });
  }

  async function answer(tag: MockTag, op: MockOp, input: Obj, dry: boolean): Promise<CallResult> {
    const env = {
      state: state.store,
      schemas: tag.schemas,
      ctx: sampleCtx(op.id, tag.schemas),
      now,
      rand,
    };
    const type = op.responseType ?? "application/json";
    if (type !== "application/json")
      return { ok: true, output: textSample(type, op), status: 200, contentType: type };
    let output: unknown;
    let done = false;
    const v = verbOf(op.id);
    const resource = v && resourcesOf(tag).get(v.resource);
    if (v && resource) {
      const a = storeAnswer(resource, v.verb, op, input, env, !dry);
      if (a && !a.ok) return { ok: false, error: problem(a.code, a.message, a.details) };
      if (a) {
        output = a.output;
        done = true;
      }
    }
    if (!done) {
      const ex = bestExample(op, input);
      output = ex ? structuredClone(ex.output) : sample(op.response ?? {}, env.ctx);
    }
    if (op.response) output = fitTo(output, op.response, op.examples[0]?.output, env);
    return { ok: true, output, status: 200, contentType: type };
  }

  /** Runs an Op for an actor: validation, simulated error, confirm gate, answer. */
  async function run(op: MockOp, tag: MockTag, input: Obj, o: CallOptions): Promise<CallResult> {
    if (o.error) return { ok: false, error: simulated(op, o.error) };
    const bad = await invalid(tag, op, input);
    if (bad) return { ok: false, error: bad };
    if (o.actor.kind === "sk") {
      if (op.scope === "org")
        return {
          ok: false,
          error: problem("forbidden", `a secret key cannot call ${op.id}`, {
            permission: op.permission,
          }),
        };
      if (
        op.scope === "environment" &&
        typeof input.env_id === "string" &&
        input.env_id !== o.actor.env
      )
        return {
          ok: false,
          error: problem("forbidden", "this key belongs to another environment", {
            env_id: input.env_id,
          }),
        };
    }
    const dry = op.dryRun && input.dry_run === true;
    if (o.actor.kind === "agent" && !o.confirmed && !dry && confirmNeeded(op))
      return {
        ok: false,
        error: problem("confirmation_required", `${op.id} needs a human approval`, {
          confirm: confirmDetails(op, input),
        }),
      };
    return answer(tag, op, input, dry);
  }

  function match(method: string, path: string): { route: Route; params: Obj } | "method" | null {
    const hits = routes.filter((r) => r.re.test(path));
    const same = hits
      .filter((r) => r.method === method)
      .sort((a, b) => b.literal.localeCompare(a.literal));
    const r = same[0];
    if (!r) return hits.length ? "method" : null;
    const m = r.re.exec(path) as RegExpExecArray;
    const params: Obj = {};
    r.names.forEach((n, i) => {
      try {
        params[n] = decodeURIComponent(m[i + 1]);
      } catch {
        params[n] = m[i + 1];
      }
    });
    return { route: r, params };
  }

  async function rest(req: RestRequest, sim: Simulate = {}): Promise<MockResponse> {
    const latency = Math.max(0, Math.min(10_000, sim.latency ?? 0));
    const headers = lower(req.headers ?? {});
    const rid = requestId();
    const clientRid = headers["x-request-id"];
    const base: Record<string, string> = {
      "ket-request-id": rid,
      "x-request-id": clientRid && /^[A-Za-z0-9._:-]{1,128}$/.test(clientRid) ? clientRid : rid,
      "ratelimit-limit": "100",
      "ratelimit-remaining": "99",
      "ratelimit-reset": "1",
    };
    const send = (
      status: number,
      body: unknown,
      op: string | null,
      extra: Record<string, string> = {},
      type = "application/json",
    ): MockResponse => ({
      status,
      headers: { "content-type": type, ...base, ...extra },
      body,
      op,
      latency,
    });
    const fail = (p: Problem, op: string | null, extra: Record<string, string> = {}) =>
      send(p.status, { ...p, request_id: rid }, op, extra, PROBLEM);

    const url = new URL(req.url, "http://mock.invalid");
    const method = req.method.toUpperCase();
    const hit = match(method, url.pathname);
    if (hit === null) return fail(problem("not_found", `no route ${method} ${url.pathname}`), null);
    if (hit === "method")
      return fail(problem("method_not_allowed", `${method} is not allowed here`), null);
    const { op, tag } = await opSpec(hit.route.op);
    const extra: Record<string, string> = op.deprecated ? { deprecation: "@1767225600" } : {};

    // auth (08 §3.1): a mock key, or nothing for the public routes
    let actor: Actor = { kind: "public" };
    if (!op.public) {
      const token = /^Bearer\s+(\S+)$/i.exec(headers.authorization ?? "")?.[1];
      if (!token)
        return fail(problem("unauthenticated", "missing or unusable credentials"), op.id, extra);
      if (token === "ket_pat_mock") actor = { kind: "member" };
      else if (token === "ket_sk_mock") actor = { kind: "sk", env: index.defaults.env };
      else if (token === "ket_sk_mock_other_env")
        actor = { kind: "sk", env: "env_7zzzzzzzzzzzzzzzzzzzzzzzzz" };
      else return fail(problem("unauthenticated", "unknown key"), op.id, extra);
    }

    // input: path params plus the query (GET/DELETE) or the JSON object body
    // path params are cast like the query (an integer id arrives as text)
    let input: Obj = castParams(hit.params, op, tag.schemas);
    if (NO_BODY.has(method)) {
      Object.assign(input, castQuery(url.searchParams, op, tag.schemas));
    } else if (op.bodyType === "application/json" || (op.bodyType === null && req.body)) {
      let body: unknown = {};
      if (req.body?.trim()) {
        try {
          body = JSON.parse(req.body);
        } catch {
          return fail(
            problem("invalid_input", "the body is not valid JSON", {
              errors: [{ path: "/", message: "invalid JSON" }],
            }),
            op.id,
            extra,
          );
        }
      }
      if (!isObj(body))
        return fail(
          problem("invalid_input", "the body must be a JSON object", {
            errors: [{ path: "/", message: "must be object" }],
          }),
          op.id,
          extra,
        );
      input = { ...body, ...input };
    }

    // Idempotency-Key (08 §3.4): same key and request replays, another request is a conflict
    const key = NO_BODY.has(method) ? undefined : headers["idempotency-key"];
    const slot = key ? `${headers.authorization ?? ""} ${key}` : null;
    const digest = slot ? `${op.id} ${canonical(input)}` : "";
    if (slot) {
      if (!/^[\x20-\x7e]{1,255}$/.test(key as string))
        return fail(
          problem("invalid_input", "Idempotency-Key must be 1 to 255 printable characters", {
            errors: [{ path: "/idempotency-key", message: "invalid" }],
          }),
          op.id,
          extra,
        );
      const prev = state.idem[slot];
      if (prev) {
        if (prev.digest !== digest || (op.secretOutput && prev.status < 300))
          return fail(
            problem("conflict", "this Idempotency-Key was already used for a different request"),
            op.id,
            extra,
          );
        return {
          status: prev.status,
          headers: { ...prev.headers, ...base, "idempotent-replayed": "true" },
          body: prev.body,
          op: op.id,
          latency,
        };
      }
    }

    const result = await run(op, tag, input, { actor, error: sim.error });
    const extraErr = result.ok
      ? extra
      : result.error.code === "rate_limited"
        ? { ...extra, "retry-after": "1" }
        : extra;
    const out = result.ok
      ? send(result.status, result.output, op.id, extra, result.contentType)
      : fail(result.error, op.id, extraErr);
    // transient answers release the key; a secret shown once is never stored (its retry is a conflict)
    if (slot && out.status < 500 && out.status !== 429 && out.status !== 408)
      state.idem[slot] = {
        digest,
        status: out.status,
        headers: out.headers,
        body: op.secretOutput ? null : out.body,
      };
    return out;
  }

  /** An Op call by name with a flat input (MCP tools, script bridge). */
  async function call(id: string, input: Obj, o: CallOptions): Promise<CallResult> {
    if (!byOp.has(id)) return { ok: false, error: problem("not_found", `no Op ${id}`) };
    const { op, tag } = await opSpec(id);
    return run(op, tag, input, o);
  }

  return {
    index,
    rest,
    call,
    opSpec,
    /** the REST route of an Op (method and path template) */
    route: (id: string) => byOp.get(id) ?? null,
    state: () => state,
    reset() {
      state = { store: { lists: {} }, idem: {} };
    },
  };
}

export type Engine = ReturnType<typeof createEngine>;

function lower(h: Record<string, string>): Record<string, string> {
  return Object.fromEntries(Object.entries(h).map(([k, v]) => [k.toLowerCase(), v]));
}

/** Path params cast by the Op's input schema. */
function castParams(
  params: Record<string, unknown>,
  op: MockOp,
  schemas: Record<string, Schema>,
): Obj {
  const props = (op.input.properties ?? {}) as Record<string, Schema>;
  return Object.fromEntries(
    Object.entries(params).map(([k, v]) => [
      k,
      castValue(String(v), resolve(props[k], schemas), schemas),
    ]),
  );
}

/** Query strings cast by the Op's input schema: numbers, booleans, arrays (JSON text or comma list), objects. */
export function castQuery(q: URLSearchParams, op: MockOp, schemas: Record<string, Schema>): Obj {
  const props = (op.input.properties ?? {}) as Record<string, Schema>;
  const out: Obj = {};
  for (const [k, raw] of q) out[k] = castValue(raw, resolve(props[k], schemas), schemas);
  return out;
}

export function castValue(raw: string, s: Schema, schemas: Record<string, Schema>): unknown {
  const t = mainType(s);
  if (raw === "null" && Array.isArray(s.type) && s.type.includes("null")) return null;
  if (t === "integer" || t === "number")
    return raw.trim() !== "" && Number.isFinite(Number(raw)) ? Number(raw) : raw;
  if (t === "boolean") return raw === "true" ? true : raw === "false" ? false : raw;
  if (t === "array") {
    if (raw.trim().startsWith("["))
      try {
        return JSON.parse(raw);
      } catch {
        return raw;
      }
    const item = resolve(s.items as Schema, schemas);
    return raw === "" ? [] : raw.split(",").map((x) => castValue(x, item, schemas));
  }
  if (t === "object")
    try {
      return JSON.parse(raw);
    } catch {
      return raw;
    }
  return raw;
}

/** The example whose input matches `input` best (equal fields count, different ones count against); ties: first. */
export function bestExample(op: MockOp, input: Obj) {
  let best: (typeof op.examples)[number] | null = null;
  let score = Number.NEGATIVE_INFINITY;
  for (const ex of op.examples) {
    if (!("output" in ex)) continue;
    let s = 0;
    for (const [k, v] of Object.entries(input))
      if (k in ex.input) s += canonical(ex.input[k]) === canonical(v) ? 2 : -1;
    for (const k of Object.keys(ex.input)) if (!(k in input)) s -= 1;
    if (s > score) {
      score = s;
      best = ex;
    }
  }
  return best;
}

/** JSON with sorted keys (Ket's encoder sorts small maps; digests and MCP text use it). */
export function canonical(v: unknown): string {
  return JSON.stringify(v, (_k, x) =>
    isObj(x)
      ? Object.fromEntries(
          Object.keys(x)
            .sort()
            .map((k) => [k, x[k]]),
        )
      : x,
  );
}

function message(keyword: string, p: Obj): string {
  switch (keyword) {
    case "type":
      return `must be ${p.type}`;
    case "enum":
      return `must be one of ${(p.allowedValues as unknown[]).map((v) => JSON.stringify(v)).join(", ")}`;
    case "format":
      return `must be a valid ${p.format}`;
    case "minLength":
      return `must be at least ${p.limit} characters`;
    case "maxLength":
      return `must be at most ${p.limit} characters`;
    case "minimum":
    case "exclusiveMinimum":
      return `must be ${p.comparison} ${p.limit}`;
    case "maximum":
    case "exclusiveMaximum":
      return `must be ${p.comparison} ${p.limit}`;
    case "minItems":
      return `must have at least ${p.limit} items`;
    case "maxItems":
      return `must have at most ${p.limit} items`;
    case "pattern":
      return `must match ${p.pattern}`;
    case "uniqueItems":
      return "must not have duplicate items";
    default:
      return `is invalid (${keyword})`;
  }
}

function textSample(type: string, op: MockOp): string {
  if (type === "text/event-stream") return `event: ${op.id.split(".").pop()}\ndata: {}\n\n`;
  if (type === "text/html") return "<!doctype html><title>Ket</title>";
  if (type.startsWith("text/")) return "ok";
  return "";
}
