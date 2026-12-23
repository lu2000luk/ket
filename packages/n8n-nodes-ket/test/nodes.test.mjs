// The built package (npm run build first) against a fake Ket that checks every request with ket.json.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { after, before, beforeEach, describe, test } from "node:test";
import { KEY, SECRET, startFakeKet } from "../../../scripts/automation-nodes/fake-ket.mjs";

const require = createRequire(import.meta.url);
const { Ket } = require("../dist/nodes/Ket/Ket.node.js");
const { KetTrigger } = require("../dist/nodes/KetTrigger/KetTrigger.node.js");
const { KetApi } = require("../dist/credentials/KetApi.credentials.js");

let ket;
before(async () => {
  ket = await startFakeKet();
});
after(() => ket.close());
beforeEach(() => {
  ket.calls.length = 0;
  for (const m of [ket.scripts, ket.integrations, ket.deployed, ket.answers]) m.clear();
  ket.setEvents([]);
});
const credentials = () => ({
  url: `${ket.url}/`,
  apiKey: KEY,
  signingSecret: SECRET,
  ...ket.ids,
});

// --- the declarative node ----------------------------------------------------------------------------------------

/** n8n's `=…{{ js }}…`: one expression keeps its type, several make a string. */
function evaluate(value, vars) {
  if (Array.isArray(value)) return value.map((v) => evaluate(v, vars));
  if (typeof value === "object" && value !== null)
    return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, evaluate(v, vars)]));
  if (typeof value !== "string" || value[0] !== "=") return value;
  const js = (code) =>
    new Function(...Object.keys(vars), `return (${code})`)(...Object.values(vars));
  const only = /^=\{\{((?:(?!\}\}).)*)\}\}$/s.exec(value);
  return only ? js(only[1]) : value.slice(1).replace(/\{\{(.*?)\}\}/gs, (_, code) => js(code));
}

function put(target, path, value) {
  const keys = path.split(/[.[\]]+/).filter(Boolean);
  let at = target;
  keys.forEach((k, i) => {
    if (i === keys.length - 1) at[k] = value;
    else at = at[k] ??= /^\d+$/.test(keys[i + 1]) ? [] : {};
  });
}

const { description } = new Ket();
const shown = (p, params) =>
  Object.entries(p.displayOptions?.show ?? {}).every(([k, v]) => v.includes(params[k]));

/** What n8n's RoutingNode sends for `params`. */
async function execute(params) {
  const $credentials = credentials();
  const request = { method: "GET", url: "", qs: {}, body: {} };
  let root;
  const apply = (routing, $value) => {
    const vars = { $credentials, $parameter: params, $value };
    for (const [k, v] of Object.entries(routing?.request ?? {})) request[k] = evaluate(v, vars);
    if (routing?.send) {
      const value = routing.send.value ? evaluate(routing.send.value, vars) : $value;
      put(routing.send.type === "body" ? request.body : request.qs, routing.send.property, value);
    }
    root ??= routing?.output?.postReceive?.[0].properties.property;
  };
  for (const p of description.properties.filter((p) => shown(p, params))) {
    const value = params[p.name] ?? p.default;
    if (p.name === "operation") apply(p.options.find((o) => o.value === value).routing);
    else if (p.type === "collection")
      for (const o of p.options) if (o.name in value) apply(o.routing, value[o.name]);
    if (p.type !== "collection") apply(p.routing, value);
  }
  const base = evaluate(description.requestDefaults.baseURL, { $credentials });
  const { authenticate } = new KetApi();
  const headers = {
    "content-type": "application/json",
    authorization: evaluate(authenticate.properties.headers.Authorization, { $credentials }),
  };
  const query = new URLSearchParams(request.qs).toString();
  const res = await fetch(`${base}${request.url}?${query}`, {
    method: request.method,
    headers,
    body: ["GET", "DELETE"].includes(request.method) ? undefined : JSON.stringify(request.body),
  });
  return { status: res.status, body: await res.json(), root };
}

const sample = (p) => {
  if (p.type === "json") return p.name === "unset" ? '["plan"]' : '{"plan":"pro"}';
  if (p.type === "number") return p.default || 7;
  if (p.type === "boolean") return p.default;
  if (p.type === "dateTime") return "2026-11-30T10:00:00";
  if (p.type === "options" && p.options) return p.options[0].value;
  return `a b/${p.name}`;
};

test("every operation fits the API, with only the required fields and with all of them", async () => {
  const operations = description.properties.filter((p) => p.name === "operation");
  let count = 0;
  for (const list of operations) {
    const [resource] = list.displayOptions.show.resource;
    for (const { value: operation } of list.options) {
      const params = { resource, operation };
      const fields = description.properties.filter(
        (p) => shown(p, params) && !["resource", "operation"].includes(p.name),
      );
      for (const p of fields) if (p.type !== "collection") params[p.name] = sample(p);
      const more = fields.find((p) => p.type === "collection");
      const all = Object.fromEntries((more?.options ?? []).map((o) => [o.name, sample(o)]));
      for (const additionalFields of [{}, all]) {
        const { status, body } = await execute({ ...params, additionalFields });
        assert.equal(status, 200, `${resource}.${operation}: ${JSON.stringify(body)}`);
        count++;
      }
    }
  }
  assert.equal(count, 42);
});

test("values reach the request where Ket wants them", async () => {
  await execute({
    resource: "event",
    operation: "capture",
    event: "order_paid",
    appUserId: "u 1",
    additionalFields: { properties: '{"total":42}' },
  });
  await execute({ resource: "user", operation: "identify", appUserId: "u1", additionalFields: {} });
  await execute({
    resource: "store",
    operation: "set",
    userId: "usr_1",
    key: "a/b",
    value: '"gold"',
    additionalFields: {},
  });
  await execute({ resource: "incident", operation: "resolve", incidentId: "inc_1" });
  const [capture, identify, set, resolve] = ket.calls;
  assert.deepEqual(capture.body, {
    events: [{ event: "order_paid", app_user_id: "u 1", properties: { total: 42 } }],
  });
  assert.deepEqual(identify.body, { events: [{ event: "$identify", app_user_id: "u1" }] });
  assert.equal(set.params.key, "a/b");
  assert.deepEqual(set.body, { value: "gold" });
  assert.deepEqual(resolve.body, { project_id: "prj_1", env_id: "env_1" });
  assert.equal(resolve.params.org_id, "org_1");
});

test("the dropdowns load from Ket", async () => {
  const load = description.properties.filter((p) => p.typeOptions?.loadOptions);
  assert.ok(load.length >= 5);
  for (const p of load) {
    const { request } = p.typeOptions.loadOptions.routing;
    const url = evaluate(request.url, { $credentials: credentials() });
    const res = await fetch(`${ket.url}${url}?${new URLSearchParams(request.qs)}`, {
      headers: { authorization: `Bearer ${KEY}` },
    });
    assert.equal(res.status, 200, `${p.name}: ${await res.text()}`);
  }
});

// --- the trigger -------------------------------------------------------------------------------------------------

describe("Ket Trigger", () => {
  const trigger = new KetTrigger();
  const { checkExists, create, delete: remove } = trigger.webhookMethods.default;
  const EVENT = { hook: "events.trigger.background:", key: "order_paid", durable: true };
  let n8n;
  let received;
  let options;

  before(async () => {
    // n8n's webhook server: hands the request to the node, answers 200 unless the node answered
    n8n = createServer(async (req, res) => {
      const chunks = [];
      for await (const c of req) chunks.push(c);
      const rawBody = Buffer.concat(chunks);
      let answer;
      const out = await trigger.webhook.call({
        ...context(),
        getHeaderData: () => req.headers,
        getRequestObject: () => ({ rawBody }),
        getResponseObject: () => ({
          status: (status) => ({
            json: (body) => {
              answer = { status, body };
            },
          }),
        }),
      });
      received.push({ url: req.url, out });
      res.writeHead(answer?.status ?? 200);
      res.end(JSON.stringify(answer?.body ?? { message: "Workflow was started" }));
    });
    await new Promise((r) => n8n.listen(0, "127.0.0.1", r));
  });
  after(() => new Promise((r) => n8n.close(r)));
  beforeEach(() => {
    received = [];
    options = {};
  });

  const base = () => `http://127.0.0.1:${n8n.address().port}`;
  const errors = [];
  const context = (o = {}) => ({
    getNode: () => ({ id: "node-1", name: "Ket Trigger", type: "ketTrigger", typeVersion: 1 }),
    getInstanceId: () => "instance",
    getWorkflow: () => ({ id: "aB3", name: "Orders" }),
    getMode: () => o.mode ?? "trigger",
    getNodeWebhookUrl: () =>
      o.url ?? `${base()}/webhook${o.mode === "manual" ? "-test" : ""}/uuid-1/webhook`,
    getNodeParameter: (name) => (name === "hooks" ? { values: o.hooks ?? [EVENT] } : options),
    getWorkflowStaticData: () => o.state ?? {},
    getCredentials: async () => ({ ...credentials(), ...o.credentials }),
    logger: { warn: (m) => errors.push(m), error: (m) => errors.push(m) },
    helpers: {
      httpRequestWithAuthentication: async (type, r) => {
        assert.equal(type, "ketApi");
        const res = await fetch(r.url, {
          method: r.method,
          headers: { authorization: `Bearer ${KEY}`, "content-type": "application/json" },
          body: r.body && JSON.stringify(r.body),
        });
        return { statusCode: res.status, body: await res.json() };
      },
      httpRequest: async ({ url }) => (await fetch(url)).json(),
      returnJsonArray: (json) => [{ json }],
    },
  });
  // Ket refuses a loopback address for a new integration, so the tests' own is there already
  const install = (over = {}) =>
    ket.integrations.set("n8n", {
      kind: "n8n",
      config: { base_url: base() },
      credentials: { signing_secret: SECRET },
      ...over,
    });

  test("creates, verifies and deletes an external script", async () => {
    install();
    const state = {};
    assert.equal(await checkExists.call(context({ state })), false);
    assert.equal(await create.call(context({ state })), true);

    const [script] = [...ket.scripts.values()];
    assert.match(script.slug, /^n8n-[0-9a-f]{12}$/);
    assert.equal(script.runtime, "external");
    assert.equal(script.name, "n8n: Orders");
    assert.ok(ket.deployed.has(script.id));
    assert.deepEqual(JSON.parse(script.versions[0]), {
      hooks: [{ id: "events.trigger.background:order_paid", durable: true }],
      external: { integration: "n8n", path: "uuid-1/webhook", mode: "async", pii: "masked" },
    });
    assert.equal(await checkExists.call(context({ state })), true);

    // a delivery starts the workflow with the request's data
    const res = await ket.fire("events.trigger.background:order_paid", {
      event: { props: { total: 42 } },
    });
    assert.equal(res.status, 200);
    assert.equal(received[0].url, "/webhook/uuid-1/webhook");
    assert.equal(received[0].out.workflowData[0][0].json.ctx.event.props.total, 42);
    // the signed webhook-id: the same when Ket sends the event again
    assert.equal(received[0].out.workflowData[0][0].json.delivery_id, "inv_delivery");

    // changed settings make a new version of the same script
    const hooks = [EVENT, { hook: "crash.issueCreated.background", durable: false }];
    assert.equal(await checkExists.call(context({ state, hooks })), false);
    await create.call(context({ state, hooks }));
    assert.equal(ket.scripts.size, 1);
    assert.equal(script.versions.length, 2);
    assert.deepEqual(JSON.parse(script.versions[1]).hooks[1], {
      id: "crash.issueCreated.background",
    });

    assert.equal(await remove.call(context({ state })), true);
    assert.equal(ket.scripts.size, 0);
    assert.deepEqual(state, {});
    // gone in Ket already: fine
    state.scriptId = "scr_9";
    assert.equal(await checkExists.call(context({ state })), false);
    assert.equal(await remove.call(context({ state })), true);
    assert.deepEqual(
      ket.calls.flatMap((c) => c.wrong),
      [],
    );
  });

  test("adds the integration when there is none, not for an address Ket cannot reach", async () => {
    const url = "https://n8n.example.com/base/webhook/uuid-1/webhook";
    await create.call(context({ url }));
    const { kind, config, credentials: secret, project_id } = ket.integrations.get("n8n");
    assert.deepEqual(
      { kind, config, secret, project_id },
      {
        kind: "n8n",
        config: { base_url: "https://n8n.example.com/base" },
        secret: { signing_secret: SECRET },
        project_id: "prj_1",
      },
    );
    ket.integrations.clear();
    await assert.rejects(
      create.call(context({ url: "http://localhost:5678/webhook/uuid-1/webhook" })),
      /cannot reach this server at http:\/\/localhost:5678.*WEBHOOK_URL/s,
    );
    await assert.rejects(
      create.call(context({ url: "https://n8n.example.com/hooks/uuid-1" })),
      /N8N_ENDPOINT_WEBHOOK/,
    );
    install({ kind: "slack" });
    await assert.rejects(create.call(context()), /of the kind slack/);
  });

  test("an integration with another server's address is a warning", async () => {
    install({ config: { base_url: `${base()}/` } });
    const before = errors.length;
    await create.call(context());
    assert.equal(errors.length, before);
    install({ config: { base_url: "https://n8n.example.com" } });
    assert.equal(await create.call(context()), true);
    assert.equal(errors.length, before + 1);
    assert.match(errors.at(-1), /sends to https:\/\/n8n\.example\.com, .*Integration Name/);
    assert.ok(errors.at(-1).includes(`this server's address is ${base()}.`));
  });

  test("a failed deploy leaves no script behind and shows Ket's reason", async () => {
    install();
    ket.answers.set(
      "scripts.deploy",
      ket.problem(
        403,
        "forbidden",
        "not allowed",
        { permission: "scripts:deploy" },
        { text: "Use another key." },
      ),
    );
    await assert.rejects(
      create.call(context()),
      /not allowed: the API key needs the permission scripts:deploy\. Use another key\./,
    );
    assert.equal(ket.scripts.size, 0);
  });

  test("a deploy that waits for an approval is a warning", async () => {
    install();
    ket.answers.set("scripts.deploy", { ready: false, deploy_request: { id: "dr_1" } });
    const state = {};
    assert.equal(await create.call(context({ state })), true);
    assert.match(errors.at(-1), /second member approves/);
    assert.equal(await checkExists.call(context({ state })), true);
  });

  test("settings that cannot work are refused before Ket is asked", async () => {
    const refused = (o, message) => assert.rejects(create.call(context(o)), message);
    await refused({ hooks: [] }, /at least one hook/);
    await refused({ hooks: [{ hook: "events.trigger.background:" }] }, /needs a name/);
    await refused({ hooks: [{ hook: "schedules.cron:", key: "n" }] }, /cron expression/);
    await refused({ credentials: { signingSecret: "" } }, /signing secret of 16 characters/);
    assert.equal(ket.calls.length, 0);
  });

  test("listening in the editor sends one sample to the test address and deploys nothing", async () => {
    install();
    ket.setEvents([{ uuid: "00000000-0000-0000-0000-000000000001" }]);
    const state = {};
    const ctx = context({ mode: "manual", state });
    assert.equal(await create.call(ctx), true);
    for (let i = 0; i < 200 && received.length === 0; i++)
      await new Promise((r) => setTimeout(r, 10));
    assert.equal(received[0].url, "/webhook-test/uuid-1/webhook");
    const { json } = received[0].out.workflowData[0][0];
    assert.equal(json.test, true);
    // the latest such event, not a made-up one
    assert.equal(json.ctx.event.id, "00000000-0000-0000-0000-000000000001");
    assert.equal(ket.deployed.size, 0);
    assert.match([...ket.scripts.values()][0].slug, /-test$/);
    await remove.call(ctx);
    assert.equal(ket.scripts.size, 0);
  });

  test("a journey node answers with the last node's output", async () => {
    install();
    const hooks = [
      { hook: "journeys.node:", key: "score", nodeName: "Score", nodeOutputs: "high, low" },
    ];
    await create.call(context({ hooks }));
    const [script] = [...ket.scripts.values()];
    const file = JSON.parse(script.versions[0]);
    assert.equal(file.external.mode, "reply");
    assert.deepEqual(file.hooks, [
      { id: "journeys.node:score", node: { name: "Score", outputs: ["high", "low"] } },
    ]);
    const mode = (values) =>
      evaluate(trigger.description.webhooks[0].responseMode, { $parameter: { hooks: { values } } });
    assert.equal(mode(hooks), "lastNode");
    assert.equal(mode([EVENT]), "onReceived");
    assert.equal(mode(undefined), "onReceived");
  });

  test("refuses unsigned, tampered, foreign and old requests", async () => {
    const post = (headers, body) => fetch(`${base()}/webhook/x`, { method: "POST", headers, body });
    const body = ket.envelope(null, "crash.issueCreated.background", {});
    const old = Math.floor(Date.now() / 1000) - 600;
    for (const [headers, message] of [
      [{}, /only Ket may call/],
      [ket.sign("another secret of Ket", "inv_1", body), /signing secret of the Ket credential/],
      [ket.sign(SECRET, "inv_1", `${body} `), /does not match/],
      [ket.sign(SECRET, "inv_1", body, old), /older than 300 s/],
    ]) {
      const res = await post(headers, body);
      assert.equal(res.status, 401);
      assert.match((await res.json()).message, message);
      assert.deepEqual(received.at(-1).out, { noWebhookResponse: true });
    }
    options = { maxAge: 0 };
    assert.equal((await post(ket.sign(SECRET, "inv_1", body, old), body)).status, 200);
    // during a rotation Ket signs with both secrets
    const both = ket.sign(SECRET, "inv_1", body);
    both["webhook-signature"] = `v1,AAAA ${both["webhook-signature"]}`;
    assert.equal((await post(both, body)).status, 200);
  });

  test("reads the whole context of a cut request", async () => {
    install();
    await create.call(context());
    const extra = { ctx_truncated: true, ctx_url: `${ket.url}/ctx/token` };
    await ket.fire("events.trigger.background:order_paid", { cut: true }, { extra });
    assert.deepEqual(received[0].out.workflowData[0][0].json.ctx, { whole: true });
    options = { fullContext: false };
    await ket.fire("events.trigger.background:order_paid", { cut: true }, { extra });
    assert.deepEqual(received[1].out.workflowData[0][0].json.ctx, { cut: true });
  });

  test("lists the hooks a workflow may handle", async () => {
    const list = await trigger.methods.loadOptions.getHooks.call(context());
    assert.deepEqual(
      list.map((h) => h.value),
      [
        "events.trigger.background:",
        "crash.issueCreated.background",
        "schedules.cron:",
        "journeys.node:",
      ],
    );
  });
});
