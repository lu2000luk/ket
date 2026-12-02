import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import { bundleHost } from "../build.ts";
import { type BridgeCall, rawBundle, scriptBundle, start } from "./harness.ts";

const key = (name: string) => `scv_${name}:000000000001:00000001`;
const ok = (data: unknown = {}) => ({ body: { ok: true, data } });
const op = (c: BridgeCall) => c.path.replace("/bridge/v1/", "");

test("host.js is up to date with src/index.ts (run `pnpm --filter @ket/host build`)", async () => {
  const committed = readFileSync(fileURLToPath(new URL("../host.js", import.meta.url)), "utf8");
  expect(committed).toBe(await bundleHost());
});

describe("against real workerd", () => {
  let h: Awaited<ReturnType<typeof start>>;

  beforeAll(async () => {
    const counter = await scriptBundle(`let n = 0; crash.report = () => ++n;`);
    const bundles = {
      [key("kv")]: await scriptBundle(`
        crash.report = async (ctx) => {
          ctx.setPriority(3);
          ctx.log.info("hello", { n: 1 });
          const [a, b] = await Promise.all([ctx.user.kv.get("a"), ctx.user.kv.get("b")]);
          const u = await users.get({ id: "usr_2" });
          return { a, b, u: u && u.id, greeting: ctx.config.greeting, same: ctx.models("fast") === ctx.models("fast") };
        };`),
      [key("denied")]: await scriptBundle(`
        crash.report = async (ctx) => {
          try { await ctx.user.kv.get("a"); } catch (e) { return { name: e.name, code: e.code, message: e.message }; }
        };`),
      [key("throws")]: await scriptBundle(
        `crash.report = (ctx) => { ctx.setPriority(1); throw new TypeError("boom"); };`,
      ),
      [key("floating")]: await scriptBundle(`
        crash.report = (ctx) => { events.trigger("signup", ctx).catch(() => {}); return "early"; };`),
      [key("bg")]: await scriptBundle(`
        crash.report.background = (ctx) => { events.trigger("signup", ctx).catch(() => {}); };`),
      [key("counter")]: counter,
      "scv_counter:000000000001:00000002": counter,
      [key("sleep")]: await scriptBundle(
        `crash.report = () => new Promise((r) => setTimeout(r, 60000));`,
      ),
      [key("egress")]: await scriptBundle(`
        crash.report = async (ctx) => {
          if (ctx.data.wait) await new Promise((r) => setTimeout(r, ctx.data.wait));
          const r = await fetch("https://example.invalid/path?q=1", { method: "POST", body: "x", headers: { "x-a": "b" } });
          return { status: r.status, text: await r.text() };
        };`),
      [key("manifest")]: await scriptBundle(`
        capabilities({ kv: "read" });
        crash.report = hook({ timeoutMs: 20 }, () => {});
        schedules.cron("nightly", "0 3 * * *").run = () => {};`),
      [key("raw")]: rawBundle(
        `return { result: { echo: req.ctx, hook: req.hook, inv: req.inv, key: req.key }, effects: [], logs: [] };`,
      ),
    };
    h = await start({
      bundles,
      maxInflight: 3,
      answer: (c) => {
        const o = op(c);
        const b = c.body as {
          args?: Record<string, unknown>;
          ops?: { op: string; args: Record<string, unknown> }[];
        };
        const kv = (args: Record<string, unknown>) => ({
          values: Object.fromEntries(
            (args.keys as string[]).map((k) => [k, { v: `${k}!`, ver: 1 }]),
          ),
        });
        const one = (name: string, args: Record<string, unknown>) =>
          name === "user.kv.get"
            ? ok(kv(args)).body
            : name === "users.get"
              ? { ok: true, data: { id: "usr_2" } }
              : { ok: true, data: { id: "evt_1" } };
        if (c.headers["ket-invocation"] === "inv_denied") {
          return {
            status: 403,
            body: {
              type: "about:blank",
              title: "Forbidden",
              status: 403,
              code: "forbidden_capability",
              detail: "op not allowed",
            },
          };
        }
        if (o === "batch") return { body: { results: b.ops?.map((x) => one(x.op, x.args)) } };
        if (o === "events.trigger" && c.headers["ket-invocation"] === "inv_floating")
          return { body: { ok: true, data: { id: "evt_1" } }, delayMs: 1500 };
        if (o === "net.fetch") return { body: { ok: true, data: {} } };
        return { body: one(o, b.args ?? {}) };
      },
    });
  }, 60_000);

  afterAll(async () => {
    await h?.stop();
  });

  const ctx = { user: { id: "usr_1" }, project: { timezone: "UTC" } };
  const config = {
    v: 1,
    vars: { greeting: "hi" },
    models: [{ alias: "fast", id: "mdl_1", tags: [] }],
    clients: [],
  };

  test("health reports the boot nonce", async () => {
    expect(await (await h.get("/health")).json()).toMatchObject({ boot: "bootnonce" });
  });

  test("shim script: effects, logs, and per-invocation auto-batching on the wire", async () => {
    h.calls.length = 0;
    const r = await h.invoke(key("kv"), { ctx, config }, { inv: "inv_kv", deadlineMs: 4000 });
    expect(r.status).toBe(200);
    expect(r.json).toMatchObject({
      result: { a: "a!", b: "b!", u: "usr_2", greeting: "hi", same: true },
      effects: [{ t: "crash.set_priority", v: 3 }],
      pending: 0,
      bridge: { calls: 3 },
    });
    expect(r.json.logs[0]).toMatchObject({ lvl: "info", msg: "hello", attrs: { n: 1 } });
    // two kv.get in one turn = one batch; users.get after the await = a single call
    expect(h.calls.map(op)).toEqual(["batch", "users.get"]);
    const [batch, single] = h.calls;
    expect(batch.method).toBe("POST");
    expect(batch.headers["content-type"]).toBe("application/json");
    expect(batch.headers["ket-invocation"]).toBe("inv_kv");
    expect(batch.headers["x-request-id"]).toBe("req-test");
    expect(Number(batch.headers["ket-deadline-ms"])).toBeGreaterThan(0);
    expect(Number(batch.headers["ket-deadline-ms"])).toBeLessThanOrEqual(4000);
    expect(batch.body).toEqual({
      ops: [
        { op: "user.kv.get", args: { user: "usr_1", keys: ["a"] } },
        { op: "user.kv.get", args: { user: "usr_1", keys: ["b"] } },
      ],
    });
    expect(single.body).toEqual({ args: { ref: { id: "usr_2" } } });
    expect(single.headers["ket-invocation"]).toBe("inv_kv");
  });

  test("a bridge 4xx problem+json reaches the script as a KetError with its code", async () => {
    const r = await h.invoke(key("denied"), { ctx, config }, { inv: "inv_denied" });
    expect(r.json.result).toEqual({
      name: "KetError",
      code: "forbidden_capability",
      message: "op not allowed",
    });
  });

  test("a throwing handler answers 200 with {error} and discards effects", async () => {
    const r = await h.invoke(key("throws"), { ctx, config });
    expect(r.status).toBe(200);
    expect(r.json.error).toMatchObject({ name: "TypeError", message: "boom" });
    expect(r.json.effects).toEqual([]);
  });

  test("sync hook returns before its floating bridge call; the call still finishes and completes the invocation", async () => {
    h.calls.length = 0;
    const t0 = Date.now();
    const r = await h.invoke(key("floating"), { ctx, config }, { inv: "inv_floating" });
    expect(r.json).toMatchObject({ result: "early", pending: 1 });
    // the bridge answers after 1.5 s: a wide margin, CI runners are slow
    expect(Date.now() - t0).toBeLessThan(1000);
    await expect
      .poll(() => h.calls.map(op), { timeout: 5000 })
      .toEqual(["events.trigger", "invocation.complete"]);
    expect(h.calls[0].body).toMatchObject({ args: { name: "signup", user: "usr_1" } });
    expect(h.calls[1].body).toMatchObject({ args: { errors: [], bridge: { calls: 1 } } });
  });

  test(".background hook answers after its bridge work", async () => {
    h.calls.length = 0;
    const r = await h.invoke(
      key("bg"),
      { ctx, config },
      { hook: "crash.report.background", inv: "inv_floating" },
    );
    expect(r.json).toMatchObject({ pending: 0, bridge: { calls: 1 } });
    expect(h.calls.map(op)).toEqual(["events.trigger"]);
  });

  test("module globals persist per version and env, and are separate across versions", async () => {
    const k = key("counter");
    expect((await h.invoke(k, { ctx, config })).json.result).toBe(1);
    expect((await h.invoke(k, { ctx, config })).json.result).toBe(2);
    expect((await h.invoke(`scv_counter:000000000001:00000002`, { ctx, config })).json.result).toBe(
      1,
    );
  });

  test("deadline: the host answers 504 DeadlineExceeded", async () => {
    const t0 = Date.now();
    const r = await h.invoke(key("sleep"), { ctx, config }, { deadlineMs: 100 });
    expect(r.status).toBe(504);
    expect(r.json.error.name).toBe("DeadlineExceeded");
    expect(Date.now() - t0).toBeLessThan(2000);
  });

  test("unknown version is a 422 LoadError, and a later load of a good version still works", async () => {
    const r = await h.invoke(key("nope"), { ctx, config });
    expect(r.status).toBe(422);
    expect(r.json.error.name).toBe("LoadError");
    expect((await h.invoke(key("raw"), { ctx: { n: 1 } })).json.result).toMatchObject({
      echo: { n: 1 },
      hook: "crash.report",
    });
  });

  test("a bare bundle without the shim keeps speaking the 4.1 protocol", async () => {
    const r = await h.invoke(key("raw"), { ctx: { n: 2 } }, { inv: "inv_raw" });
    expect(r.json).toMatchObject({
      result: { echo: { n: 2 }, inv: "inv_raw", key: key("raw") },
      effects: [],
      logs: [],
    });
  });

  test("a plain global fetch() goes through Egress to bridge net.fetch, tagged with the invocation", async () => {
    h.calls.length = 0;
    // an older in-flight invocation of the same version must not be charged with this fetch
    const older = h.invoke(
      key("egress"),
      { ctx: { ...ctx, data: { wait: 300 } }, config },
      { inv: "inv_egress_old" },
    );
    await new Promise((r) => setTimeout(r, 100));
    const r = await h.invoke(key("egress"), { ctx, config }, { inv: "inv_egress" });
    expect(r.json.result).toMatchObject({ status: 200 });
    const c = h.calls.find((x) => op(x) === "net.fetch");
    expect(c?.headers["ket-target-url"]).toBe("https://example.invalid/path?q=1");
    expect(c?.headers["ket-invocation"]).toBe("inv_egress");
    expect((await older).json.result).toMatchObject({ status: 200 });
    expect(
      h.calls.filter((x) => op(x) === "net.fetch").map((x) => x.headers["ket-invocation"]),
    ).toEqual(["inv_egress", "inv_egress_old"]);
    expect(c?.headers["x-a"]).toBe("b");
    expect(c?.method).toBe("POST");
  });

  test("manifest and prewarm", async () => {
    const m = await (await h.get("/manifest", key("manifest"))).json();
    expect(m).toEqual({
      apiVersion: "2026-11",
      hooks: [
        { id: "crash.report", options: { timeoutMs: 20 } },
        { id: "schedules.cron:nightly", options: {} },
      ],
      capabilities: { kv: "read" },
      schedules: [{ name: "nightly", cron: "0 3 * * *" }],
    });
    expect((await h.get("/prewarm", key("counter"))).status).toBe(204);
    expect((await h.get("/manifest", key("nope"))).status).toBe(422);
  });

  test("missing headers are a 400, an unknown path a 404", async () => {
    const r = await fetch(`${h.base}/invoke`, { method: "POST", body: "{}" });
    expect(r.status).toBe(400);
    for (const ms of [null, "0", "-5"]) {
      const res = await fetch(`${h.base}/invoke`, {
        method: "POST",
        headers: {
          "ket-version-key": key("raw"),
          "ket-invocation": "inv_x",
          ...(ms === null ? {} : { "ket-deadline-ms": ms }),
        },
        body: "{}",
      });
      expect(res.status).toBe(400);
    }
    expect((await h.get("/nothing")).status).toBe(404);
  });

  test("beyond max in-flight the host answers 503", async () => {
    const slow = [1, 2, 3].map((i) =>
      h.invoke(key("sleep"), { ctx, config }, { deadlineMs: 600, inv: `inv_slow${i}` }),
    );
    await new Promise((r) => setTimeout(r, 200));
    const r = await h.invoke(key("counter"), { ctx, config });
    expect(r.status).toBe(503);
    await Promise.all(slow);
  });
});
