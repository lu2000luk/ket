// The built piece (npm run build first) against a fake Ket that checks every request with ket.json.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { after, before, beforeEach, test } from "node:test";
import { KEY, SECRET, startFakeKet } from "../../../scripts/automation-nodes/fake-ket.mjs";

const { ket: piece } = createRequire(import.meta.url)("../dist/src/index.js");
const trigger = piece.getTrigger("hook_fired");
const EVENT = { hook: "events.trigger.background:", name: "order_paid", durable: true };

let ket;
let server;
let received;
const base = () => `http://127.0.0.1:${server.address().port}/api/v1/webhooks/flow1`;
const auth = (over = {}) => ({
  type: "CUSTOM_AUTH",
  props: { url: `${ket.url}/`, apiKey: KEY, signingSecret: SECRET, ...ket.ids, ...over },
});
const store = new Map();
const context = (propsValue, over = {}) => ({
  auth: auth(),
  propsValue,
  webhookUrl: base(),
  flows: { current: { id: "flow1" } },
  store: {
    put: async (k, v) => store.set(k, v),
    get: async (k) => store.get(k) ?? null,
    delete: async (k) => store.delete(k),
  },
  ...over,
});

before(async () => {
  ket = await startFakeKet();
  // Activepieces' webhook endpoint keeps the request and answers at once; the trigger runs later
  server = createServer(async (req, res) => {
    let rawBody = "";
    for await (const c of req) rawBody += c;
    received.push({
      url: req.url,
      payload: { headers: req.headers, rawBody, body: {}, queryParams: {} },
    });
    res.end("{}");
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
});
after(async () => {
  await ket.close();
  await new Promise((r) => server.close(r));
});
beforeEach(() => {
  received = [];
  store.clear();
  ket.calls.length = 0;
  for (const m of [ket.scripts, ket.deployed, ket.answers, ket.integrations]) m.clear();
  ket.integrations.set("activepieces", {
    kind: "activepieces",
    config: {},
    credentials: { signing_secret: SECRET },
  });
});

test("the piece's metadata is what Activepieces installs", () => {
  const m = piece.metadata();
  assert.equal(m.displayName, "Ket");
  assert.equal(Object.keys(m.actions).length, 21);
  assert.deepEqual(Object.keys(m.triggers), ["hook_fired"]);
  assert.equal(piece.getContextInfo().version, "2");
});

test("the connection is checked with Ket's answer", async () => {
  assert.deepEqual(await piece.auth.validate({ auth: auth().props }), { valid: true });
  const bad = await piece.auth.validate({ auth: auth({ apiKey: "no" }).props });
  assert.match(bad.error, /the key is not valid/);
  const down = await piece.auth.validate({ auth: auth({ url: "http://127.0.0.1:9" }).props });
  assert.match(down.error, /did not answer at http:\/\/127\.0\.0\.1:9/);
});

test("every action fits the API, with only the required fields and with all of them", async () => {
  const sample = (name, p) => {
    if (p.type === "NUMBER") return p.defaultValue ?? 7;
    if (p.type === "CHECKBOX") return true;
    if (p.type === "DATE_TIME") return "2026-11-30T10:00:00Z";
    if (p.type === "JSON") return name === "unset" ? ["plan"] : { plan: "pro" };
    if (p.type === "LONG_TEXT") return '"gold"';
    if (p.type === "STATIC_DROPDOWN") return p.options.options[0].value;
    return `a b/${name}`;
  };
  for (const [name, action] of Object.entries(piece.actions())) {
    const props = Object.entries(action.props);
    for (const all of [false, true]) {
      const propsValue = Object.fromEntries(
        props.filter(([, p]) => all || p.required).map(([k, p]) => [k, sample(k, p)]),
      );
      await action.run({ auth: auth(), propsValue });
      assert.deepEqual(ket.calls.at(-1).wrong, [], name);
    }
  }
  assert.equal(ket.calls.length, 42);
});

test("an action's values reach the request, and Ket's errors the user", async () => {
  await piece
    .getAction("user_identify")
    .run({ auth: auth(), propsValue: { appUserId: "u1", set: { plan: "pro" } } });
  await piece.getAction("user_identify").run({ auth: auth(), propsValue: { appUserId: "u2" } });
  assert.deepEqual(
    ket.calls.map((c) => c.body.events),
    [
      [{ event: "$identify", app_user_id: "u1", set: { plan: "pro" } }],
      [{ event: "$identify", app_user_id: "u2" }],
    ],
  );
  const set = piece.getAction("store_set");
  await assert.rejects(
    set.run({ auth: auth(), propsValue: { userId: "usr_1", key: "k", value: "gold" } }),
    /Value is not valid JSON/,
  );
  ket.answers.set(
    "flags.get",
    ket.problem(404, "not_found", "no flag x", {}, { text: "Check the key." }),
  );
  await assert.rejects(
    piece.getAction("flag_get").run({ auth: auth(), propsValue: { flagKey: "x" } }),
    /no flag x\. Check the key\./,
  );
});

test("the dropdowns load from Ket", async () => {
  ket.answers.set("insights.list", { insights: [{ id: "ins_1", name: "Revenue" }], next: null });
  const { insightId } = piece.getAction("insight_run").props;
  const { options } = await insightId.options({ auth: auth() }, {});
  assert.deepEqual(options, [{ label: "Revenue", value: "ins_1" }]);
  assert.equal((await insightId.options({}, {})).disabled, true);
  const hooks = await trigger.props.hook.options({ auth: auth() }, {});
  assert.equal(hooks.options.length, 4);
});

test("the trigger creates, verifies and deletes an external script", async () => {
  await trigger.onEnable(context(EVENT));
  const [script] = [...ket.scripts.values()];
  assert.match(script.slug, /^activepieces-[0-9a-f]{12}$/);
  assert.ok(ket.deployed.has(script.id));
  assert.deepEqual(JSON.parse(script.versions[0]), {
    hooks: [{ id: "events.trigger.background:order_paid", durable: true }],
    external: { integration: "activepieces", url: base(), mode: "async", pii: "masked" },
  });

  await ket.fire("events.trigger.background:order_paid", { event: { props: { total: 42 } } });
  const { payload } = received[0];
  const [out] = await trigger.run(context(EVENT, { payload }));
  assert.equal(out.ctx.event.props.total, 42);
  assert.equal(out.delivery_id, "inv_delivery");
  await assert.rejects(
    trigger.run(context(EVENT, { payload: { ...payload, rawBody: `${payload.rawBody} ` } })),
    /signature does not match/,
  );
  await assert.rejects(
    trigger.run(context(EVENT, { payload: { ...payload, rawBody: undefined } })),
    /no raw body/,
  );

  // a republished flow keeps its script
  await trigger.onEnable(context({ ...EVENT, name: "order_refunded" }));
  assert.equal(ket.scripts.size, 1);
  assert.equal(script.versions.length, 2);

  await trigger.onDisable(context(EVENT));
  assert.equal(ket.scripts.size, 0);
  assert.equal(store.size, 0);
  await trigger.onDisable(context(EVENT));
  assert.deepEqual(
    ket.calls.flatMap((c) => c.wrong),
    [],
  );
});

test("a test in the builder gets one sample and deploys nothing", async () => {
  const test = context(EVENT, { webhookUrl: `${base()}/test` });
  await trigger.onEnable(test);
  assert.equal(received[0].url, "/api/v1/webhooks/flow1/test");
  const [out] = await trigger.run({ ...test, payload: received[0].payload });
  assert.equal(out.test, true);
  assert.equal(ket.deployed.size, 0);
  await trigger.onDisable(test);
  assert.equal(ket.scripts.size, 0);

  // a journey node waits for Return Response, which the draft address has
  const node = { hook: "journeys.node:", name: "score", outputs: "high,low" };
  await trigger.onEnable(context(node, { webhookUrl: `${base()}/test` }));
  assert.equal(received[1].url, "/api/v1/webhooks/flow1/draft/sync");
});
