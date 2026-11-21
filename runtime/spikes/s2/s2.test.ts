// S2 functional checks against the real workerd binary (no timing assertions).
// Run: mise x -- pnpm --filter @ket/spike-s2 check
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { type Bundle, makeBundle, start } from "./harness.ts";

const PORT = 19210;
const busy = "let x = 0; for (let i = 0; i < 3e8; i++) x = (x + i) | 0; return { x };";
const bundles = new Map<string, Bundle>([
  [
    "rpc",
    makeBundle(
      "rpc",
      `await h.log("hi");
       const r = await h.echo({ list: [1, 2], d: new Date(0), m: new Map([["k", 1n]]) });
       // Date/Map/BigInt survive the round trip (structured clone), which JSON would not.
       return { inv: r.inv, list: r.value.list, typed: r.value.d instanceof Date && r.value.m.get("k") === 1n };`,
    ),
  ],
  [
    "loopback",
    makeBundle(
      "loopback",
      `return {
         ket: await this.env.KET.whoami(),
         bare: await this.env.KET_BARE.whoami(),
         egress: await (await fetch("https://example.com/x")).json(),
       };`,
    ),
  ],
  ["bare-no-args", { ...makeBundle("bare-no-args"), bareNoArgs: true }],
  [
    "fallback",
    makeBundle(
      "fallback",
      `const r = await this.env.BRIDGE.fetch("http://bridge/bridge/v1/config.get", {
         method: "POST", headers: { "ket-invocation": "inv_fallback" }, body: "{}" });
       return r.json();`,
    ),
  ],
  ["limited", { ...makeBundle("limited", busy), limits: { cpuMs: 5, subRequests: 1 } }],
]);

let wd: Awaited<ReturnType<typeof start>>;
before(async () => {
  wd = await start({ port: PORT, bundles });
});
after(() => wd.stop());

test("dynamic load: one isolate per key, cached by key", async () => {
  assert.deepEqual((await wd.invoke("scv_a")).result, { key: "scv_a", calls: 1 });
  assert.deepEqual((await wd.invoke("scv_a")).result, { key: "scv_a", calls: 2 }); // same isolate
  assert.deepEqual((await wd.invoke("scv_b")).result, { key: "scv_b", calls: 1 }); // separate isolate
  assert.equal(wd.fetches.get("scv_a"), 1); // getCode ran once for two invocations
});

test("RpcTarget argument round-trips (method calls with structured values)", async () => {
  const res = await wd.invoke("rpc");
  assert.equal(res.status, 200);
  assert.deepEqual(res.logs, ["hi"]); // host-side RpcTarget state written by the script
  assert.match(res.result.inv, /^inv_/);
  assert.deepEqual(res.result.list, [1, 2]);
  assert.equal(res.result.typed, true);
});

test("ctx.exports loopbacks: with props, with empty props, and as globalOutbound", async () => {
  const { status, result } = await wd.invoke("loopback");
  assert.equal(status, 200);
  assert.deepEqual(result.ket, { props: { key: "loopback" } });
  assert.deepEqual(result.bare, { props: {} });
  assert.deepEqual(result.egress, {
    egress: true,
    url: "https://example.com/x",
    props: { key: "loopback" },
  });
});

test("ctx.exports.X() without an options object fails the load", async () => {
  const res = await wd.invoke("bare-no-args");
  assert.equal(res.status, 500);
  assert.match(res.error.message, /not of type 'Options'/);
});

test("fallback: the external bridge service binding works inside the dynamic env", async () => {
  const res = await wd.invoke("fallback");
  assert.deepEqual(res.result, { bridge: true, path: "/bridge/v1/config.get" });
  assert.deepEqual(wd.echoes.at(-1), { path: "/bridge/v1/config.get", inv: "inv_fallback" });
});

test("eviction: abortIsolate() drops the version, the next invoke reloads it", async () => {
  await wd.invoke("scv_e");
  assert.equal((await wd.invoke("scv_e")).result.calls, 2);
  const ev = await wd.evict("scv_e");
  assert.equal(ev.evicted, true);
  assert.match(ev.err, /internal error/); // the aborting call itself rejects
  assert.equal((await wd.invoke("scv_e")).result.calls, 1); // fresh module globals
  assert.equal(wd.fetches.get("scv_e"), 2); // getCode ran again
});

test("limits.cpuMs is accepted but not enforced by OSS workerd", async () => {
  const res = await wd.invoke("limited"); // ~3e8 iterations against a 5 ms budget
  assert.equal(res.status, 200);
  assert.equal(typeof res.result.x, "number");
});

test("tail events reach the host loopback with props; cpuTime/wallTime are 0", async () => {
  await wd.tails(); // drain
  await wd.invoke("scv_t");
  let events: Record<string, unknown>[] = [];
  for (let i = 0; i < 50 && !events.length; i++) {
    await new Promise((r) => setTimeout(r, 20));
    events = await wd.tails();
  }
  assert.deepEqual(events, [{ props: { key: "scv_t" }, cpuTime: 0, wallTime: 0 }]);
});

test("deny-all network (allow = []) blocks the host's own fetch", async () => {
  const res = await fetch(`http://127.0.0.1:${PORT}/net?url=http://127.0.0.1:${PORT + 1}/x`);
  const body = await res.json();
  assert.ok(body.error, `expected a network error, got ${JSON.stringify(body)}`);
});
