// The part of Ket's REST API that the n8n nodes and the Activepieces piece use, for their tests. Every request must fit
// server/priv/openapi/ket.json (path, query, body); external scripts keep their state and are delivered signed.
import { createHmac, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";

const openapi = JSON.parse(
  readFileSync(new URL("../../server/priv/openapi/ket.json", import.meta.url), "utf8"),
);
const routes = Object.entries(openapi.paths).flatMap(([path, item]) =>
  Object.entries(item)
    .filter(([, op]) => op.operationId)
    .map(([method, op]) => ({
      method: method.toUpperCase(),
      names: [...path.matchAll(/\{(\w+)\}/g)].map((m) => m[1]),
      re: new RegExp(`^${path.replace(/\{\w+\}/g, "([^/]+)")}$`),
      op,
    }))
    // a fixed segment wins over a parameter
    .sort((a, b) => a.names.length - b.names.length),
);
routes.sort((a, b) => a.names.length - b.names.length);

const TYPES = {
  object: (v) => typeof v === "object" && v !== null && !Array.isArray(v),
  array: Array.isArray,
  string: (v) => typeof v === "string",
  number: (v) => typeof v === "number",
  integer: Number.isInteger,
  boolean: (v) => typeof v === "boolean",
};

/** What is wrong with `v`, as `path: message` lines. */
function errors(schema, v, at = "") {
  if (schema?.$ref) return errors(openapi.components.schemas[schema.$ref.split("/").pop()], v, at);
  if (!schema || (v === null && schema.nullable)) return [];
  if (schema.type && !TYPES[schema.type](v)) return [`${at || "/"}: not of type ${schema.type}`];
  if (schema.enum && !schema.enum.includes(v)) return [`${at}: not one of ${schema.enum}`];
  if (schema.maximum !== undefined && v > schema.maximum) return [`${at}: above ${schema.maximum}`];
  if (schema.format === "date-time" && Number.isNaN(Date.parse(v))) return [`${at}: not a time`];
  if (schema.type === "array") return v.flatMap((x, i) => errors(schema.items, x, `${at}/${i}`));
  if (schema.type !== "object") return [];
  const missing = (schema.required ?? []).filter((k) => !(k in v));
  return [
    ...missing.map((k) => `${at}/${k}: is required`),
    ...Object.entries(v).flatMap(([k, x]) => {
      const s = schema.properties?.[k];
      if (s) return errors(s, x, `${at}/${k}`);
      return schema.additionalProperties === false ? [`${at}/${k}: is unknown`] : [];
    }),
  ];
}

const problem = (status, code, title, details = {}, fix = { text: "Fix it." }) => ({
  status,
  body: { type: `urn:ket:error:${code}`, title, status, code, cause: "", fix, details },
});

export const KEY = "ket_sk_test";
export const SECRET = "0123456789abcdef0123456789abcdef";

const HOOKS = [
  ["events.trigger", true, "events.trigger.background", "async"],
  ["crash.issueCreated", false, "crash.issueCreated.background", "async"],
  ["schedules.cron", true, "schedules.cron", "async"],
  ["journeys.node", true, "journeys.node", "reply"],
  ["policies.decide", true, null, null],
].map(([id, keyed, external_id, external_mode]) => ({
  id,
  keyed,
  external_id,
  external_mode,
  fires: `when ${id} fires`,
}));

export async function startFakeKet() {
  const calls = [];
  const scripts = new Map();
  const integrations = new Map();
  const deployed = new Map();
  /** answers a test puts in: operation id -> {status, body} */
  const answers = new Map();
  let events = [];

  function sign(secret, id, body, ts = Math.floor(Date.now() / 1000)) {
    const key = secret.startsWith("whsec_") ? Buffer.from(secret.slice(6), "base64") : secret;
    const mac = createHmac("sha256", key).update(`${id}.${ts}.${body}`).digest("base64");
    return {
      "webhook-id": id,
      "webhook-timestamp": String(ts),
      "webhook-signature": `v1,${mac}`,
    };
  }

  function envelope(script, hook, ctx, extra = {}) {
    return JSON.stringify({
      type: "ket.hook.invoke",
      timestamp: new Date().toISOString(),
      data: {
        invocation_id: "inv_1",
        attempt: 1,
        hook,
        script: { slug: script?.slug, version: 1 },
        ctx,
        ctx_truncated: false,
        ctx_url: null,
        ...extra,
      },
    });
  }

  /** One signed call of the script's tool, as Ket sends it. */
  async function deliver(script, file, hook, ctx, { testUrl = false, extra } = {}) {
    const { external } = JSON.parse(file);
    const install = integrations.get(external.integration);
    let url = external.path
      ? `${install.config.base_url}/webhook${testUrl ? "-test" : ""}/${external.path}`
      : external.url;
    if (external.url && external.mode === "reply") url += "/sync";
    const body = envelope(script, hook, ctx, extra);
    const headers = { "content-type": "application/json", "ket-hook": hook };
    const signed = sign(install.credentials.signing_secret, "inv_delivery", body);
    return fetch(url, { method: "POST", headers: { ...headers, ...signed }, body });
  }

  const scriptBy = (id) => [...scripts.values()].find((s) => s.id === id || s.slug === id);
  const none = (what) => problem(404, "not_found", `no such ${what}`);
  const handlers = {
    "scripts.hooks_catalog": () => ({ grammar: "", hooks: HOOKS }),
    "integrations.get": (p) => integrations.get(p.id) ?? none("integration"),
    "integrations.create": (_p, b) => {
      if (integrations.has(b.name)) return problem(409, "conflict", "the name is taken");
      integrations.set(b.name, { id: "int_1", ...b });
      return integrations.get(b.name);
    },
    "scripts.get": (p) => scriptBy(p.id) ?? none("script"),
    "scripts.create": (_p, b) => {
      const s = { id: `scr_${scripts.size + 1}`, ...b };
      scripts.set(s.id, s);
      return s;
    },
    "scripts.delete": (p) => {
      const s = scriptBy(p.id);
      if (!s) return none("script");
      scripts.delete(s.id);
      deployed.delete(s.id);
      return s;
    },
    "script_versions.create": (p, b) => {
      const s = scriptBy(p.script_id);
      s.versions = [...(s.versions ?? []), b.files["ket.external.json"]];
      return { id: `scv_${s.id}_${s.versions.length}`, status: "ready", diagnostics: [] };
    },
    "scripts.deploy": (p, b) => {
      deployed.set(p.script_id, b.version_id);
      return { ready: true, deployment: { id: "dpl_1" }, deploy_request: null };
    },
    "events.list": () => ({ events, next: null }),
    "scripts.test": async (_p, b) => {
      const s = scriptBy(b.version_id.split("_").slice(1, 3).join("_"));
      const ctx = b.fixture ?? { event: { name: "from", id: b.from.event_id } };
      const res = await deliver(s, s.versions.at(-1), b.hook, ctx, {
        testUrl: b.test_url === true,
        extra: { test: true },
      });
      const error = res.ok ? null : { name: `status_${res.status}`, message: await res.text() };
      return { status: res.ok ? "ok" : "error", error };
    },
  };

  const server = createServer(async (req, res) => {
    const answer = (status, body) => {
      res.writeHead(status, { "content-type": "application/json" });
      res.end(JSON.stringify(body));
    };
    const url = new URL(req.url, "http://ket");
    if (url.pathname.startsWith("/ctx/")) return answer(200, { whole: true });
    let text = "";
    for await (const chunk of req) text += chunk;
    const route = routes.find((r) => r.method === req.method && r.re.test(url.pathname));
    if (!route) return answer(404, none(`route ${req.method} ${url.pathname}`).body);
    const values = route.re.exec(url.pathname).slice(1).map(decodeURIComponent);
    const params = Object.fromEntries(route.names.map((n, i) => [n, values[i]]));
    const id = route.op.operationId;
    const body = text ? JSON.parse(text) : {};
    const schema = route.op.requestBody?.content["application/json"].schema;
    const known = route.op.parameters.filter((p) => p.in === "query").map((p) => p.name);
    const wrong = [
      ...(schema ? errors(schema, body) : []),
      ...[...url.searchParams.keys()]
        .filter((k) => !known.includes(k))
        .map((k) => `?${k}: unknown`),
      ...values.filter((v) => !v || v === "undefined").map(() => "/path: an empty parameter"),
    ];
    calls.push({ id, params, query: Object.fromEntries(url.searchParams), body, wrong });
    if (req.headers.authorization !== `Bearer ${KEY}`) {
      const p = problem(401, "unauthenticated", "the key is not valid");
      return answer(p.status, p.body);
    }
    if (wrong.length > 0) {
      const p = problem(400, "invalid_input", "invalid input", {
        errors: wrong.map((w) => ({ path: w.split(": ")[0], message: w.split(": ")[1] })),
      });
      return answer(p.status, p.body);
    }
    const out = answers.get(id) ?? (await handlers[id]?.(params, body)) ?? {};
    if (typeof out.status === "number" && out.body) return answer(out.status, out.body);
    answer(200, out);
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));

  return {
    url: `http://127.0.0.1:${server.address().port}`,
    calls,
    scripts,
    integrations,
    deployed,
    answers,
    problem,
    sign,
    envelope,
    setEvents: (list) => {
      events = list;
    },
    /** Fires `hook` at the deployed script, like a real event. */
    fire: (hook, ctx, opts) => {
      const [script] = [...scripts.values()].filter((s) => deployed.has(s.id));
      return deliver(script, script.versions.at(-1), hook, ctx, opts);
    },
    ids: { orgId: "org_1", projectId: "prj_1", envId: "env_1" },
    close: () => new Promise((r) => server.close(r)),
    uuid: randomUUID,
  };
}
