import { beforeEach, describe, expect, test } from "vitest";
import "../src/globals.ts";
import { type BridgeEnv, cur, Inv, type Res, resetRegistry, runIn } from "../src/core.ts";
import Entry from "../src/entry.ts";

// biome-ignore lint/suspicious/noExplicitAny: tests poke at loosely typed script globals and ctx objects
type G = Record<string, any>;
const g = globalThis as unknown as G;

interface Seen {
  kind: "call" | "batch";
  op?: string;
  args?: unknown;
  ops?: { op: string; args: unknown }[];
  inv: string;
  meta: { deadline?: number; rid?: string };
}

/** Fake bridge: answers per op, records every wire call. */
function fake(
  answer: (op: string, args: G) => Res | Promise<Res> = () => ({ ok: true, data: {} }),
) {
  const seen: Seen[] = [];
  const env: BridgeEnv = {
    async call(inv, meta, op, args) {
      seen.push({ kind: "call", op, args, inv, meta });
      return answer(op, args as G);
    },
    async batch(inv, meta, ops) {
      seen.push({ kind: "batch", ops, inv, meta });
      return { results: await Promise.all(ops.map((o) => answer(o.op, o.args as G))) };
    },
  };
  return { env, seen };
}

function entry(env: BridgeEnv) {
  const waits: Promise<unknown>[] = [];
  const e = new Entry(
    { waitUntil: (p: Promise<unknown>) => waits.push(p), props: {} },
    { KET: env },
  );
  return { e, waits };
}

const call = (hook: string, extra: object = {}) => ({
  hook,
  inv: "inv_1",
  deadline: Date.now() + 5000,
  env: "env_t",
  ctx: { user: { id: "usr_1", appId: "a1" }, project: { timezone: "UTC" } },
  config: { v: 1, vars: { greeting: "hi" }, models: [], clients: ["web"] },
  ...extra,
});

beforeEach(() => resetRegistry());

describe("bridge auto-batching", () => {
  test("calls in one microtask turn become one batch; a lone call stays a call", async () => {
    const { env, seen } = fake(() => ({ ok: true, data: { id: 1 } }));
    const inv = new Inv(env, "inv_9", Date.now() + 1000, "req-1");
    await runIn(inv, async () => {
      await Promise.all([
        g.users.get({ id: "usr_1" }),
        g.users.get({ id: "usr_2" }),
        g.secrets.get("x"),
      ]);
      await g.secrets.get("y");
    });
    expect(seen.map((s) => s.kind)).toEqual(["batch", "call"]);
    expect(seen[0].ops?.map((o) => o.op)).toEqual(["users.get", "users.get", "secrets.get"]);
    expect(seen[0].inv).toBe("inv_9");
    expect(seen[0].meta.rid).toBe("req-1");
    expect(inv.calls).toBe(4);
  });

  test("more than 32 ops are split into batches of at most 32", async () => {
    const { env, seen } = fake();
    const inv = new Inv(env, "inv_9", Date.now() + 1000);
    await runIn(inv, () =>
      Promise.all(Array.from({ length: 70 }, (_, i) => cur().call("config.get", { v: i }))),
    );
    expect(seen.map((s) => s.ops?.length)).toEqual([32, 32, 6]);
  });

  test("batches of one turn go out one after another, in order", async () => {
    let open = 0;
    let most = 0;
    const { env, seen } = fake(async () => {
      most = Math.max(most, ++open);
      await new Promise((r) => setTimeout(r, 5));
      open--;
      return { ok: true, data: {} };
    });
    const inv = new Inv(env, "inv_9", Date.now() + 1000);
    await runIn(inv, () =>
      Promise.all(Array.from({ length: 40 }, (_, i) => cur().call("config.get", { v: i }))),
    );
    expect(seen.map((s) => (s.ops as { args: G }[])[0].args.v)).toEqual([0, 32]);
    expect(most).toBe(32); // 32 parallel answers inside one batch, never two batches at once
  });

  test("logs survive circular attrs and stay within 256 lines", () => {
    const inv = new Inv(fake().env, "inv_9", Date.now() + 1000);
    const o: G = {};
    o.self = o;
    inv.log("info", "x", o);
    inv.log("info", "big", 10n);
    expect(inv.logs.map((l) => l.attrs)).toEqual(["[object Object]", "10"]);
    for (let i = 0; i < 400; i++) inv.log("info", "n");
    expect(inv.logs).toHaveLength(256);
    expect(inv.logs.at(-1)?.msg).toBe("[logs truncated]");
  });

  test("plain fetch() outside an invocation is refused", async () => {
    await expect(fetch("https://example.invalid/")).rejects.toMatchObject({
      code: "forbidden_capability",
    });
  });

  test("per-op errors reject only that op; a failed batch rejects all", async () => {
    const { env } = fake((op) =>
      op === "bad"
        ? { ok: false, error: { code: "not_found", message: "nope" } }
        : { ok: true, data: op },
    );
    const inv = new Inv(env, "inv_9", Date.now() + 1000);
    const [a, b] = await runIn(inv, () =>
      Promise.allSettled([cur().call("good", {}), cur().call("bad", {})]),
    );
    expect(a).toMatchObject({ status: "fulfilled", value: "good" });
    expect(b).toMatchObject({
      status: "rejected",
      reason: { name: "KetError", code: "not_found" },
    });

    const ended = { ok: false, error: { code: "forbidden_capability", message: "ended" } } as const;
    const down: BridgeEnv = { call: async () => ended, batch: async () => ended };
    const inv2 = new Inv(down, "inv_9", Date.now() + 1000);
    const rs = await runIn(inv2, () =>
      Promise.allSettled([cur().call("a", {}), cur().call("b", {})]),
    );
    expect(rs.map((r) => (r as PromiseRejectedResult).reason.code)).toEqual([
      "forbidden_capability",
      "forbidden_capability",
    ]);
  });

  test("outside an invocation a global handle fails with invocation_ended", async () => {
    return expect(g.secrets.get("x")).rejects.toMatchObject({
      code: "forbidden_capability",
      details: { reason: "invocation_ended" },
    });
  });
});

describe("invoke", () => {
  test("handler result, effects and logs", async () => {
    g.crash.report = (ctx: G) => {
      ctx.setPriority(5);
      ctx.addTags({ a: "b" });
      ctx.log.info("seen", { n: 1 });
      return { ok: true, greeting: ctx.config.greeting, hook: ctx.invocation.hook };
    };
    const { env, seen } = fake();
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out).toMatchObject({
      result: { ok: true, greeting: "hi", hook: "crash.report" },
      effects: [
        { t: "crash.set_priority", v: 5 },
        { t: "crash.add_tags", tags: { a: "b" } },
      ],
      pending: 0,
      cpu_ms: null,
      bridge: { calls: 0 },
    });
    expect(out.logs[0]).toMatchObject({ lvl: "info", msg: "seen", attrs: { n: 1 } });
    expect(seen).toEqual([]);
  });

  test("a custom journey node returns {port, data} and sets vars", async () => {
    g.journeys.node("lead_score", { name: "Lead score", outputs: ["hot", "cold"] }).run = (
      ctx: G,
    ) => {
      ctx.setVar("tier", ctx.input.plan);
      return { port: ctx.input.min > 40 ? "hot" : "cold", data: { score: 72 } };
    };
    const ctx = { user: { id: "usr_1" }, input: { plan: "pro", min: 50 }, testMode: true };
    const out = (await entry(fake().env).e.invoke(call("journeys.node:lead_score", { ctx }))) as G;
    expect(out.result).toEqual({ port: "hot", data: { score: 72 } });
    expect(out.effects).toEqual([{ t: "journeys.set_var", key: "tier", value: "pro" }]);
  });

  test("a throw becomes {error} and discards effects", async () => {
    g.crash.report = (ctx: G) => {
      ctx.setPriority(5);
      throw new TypeError("boom");
    };
    const out = (await entry(fake().env).e.invoke(call("crash.report"))) as G;
    expect(out.error).toMatchObject({ name: "TypeError", message: "boom" });
    expect(out.effects).toEqual([]);
    expect(out.result).toBeUndefined();
  });

  test("an unregistered hook is an error response", async () => {
    const out = (await entry(fake().env).e.invoke(call("crash.regressed"))) as G;
    expect(out.error).toMatchObject({ code: "not_found" });
  });

  test("webhooks.receive: ctx.webhook.json() parses the raw body", async () => {
    g.webhooks.incoming("stripe").receive = (ctx: G) => ({
      type: ctx.webhook.json().type,
      raw: ctx.webhook.body,
      verified: ctx.webhook.verified,
      attempt: ctx.invocation.attempt,
    });
    const webhook = {
      id: "whk_1",
      name: "stripe",
      body: '{"type":"invoice.paid"}',
      verified: "stripe",
    };
    const out = (await entry(fake().env).e.invoke(
      call("webhooks.receive:stripe", { ctx: { webhook, invocation: { attempt: 2 } } }),
    )) as G;
    expect(out.result).toEqual({
      type: "invoice.paid",
      raw: '{"type":"invoice.paid"}',
      verified: "stripe",
      attempt: 2,
    });
  });

  test("http.route: a Request from ctx.request (base64 body), binary Responses as body_base64", async () => {
    g.http.route("POST /img").handle = async (ctx: G) => {
      const bytes = new Uint8Array(await ctx.request.arrayBuffer());
      return new Response(bytes.reverse(), { headers: { "content-type": "image/png" } });
    };
    g.http.route("GET /hi").handle = (ctx: G) =>
      new Response(`hi ${ctx.query.get("n")} ${ctx.request.method}`, { status: 201 });
    const req = (method: string, path: string, body: object) => ({
      method,
      url: `https://ket.example/c/v1/fn/s${path}?n=7`,
      path,
      headers: {},
      ...body,
    });
    const run = async (hook: string, r: object) =>
      ((await entry(fake().env).e.invoke(call(hook, { ctx: { request: r } }))) as G).result;

    const img = await run("http.route:POST /img", req("POST", "/img", { body_base64: "AP8B" }));
    expect(img).toMatchObject({ status: 200, body_base64: "Af8A" });
    expect(img.headers["content-type"]).toBe("image/png");

    const hi = await run("http.route:GET /hi", req("GET", "/hi", { body: "" }));
    expect(hi).toMatchObject({ status: 201, body: "hi 7 GET" });
  });

  test("http.route: a plain JsonValue result becomes a 200 body (Response | JsonValue)", async () => {
    g.http.route("GET /users").handle = async () => ({ users: [], status: "x" });
    g.http.route("GET /list").handle = () => [1, 2];
    g.http.route("GET /txt").handle = () => "plain";
    g.http.route("GET /nil").handle = () => undefined;
    const run = async (hook: string) =>
      (
        (await entry(fake().env).e.invoke(
          call(hook, {
            ctx: {
              request: {
                method: "GET",
                url: "https://ket.example/c/v1/fn/s/x",
                path: "/x",
                headers: {},
                body: "",
              },
            },
          }),
        )) as G
      ).result;
    expect(await run("http.route:GET /users")).toEqual({
      status: 200,
      body: { users: [], status: "x" },
    });
    expect(await run("http.route:GET /list")).toEqual({ status: 200, body: [1, 2] });
    expect(await run("http.route:GET /txt")).toEqual({ status: 200, body: "plain" });
    expect(await run("http.route:GET /nil")).toBeNull();
  });

  test("config by reference: cache hit, then config.get on a miss", async () => {
    g.crash.report = (ctx: G) => ctx.config;
    const full = { v: 7, vars: { x: 1 }, models: [], clients: [] };
    const { env, seen } = fake(() => ({ ok: true, data: full }));
    const { e } = entry(env);
    await e.invoke(call("crash.report", { env: "env_c", config: full }));
    const hit = (await e.invoke(call("crash.report", { env: "env_c", config: { v: 7 } }))) as G;
    expect(hit.result).toEqual({ x: 1 });
    expect(seen).toEqual([]);
    const miss = (await e.invoke(
      call("crash.report", { env: "env_other", config: { v: 7 } }),
    )) as G;
    expect(miss.result).toEqual({ x: 1 });
    expect(seen.map((s) => s.op)).toEqual(["config.get"]);
    expect(seen[0].args).toEqual({ v: 7 });
  });

  test("floating promises: sync hook returns at once, finishes under waitUntil and reports via invocation.complete", async () => {
    g.crash.report = (ctx: G) => {
      ctx.user.kv.incr("n").catch(() => {}); // not awaited
      return "done";
    };
    let release: () => void = () => {};
    const gate = new Promise<void>((r) => {
      release = r;
    });
    const { env, seen } = fake(async (op) => {
      if (op !== "user.kv.incr") return { ok: true, data: {} };
      await gate;
      return { ok: false, error: { code: "unavailable", message: "late" } };
    });
    const { e, waits } = entry(env);
    const out = (await e.invoke(call("crash.report"))) as G;
    expect(out).toMatchObject({ result: "done", pending: 1 });
    release();
    await Promise.all(waits);
    const done = seen.find((s) => s.op === "invocation.complete");
    expect(done?.args).toMatchObject({ errors: [{ name: "KetError", message: "late" }] });
  });

  test(".background hooks answer only after their bridge work finished", async () => {
    g.crash.report.background = (ctx: G) => {
      ctx.user.kv.incr("n");
    };
    const { env, seen } = fake();
    const out = (await entry(env).e.invoke(call("crash.report.background"))) as G;
    expect(out.pending).toBe(0);
    expect(out.bridge.calls).toBe(1);
    expect(seen[0]).toMatchObject({ op: "user.kv.incr", args: { by: 1, key: "n", user: "usr_1" } });
  });

  test("effects are capped at 100", async () => {
    g.crash.report = (ctx: G) => {
      for (let i = 0; i < 101; i++) ctx.setPriority(1);
    };
    const out = (await entry(fake().env).e.invoke(call("crash.report"))) as G;
    expect(out.error.code).toBe("invalid_input");
  });
});

describe("flags", () => {
  test("setState, get, override and ctx.user.flags map to their bridge ops", async () => {
    const { env, seen } = fake((op) => {
      if (op === "flags.get_override")
        return { ok: true, data: { override: { variant: "on", expiresAt: null } } };
      if (op === "flags.evaluate") return { ok: true, data: { key: "f", value: true } };
      return { ok: true, data: {} };
    });
    g.crash.report = async (ctx: G) => {
      const set = await g.flags.flag("f").setState({
        enabled: false,
        rollout: { ruleId: "r1", percent: 25 },
        comment: "auto-kill",
      });
      await g.flags.flag("f").setState({ enabled: true, comment: "back" });
      const value = await g.flags.get("f", { appId: "a1" });
      await g.flags.override("usr_2", "f", "on", { ttlMs: 1000 });
      await g.flags.override("usr_2", "f", null);
      const override = await ctx.user.flags.get("f");
      await ctx.user.flags.set("f", "off");
      await ctx.user.flags.clear("f");
      const result = await ctx.user.flags.evaluate("f");
      return { set: set ?? "void", value, override, result };
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      set: "void",
      value: true,
      override: { variant: "on", expiresAt: null },
      result: { key: "f", value: true },
    });
    expect(seen.map((s) => [s.op, s.args])).toEqual([
      [
        "flags.set_state",
        { key: "f", enabled: false, rollout: { rule_id: "r1", percent: 25 }, comment: "auto-kill" },
      ],
      ["flags.set_state", { key: "f", enabled: true, rollout: undefined, comment: "back" }],
      ["flags.evaluate", { key: "f", user: { app_id: "a1" } }],
      ["flags.override", { key: "f", user: "usr_2", variant: "on", ttl_ms: 1000 }],
      ["flags.override", { key: "f", user: "usr_2", variant: null, ttl_ms: undefined }],
      ["flags.get_override", { key: "f", user: "usr_1" }],
      ["flags.override", { key: "f", user: "usr_1", variant: "off", ttl_ms: undefined }],
      ["flags.override", { key: "f", user: "usr_1", variant: null, ttl_ms: undefined }],
      ["flags.evaluate", { key: "f", user: "usr_1" }],
    ]);
  });
});

describe("user KV", () => {
  test("get, getMany, set, delete and idempotency keys", async () => {
    const { env, seen } = fake((op, args) =>
      op === "user.kv.get"
        ? {
            ok: true,
            data: {
              values: Object.fromEntries(args.keys.map((k: string) => [k, { v: k, ver: 2 }])),
            },
          }
        : { ok: true, data: { ok: true, ver: 3 } },
    );
    g.crash.report = async (ctx: G) => {
      const one = await ctx.user.kv.get("a");
      const many = await ctx.user.kv.getMany(["b", "c"]);
      await ctx.user.kv.set("k", 5, { ttlMs: 1000 });
      await ctx.user.kv.delete("k");
      return { one, many };
    };
    const out = (await entry(env).e.invoke(
      call("crash.report", {
        ctx: { user: { id: "usr_1" }, invocation: { idempotencyKey: "idem" } },
      }),
    )) as G;
    expect(out.result).toEqual({ one: "a", many: { b: "b", c: "c" } });
    expect(seen.filter((s) => s.op === "user.kv.cas").map((s) => s.args)).toEqual([
      { user: "usr_1", key: "k", value: 5, ttl_ms: 1000, idem: "idem:crash.report:1" },
      { user: "usr_1", key: "k", value: null, idem: "idem:crash.report:2" },
    ]);
  });

  test("write keys come from the invoke header key and differ between a hook and its .background twin", async () => {
    const { env, seen } = fake(() => ({ ok: true, data: { value: 1 } }));
    g.crash.report = (ctx: G) => ctx.user.kv.incr("n");
    g.crash.report.background = (ctx: G) => ctx.user.kv.incr("n");
    await entry(env).e.invoke(call("crash.report", { idempotencyKey: "evt" }));
    await entry(env).e.invoke(call("crash.report.background", { idempotencyKey: "evt" }));
    expect(seen.map((s) => (s.args as G).idem)).toEqual([
      "evt:crash.report:1",
      "evt:crash.report.background:1",
    ]);
  });

  test("updater form loops compare-and-set up to 5 times, then conflicts", async () => {
    let ver = 1;
    const { env, seen } = fake((op) =>
      op === "user.kv.get"
        ? { ok: true, data: { values: { n: { v: 10, ver: ver++ } } } }
        : { ok: true, data: { ok: ver > 2 } },
    );
    g.crash.report = (ctx: G) => ctx.user.kv.set("n", (old: number) => old + 1);
    const ok = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(ok.result).toBe(11);
    expect(seen.filter((s) => s.op === "user.kv.cas").map((s) => (s.args as G).expect_ver)).toEqual(
      [1, 2],
    );

    const never = fake((op) =>
      op === "user.kv.get" ? { ok: true, data: { values: {} } } : { ok: true, data: { ok: false } },
    );
    const bad = (await entry(never.env).e.invoke(call("crash.report"))) as G;
    expect(bad.error.code).toBe("conflict");
    expect(never.seen.filter((s) => s.op === "user.kv.cas")).toHaveLength(5);
  });
});

describe("globals", () => {
  test("events.trigger from a ctx forwards the user and ctx.toJSON() as data", async () => {
    const { env, seen } = fake((op) => ({
      ok: true,
      data: op === "events.trigger" ? { id: "evt_x" } : {},
    }));
    g.crash.report = (ctx: G) => g.events.trigger("signup", ctx);
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({ id: "evt_x" });
    expect(seen[0].args).toMatchObject({
      name: "signup",
      user: "usr_1",
      data: { user: { id: "usr_1", appId: "a1" } },
    });
    expect((seen[0].args as G).id).toMatch(/^evt_/);
  });

  test("messaging.send calls messages.send with a default idempotency key per call", async () => {
    const { env, seen } = fake((op) => ({
      ok: true,
      data:
        op === "messages.send" ? { delivery_id: "dlv_1", status: "queued", replayed: false } : {},
    }));
    g.crash.report = async (ctx: G) => [
      await g.messaging.send({ template: "receipt", user: ctx.user, vars: { n: 1 } }),
      await g.messaging.send({
        template: "receipt",
        user: { appId: "a2" },
        idempotencyKey: "order-9",
      }),
    ];
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result[0]).toEqual({ deliveryId: "dlv_1", status: "queued", replayed: false });
    const args = seen.filter((s) => s.op === "messages.send").map((s) => s.args as G);
    expect(args[0]).toMatchObject({ template: "receipt", user: "usr_1", vars: { n: 1 } });
    expect(args[0].idem).toBe("inv_1:crash.report:1");
    expect(args[1]).toMatchObject({ user: { app_id: "a2" }, idem: "order-9" });
  });

  test("hook registration: accessors, background, keyed ids, manifest", async () => {
    g.crash.report = (ctx: G) => ctx;
    g.crash.report.background = g.hook({ durable: true }, () => {});
    g.events.event("signup").trigger = () => {};
    g.flags.flag("f").evaluate.background = () => {};
    const def = { name: "Lead score", outputs: ["hot", "cold"], execution: "sync" };
    g.journeys.node("lead_score", def).run = g.hook({ priority: 2 }, () => ({ port: "hot" }));
    g.schedules.cron("nightly", "0 3 * * *", { timezone: "UTC" }).run = () => {};
    g.capabilities({ kv: "read" });
    expect(() => {
      g.ai.provider("p").convertRequest.background = () => {};
    }).toThrowError(/no_background_variant/);
    expect(() => {
      g.journeys.node("x", def).run.background = () => {};
    }).toThrowError(/no_background_variant/);
    expect(() => {
      g.crash.report = 5;
    }).toThrowError(TypeError);
    const m = (await entry(fake().env).e.manifest()) as G;
    expect(m.hooks.map((h: G) => h.id).sort()).toEqual(
      [
        "crash.report",
        "crash.report.background",
        "events.trigger:signup",
        "flags.evaluate.background:f",
        "journeys.node:lead_score",
        "schedules.cron:nightly",
      ].sort(),
    );
    expect(m.hooks.find((h: G) => h.id === "crash.report.background").options).toEqual({
      durable: true,
    });
    expect(m.hooks.find((h: G) => h.id === "journeys.node:lead_score").options).toEqual({
      priority: 2,
      node: def,
    });
    expect(m.schedules).toEqual([{ name: "nightly", cron: "0 3 * * *", tz: "UTC" }]);
    expect(m.capabilities).toEqual({ kv: "read" });
    // R-28: a script email provider; the definition rides on the send registration (manifest extraction)
    const providerDef = { label: "Acme Mail", configSchema: { type: "object", properties: {} } };
    const acme = g.messaging.provider("acme", providerDef);
    acme.send = g.hook({ timeoutMs: 20_000 }, () => ({ status: "sent" }));
    acme.callback = () => ({ events: [] });
    expect(() => {
      acme.send.background = () => {};
    }).toThrowError(/no_background_variant/);
    const m2 = (await entry(fake().env).e.manifest()) as G;
    expect(m2.hooks.find((h: G) => h.id === "messaging.provider.send:acme").options).toEqual({
      timeoutMs: 20_000,
      provider: providerDef,
    });
    expect(m2.hooks.find((h: G) => h.id === "messaging.provider.callback:acme").options).toEqual(
      {},
    );
    g.capabilities("all"); // R-26: stored as {all: true}
    expect(((await entry(fake().env).e.manifest()) as G).capabilities).toEqual({ all: true });
    g.crash.report = undefined;
    expect(((await entry(fake().env).e.manifest()) as G).hooks.map((h: G) => h.id)).not.toContain(
      "crash.report",
    );
  });

  test("secrets, utils.fetch (base64 wire), model registry and smartDecide", async () => {
    const { env, seen } = fake((op, args) => {
      if (op === "net.fetch") {
        const body_b64 = Buffer.from('{"z":1}').toString("base64");
        return { ok: true, data: { status: 201, headers: { "x-a": "b" }, body_b64 } };
      }
      if (op === "ai.smart_decide") return { ok: true, data: { choice: args.candidates[0] } };
      return { ok: true, data: { value: "s3cret" } };
    });
    g.crash.report = async (ctx: G) => {
      const ref: string = g.secrets.ref("hook");
      const r = await g.utils.fetch(`${ref}/x`, {
        method: "POST",
        json: { a: 1 },
        headers: { authorization: `Bearer ${g.secrets.ref("t")}` },
      });
      const pick = await g.utils.smartDecide({
        mode: "pickModel",
        models: ctx.models.forDeciding(),
      });
      return {
        ref,
        status: r.status,
        body: await r.json(),
        has: ctx.models.has("fast"),
        same: Object.is(ctx.models("fast"), ctx.models("fast")),
        pick,
        plain: await g.secrets.get("n"),
      };
    };
    const models = [{ alias: "fast", id: "mdl_1", usageDescription: "cheap", tags: [] }];
    const out = (await entry(env).e.invoke(
      call("crash.report", { config: { v: 1, vars: {}, models, clients: [] } }),
    )) as G;
    expect(out.result).toMatchObject({
      ref: "https://ket-secret.invalid/hook",
      status: 201,
      body: { z: 1 },
      has: true,
      same: true,
      pick: "fast",
      plain: "s3cret",
    });
    const f = seen.find((s) => s.op === "net.fetch")?.args as G;
    expect(f).toMatchObject({
      url_ref: "https://ket-secret.invalid/hook/x",
      method: "POST",
      headers: { "content-type": "application/json" },
    });
    expect(Buffer.from(f.body_b64, "base64").toString()).toBe('{"a":1}');
  });

  test("ai.prompts.get sends the prompt ref and returns camelCase fields (04 §15.1)", async () => {
    const { env, seen } = fake((op) =>
      op === "ai.prompts.get"
        ? {
            ok: true,
            data: {
              type: "basic",
              version: 2,
              version_id: "pmv_1",
              content: "Be brief.",
              model: null,
              messages: [{ role: "system", content: "Be brief." }],
              body: null,
            },
          }
        : { ok: true, data: {} },
    );
    g.crash.report = async () => g.ai.prompts.get("tone", { label: "staging" });
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      type: "basic",
      version: 2,
      versionId: "pmv_1",
      content: "Be brief.",
      model: null,
      messages: [{ role: "system", content: "Be brief." }],
    });
    expect(seen.find((s) => s.op === "ai.prompts.get")?.args).toMatchObject({
      prompt: "tone",
      label: "staging",
    });
  });

  test("AI request ctx: models from the ctx, smartDecide defaults to lastUserMessage (04 §7.3, §7.5)", async () => {
    const { env, seen } = fake((op) =>
      op === "ai.smart_decide" ? { ok: true, data: { choice: "cheaper" } } : { ok: true, data: {} },
    );
    g.ai.onRequest.initialPickModel = async (ctx: G) =>
      ctx.requestedModel === ctx.models("default")
        ? await g.utils.smartDecide({ mode: "pickModel", models: ctx.models.forDeciding() })
        : undefined;
    const models = [
      { alias: "default", id: "mdl_d", usageDescription: null, tags: [] },
      { alias: "cheaper", id: "mdl_c", usageDescription: "cheap", tags: [] },
    ];
    const ctx = {
      request: { lastUserMessage: "summarize this" },
      requestedModel: models[0],
      models,
      project: { timezone: "UTC" },
    };
    const out = (await entry(env).e.invoke(call("ai.onRequest.initialPickModel", { ctx }))) as G;
    expect(out.result).toBe("cheaper");
    const d = seen.find((s) => s.op === "ai.smart_decide")?.args as G;
    expect(d).toMatchObject({
      mode: "pickModel",
      candidates: ["cheaper"],
      input: "summarize this",
    });
  });

  test("utils.notify reaches notify.send with snake_case inputs", async () => {
    const { env, seen } = fake(() => ({ ok: true, data: { ok: true } }));
    g.crash.report = async () =>
      g.utils.notify("ops-ntfy", { title: "T", text: "x", severity: "error", dedupKey: "k1" });
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({ ok: true });
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops).toContainEqual({
      op: "notify.send",
      args: {
        integration: "ops-ntfy",
        title: "T",
        text: "x",
        severity: "error",
        url: undefined,
        dedup_key: "k1",
      },
    });
  });

  test("utils.cap.verify calls cap.verify and gives camelCase fields", async () => {
    const { env, seen } = fake(() => ({
      ok: true,
      data: {
        success: false,
        error: "Token expired",
        unavailable: false,
        action: null,
        risk_flags: ["datacenter"],
        behavior: null,
      },
    }));
    g.crash.report = async () => g.utils.cap.verify("cap", "key:id:token");
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      success: false,
      error: "Token expired",
      unavailable: false,
      action: null,
      riskFlags: ["datacenter"],
      behavior: null,
    });
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops).toContainEqual({
      op: "cap.verify",
      args: { integration: "cap", token: "key:id:token" },
    });
  });

  test("utils.adSpend: snake_case rows to ad_spend.upsert, query rows, state through the source ops", async () => {
    const { env, seen } = fake((op) =>
      op === "ad_spend.upsert"
        ? { ok: true, data: { written: 1, rejected: [] } }
        : op === "ad_spend.query"
          ? { ok: true, data: { rows: [{ platform: "tiktok_ads", spend: 12.5 }] } }
          : op === "ad_spend.report"
            ? {
                ok: true,
                data: { rows: [{ key: "campaign:google_ads:1", roas: 4 }], coverage_target: 0.8 },
              }
            : op === "ad_spend.diagnose"
              ? { ok: true, data: { ready: 3, total: 6 } }
              : op === "ad_spend_sources.get_state"
                ? { ok: true, data: { source_id: "ads_1", state: { cursor: "2026-12-04" } } }
                : { ok: true, data: { source_id: "ads_1", bytes: 23 } },
    );
    g.crash.report = async () => {
      const w = await g.utils.adSpend.upsert(
        "tiktok",
        [{ date: "2026-12-04", spend: 12.5, campaignId: "c1", platformConversionValue: 3 }],
        { replaceDates: true },
      );
      const rows = await g.utils.adSpend.query({
        from: "2026-12-01",
        to: "2026-12-04",
        groupBy: ["platform"],
      });
      const st = await g.utils.adSpend.state("tiktok");
      await g.utils.adSpend.setState("tiktok", { cursor: "2026-12-05" });
      const rep = await g.utils.adSpend.report({
        dateRange: { from: "-30d" },
        groupBy: "platform",
        goals: [{ event: "purchase", valueProperty: "amount", columns: { userId: "uid" } }],
      });
      const dx = await g.utils.adSpend.diagnose({ dateRange: { from: "-7d" } });
      return [
        w.written,
        rows[0].platform,
        st.cursor,
        rep.rows[0].roas,
        rep.coverageTarget,
        dx.ready,
      ];
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual([1, "tiktok_ads", "2026-12-04", 4, 0.8, 3]);
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops.find((o) => o.op === "ad_spend.report")?.args).toEqual({
      date_range: { from: "-30d" },
      group_by: "platform",
      goals: [{ event: "purchase", value_property: "amount", columns: { userId: "uid" } }],
    });
    expect(ops.find((o) => o.op === "ad_spend.diagnose")?.args).toEqual({
      date_range: { from: "-7d" },
    });
    expect(ops).toContainEqual({
      op: "ad_spend.upsert",
      args: {
        source: "tiktok",
        rows: [
          { date: "2026-12-04", spend: 12.5, campaign_id: "c1", platform_conversion_value: 3 },
        ],
        replace_dates: true,
      },
    });
    expect(ops.find((o) => o.op === "ad_spend.query")?.args).toMatchObject({
      group_by: ["platform"],
    });
    expect(ops).toContainEqual({
      op: "ad_spend_sources.set_state",
      args: { id: "tiktok", state: { cursor: "2026-12-05" } },
    });
  });

  test("utils.annotations: epoch ms to ISO for the annotations ops, rows back in script shape", async () => {
    const row = {
      id: "ann_1",
      text: "Launch",
      starts_at: "2026-12-01T10:00:00.000Z",
      ends_at: null,
      kind: "api",
      scope: "project",
      scope_id: null,
      env_id: null,
      tags: ["x"],
    };
    const { env, seen } = fake((op) =>
      op === "annotations.list"
        ? { ok: true, data: { annotations: [row], next: null } }
        : op === "annotations.delete"
          ? { ok: true, data: row }
          : { ok: true, data: row },
    );
    const at = Date.UTC(2026, 11, 1, 10);
    g.crash.report = async () => {
      const a = await g.utils.annotations.create({ text: "Launch", at, env: null, tags: ["x"] });
      const list = await g.utils.annotations.list({ from: at, tags: ["x"] });
      await g.utils.annotations.update("ann_1", { endAt: null });
      await g.utils.annotations.delete("ann_1");
      return [a, list.length];
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual([
      {
        id: "ann_1",
        text: "Launch",
        at,
        endAt: null,
        kind: "api",
        scope: "project",
        scopeId: null,
        env: null,
        tags: ["x"],
      },
      1,
    ]);
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops).toContainEqual({
      op: "annotations.create",
      args: { text: "Launch", starts_at: "2026-12-01T10:00:00.000Z", env_id: null, tags: ["x"] },
    });
    expect(ops).toContainEqual({
      op: "annotations.list",
      args: { from: "2026-12-01T10:00:00.000Z", tags: ["x"] },
    });
    expect(ops).toContainEqual({ op: "annotations.update", args: { id: "ann_1", ends_at: null } });
    expect(ops).toContainEqual({ op: "annotations.delete", args: { id: "ann_1" } });
  });

  test("utils.legal: issue with a new or known party, list, status and send", async () => {
    const row = {
      id: "lgd_1",
      number: "DPA-2026-0001",
      type: "dpa",
      title: "Data Processing Agreement",
      status: "ready",
      party_id: "lgp_1",
      party_name: "Example GmbH",
      current_version: 1,
      effective_at: "2026-12-10",
      expires_at: null,
      tags: [],
    };
    const shown = {
      id: "lgd_1",
      number: "DPA-2026-0001",
      type: "dpa",
      title: "Data Processing Agreement",
      status: "ready",
      partyId: "lgp_1",
      partyName: "Example GmbH",
      version: 1,
      effectiveAt: "2026-12-10",
      expiresAt: null,
      tags: [],
    };
    const envelope = {
      id: "lge_1",
      status: "completed",
      version: 1,
      sent_at: "2026-12-10T09:00:00Z",
      expires_at: "2027-01-09T09:00:00Z",
      completed_at: "2026-12-11T09:00:00Z",
      sha256: "cd",
    };
    const sent = {
      id: "lge_1",
      status: "completed",
      sentAt: "2026-12-10T09:00:00Z",
      expiresAt: "2027-01-09T09:00:00Z",
      signedAt: "2026-12-11T09:00:00Z",
      sha256: "cd",
    };
    const { env, seen } = fake((op, args) =>
      op === "legal_envelopes.request"
        ? { ok: true, data: envelope }
        : op === "legal_documents.list"
          ? { ok: true, data: { documents: [row], next: null } }
          : op === "legal_documents.get"
            ? {
                ok: true,
                data: {
                  document: row,
                  version: null,
                  envelope: args.id === "lgd_1" ? envelope : null,
                },
              }
            : { ok: true, data: { document: row, version: { version: 1, sha256: "ab" } } },
    );
    g.crash.report = async () => [
      await g.utils.legal.issue("ket-dpa", {
        party: { legalName: "Example GmbH", vatNumber: "DE1" },
        effectiveAt: "2026-12-10",
      }),
      await g.utils.legal.issue("ket-dpa", { party: "lgp_1" }),
      await g.utils.legal.documents({ type: "dpa", party: "lgp_1" }),
      await g.utils.legal.status("DPA-2026-0001"),
      await g.utils.legal.status("lgd_1"),
      await g.utils.legal.send("lgd_1", {
        signers: [
          { name: "Erika Muster", email: "e@example.com" },
          { memberId: "mem_1", auto: true },
        ],
        expiryDays: 14,
      }),
    ];
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual([
      { ...shown, sha256: "ab" },
      { ...shown, sha256: "ab" },
      [shown],
      { ...shown, sha256: null, envelope: null },
      { ...shown, sha256: null, envelope: sent },
      sent,
    ]);
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops).toContainEqual({
      op: "legal_documents.create",
      args: {
        template: "ket-dpa",
        party: { legal_name: "Example GmbH", vat_number: "DE1" },
        effective_at: "2026-12-10",
        render: true,
      },
    });
    expect(ops).toContainEqual({
      op: "legal_documents.create",
      args: { template: "ket-dpa", party_id: "lgp_1", render: true },
    });
    expect(ops).toContainEqual({
      op: "legal_documents.list",
      args: { type: "dpa", party_id: "lgp_1" },
    });
    expect(ops).toContainEqual({ op: "legal_documents.get", args: { id: "DPA-2026-0001" } });
    expect(ops).toContainEqual({
      op: "legal_envelopes.request",
      args: {
        document_id: "lgd_1",
        signers: [
          { name: "Erika Muster", email: "e@example.com" },
          { member_id: "mem_1", auto: true },
        ],
        expiry_days: 14,
      },
    });
  });

  test("utils.ket: each method is the peer's Op; users go by appId, a missing one is null", async () => {
    const json = { columns: [{ name: "n", type: "Int64" }], rows: [[3]] };
    const { env, seen } = fake((op, args) => {
      if (op !== "ket_peers.op") return { ok: true, data: { via: op } };
      switch (args.op) {
        case "users.get":
          return args.user.app_id === "gone"
            ? {
                ok: false,
                error: {
                  code: "not_found",
                  message: "user not found",
                  details: { remote_code: "not_found", remote_details: { field: "user" } },
                },
              }
            : {
                ok: true,
                data: {
                  user_id: "usr_r",
                  app_user_id: "a1",
                  first_seen: "2026-01-01T00:00:00Z",
                  properties: { plan: "pro" },
                },
              };
        case "flags.evaluate":
          return { ok: true, data: { version: 1, flags: { beta: { value: true } } } };
        case "computed.get":
          return { ok: true, data: { value: args.input.key === "none" ? null : 5 } };
        case "insights.export":
          return {
            ok: true,
            data: {
              name: "x.json",
              content_type: "application/json",
              rows: 1,
              truncated: false,
              content_base64: btoa(JSON.stringify(json)),
            },
          };
        case "events.capture":
          return args.input.events[0].event === "bad"
            ? {
                ok: true,
                data: { rejected: [{ code: "invalid_event", message: "no such event" }] },
              }
            : { ok: true, data: { accepted: 1, rejected: [] } };
        default:
          return { ok: true, data: { done: args.op } };
      }
    });
    await runIn(new Inv(env, "inv_9", Date.now() + 5000), async () => {
      const p = g.utils.ket.connect("partner", { env: "shop/prod" });
      expect(p.name).toBe("partner");
      expect(await p.op("flags.list", { limit: 1 }, { wait: true, timeoutMs: 50 })).toEqual({
        done: "flags.list",
      });
      await p.sql("SELECT 1", { a: 1 }, { dialect: "raw", env: "x" });
      await p.info();
      expect(await p.users.get({ appId: "a1" })).toEqual({
        id: "usr_r",
        appId: "a1",
        createdAt: Date.parse("2026-01-01T00:00:00Z"),
        lastSeenAt: null,
        props: { plan: "pro" },
      });
      expect(await p.users.get({ appId: "gone" })).toBeNull();
      expect(await p.flags.get("beta", { id: "usr_local", appId: "a1" })).toBe(true);
      expect(await p.flags.get("absent")).toBeUndefined();
      await p.flags.override({ appId: "a1" }, "beta", "on", { ttlMs: 9 });
      await p.flags.override({ appId: "a1" }, "beta", null);
      expect(await p.computed.get("k", { user: { appId: "a1" } })).toBe(5);
      expect(await p.computed.get("none")).toBeUndefined();
      await p.computed.set("k", 1, { ttlMs: 5 });
      await p.computed.delete("k");
      expect((await p.insights.run("ins_1", { range: "7d" })).data).toEqual([[3]]);
      const { id } = await p.events.trigger("buy", {
        user: { appId: "a1" },
        props: { n: 1 },
        ts: 7,
      });
      expect(id).toMatch(/^evt_[0-9a-f]{32}$/);
      await p.events.trigger("anon");
      await expect(p.events.trigger("bad")).rejects.toMatchObject({ code: "invalid_input" });
      // a local user without an appId has no id on the other instance
      await expect(p.users.get({ id: "usr_local", kv: {} })).rejects.toMatchObject({
        code: "invalid_input",
      });
    });
    const ops = seen.filter((s) => s.op === "ket_peers.op").map((s) => s.args as G);
    expect(ops[0]).toMatchObject({
      peer: "partner",
      op: "flags.list",
      input: { limit: 1 },
      env: "shop/prod",
      wait: true,
      timeout_ms: 50,
    });
    expect(seen.find((s) => s.op === "ket_peers.sql")?.args).toMatchObject({
      peer: "partner",
      query: "SELECT 1",
      params: { a: 1 },
      dialect: "raw",
      env: "x",
    });
    const one = (op: string) => ops.find((a) => a.op === op) as G;
    expect(one("users.get")).toMatchObject({ user: { app_id: "a1" }, input: {} });
    expect(one("flags.evaluate").input).toEqual({
      keys: ["beta"],
      context: { user: { appId: "a1" } },
    });
    expect(one("flags.set_user_override").input).toEqual({ key: "beta", variant: "on", ttl_ms: 9 });
    expect(one("flags.clear_user_override").input).toEqual({ key: "beta" });
    expect(one("insights.export").input).toMatchObject({
      insight_id: "ins_1",
      store: false,
      inline: true,
    });
    const [buy, anon] = ops.filter((a) => a.op === "events.capture").map((a) => a.input.events[0]);
    expect(buy).toMatchObject({ event: "buy", app_user_id: "a1", properties: { n: 1 }, ts: 7 });
    expect(anon.anonymous_id).toBe(`ket:${anon.uuid}`);
  });

  test("utils.ket: users.get throws when the peer or its environment is missing, never null", async () => {
    for (const details of [
      { reason: "peer", peer: "partnr" },
      { remote_code: "not_found", remote_details: {} },
      undefined,
    ]) {
      const { env } = fake(() => ({
        ok: false,
        error: { code: "not_found", message: "not found", details },
      }));
      await runIn(new Inv(env, "inv_9", Date.now() + 5000), async () => {
        await expect(
          g.utils.ket.connect("partnr").users.get({ appId: "a1" }),
        ).rejects.toMatchObject({ code: "not_found" });
      });
    }
  });

  test("utils.obs: instant or range, TraceQL metrics by step, sources within the hook's deadline", async () => {
    const { env, seen } = fake((op) => ({
      ok: true,
      data: op === "obs.sources" ? { sources: [{ name: "local" }] } : {},
    }));
    await runIn(new Inv(env, "inv_9", Date.now() + 2000), async () => {
      const { obs } = g.utils;
      await obs.query({ shape: "labels", query: { signal: "logs" }, sources: "all" });
      await obs.query({ shape: "labels", query: {}, sources: ["local"], timeoutMs: 20 });
      expect(await obs.sources()).toEqual([{ name: "local" }]);
      await obs.promql("up", { end: 0 });
      await obs.promql("up", { start: 0, end: 60_000, stepMs: 15_000 });
      await obs.logql("{}", { start: 0, limit: 5 });
      await obs.traceql("{}");
      await obs.traceql("{} | rate()", { stepMs: 1000 });
    });
    const args = seen.map((s) => s.args as G);
    expect(args[0].sources).toBeUndefined();
    expect(args[0].timeout_ms).toBeGreaterThan(1000);
    expect(args[0].timeout_ms).toBeLessThanOrEqual(2000);
    expect(args[1]).toMatchObject({ sources: ["local"], timeout_ms: 100 });
    expect(args[3]).toMatchObject({ kind: "query", time: "1970-01-01T00:00:00.000Z" });
    expect(args[4]).toMatchObject({ kind: "query_range", step_s: 15 });
    expect(args[5]).toMatchObject({ kind: "query_range", limit: 5 });
    expect(args[6].kind).toBe("search");
    expect(args[7]).toMatchObject({ kind: "metrics", step_s: 1 });
  });

  test("utils.metrics: KRM series without gaps, latest, promql kinds, monitors (null when missing)", async () => {
    const mon = {
      id: "krm_1",
      name: "web-1",
      state: "online",
      last_seen_at: "2026-12-09T10:00:00Z",
      agent_version: "1.4.0",
      os: "linux",
      arch: "x86_64",
      labels: { role: "web" },
    };
    const { env, seen } = fake((op) =>
      op === "krm_metrics.query"
        ? {
            ok: true,
            data: {
              series: [
                {
                  monitor: "web-1",
                  labels: { state: "user" },
                  points: [
                    [1000, 0.5],
                    [61000, null],
                  ],
                },
              ],
            },
          }
        : op === "krm_metrics.latest"
          ? {
              ok: true,
              data: { points: [{ metric: "m", monitor: "web-1", labels: {}, ts: 5, value: 1 }] },
            }
          : op === "krm_monitors.list"
            ? { ok: true, data: { monitors: [mon], next: null } }
            : op === "krm_monitors.get"
              ? { ok: false, error: { code: "not_found", message: "no monitor" } }
              : { ok: true, data: { resultType: "vector", result: [] } },
    );
    g.feedback.submitted = async () => {
      const s = await g.utils.metrics.query({
        metric: "system.cpu.utilization",
        monitors: ["web-*"],
        groupBy: ["monitor"],
        since: 0,
        until: 120_000,
        stepMs: 60_000,
      });
      const l = await g.utils.metrics.latest({ metric: "m" });
      await g.utils.metrics.promql("up", { at: 0 });
      await g.utils.metrics.promql("up", { since: 0, until: 60_000, stepMs: 15_000 });
      const ms = await g.utils.metrics.monitors.list({ state: "online" });
      const missing = await g.utils.metrics.monitors.get("db-9");
      return [s, l[0].value, ms[0], missing];
    };
    const out = (await entry(env).e.invoke(call("feedback.submitted"))) as G;
    expect(out.result).toEqual([
      [
        {
          metric: "system.cpu.utilization",
          monitor: "web-1",
          labels: { state: "user" },
          points: [{ ts: 1000, value: 0.5 }],
        },
      ],
      1,
      {
        id: "krm_1",
        name: "web-1",
        state: "online",
        lastSeenAt: Date.parse("2026-12-09T10:00:00Z"),
        version: "1.4.0",
        os: "linux",
        arch: "x86_64",
        labels: { role: "web" },
      },
      null,
    ]);
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops.find((o) => o.op === "krm_metrics.query")?.args).toMatchObject({
      group_by: ["monitor"],
      from: "1970-01-01T00:00:00.000Z",
      to: "1970-01-01T00:02:00.000Z",
      step_s: 60,
    });
    expect(ops.filter((o) => o.op === "obs.promql").map((o) => o.args)).toMatchObject([
      { kind: "query", query: "up", time: "1970-01-01T00:00:00.000Z" },
      { kind: "query_range", query: "up", step_s: 15 },
    ]);
  });

  test("krm hooks register under their family ids", async () => {
    g.krm.statusChanged = () => {};
    g.krm.checkChanged.background = () => {};
    g.krm.configApplied = () => {};
    const m = (await entry(fake().env).e.manifest()) as G;
    expect(m.hooks.map((h: G) => h.id).sort()).toEqual([
      "krm.checkChanged.background",
      "krm.configApplied",
      "krm.statusChanged",
    ]);
  });

  test("railway hooks register under their family ids; utils.railway calls its bridge ops", async () => {
    g.railway.deployChanged = () => {};
    g.railway.replicasChanged.background = () => {};
    g.railway.scaleApplied = () => {};
    const m = (await entry(fake().env).e.manifest()) as G;
    expect(m.hooks.map((h: G) => h.id).sort()).toEqual([
      "railway.deployChanged",
      "railway.replicasChanged.background",
      "railway.scaleApplied",
    ]);

    const { env, seen } = fake((op) =>
      op === "railway_edge.http_log"
        ? { ok: false, error: { code: "not_found", message: "no log" } }
        : op === "railway_scale.apply"
          ? { ok: false, error: { code: "forbidden_capability", message: "railway:admin" } }
          : { ok: true, data: op === "railway.replicas" ? [{ id: "r1" }] : { detected: true } },
    );
    g.feedback.submitted = async () => {
      const st = await g.utils.railway.status();
      const rs = await g.utils.railway.replicas({ service: "api" });
      const log = await g.utils.railway.edgeLog("req_1");
      const err = await g.utils.railway.scale.apply({ "us-west2": 2 }).catch((e: G) => e.code);
      return [st.detected, rs[0].id, log, err];
    };
    const out = (await entry(env).e.invoke(call("feedback.submitted"))) as G;
    expect(out.result).toEqual([true, "r1", null, "forbidden_capability"]);
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops.find((o) => o.op === "railway.replicas")?.args).toEqual({ service: "api" });
    expect(ops.find((o) => o.op === "railway_scale.apply")?.args).toMatchObject({
      layout: { "us-west2": 2 },
    });
  });

  test("cloudflare hooks register under their family ids; utils.cloudflare calls its bridge ops", async () => {
    g.cloudflare.workerException = () => {};
    g.cloudflare.deployChanged.background = () => {};
    g.cloudflare.deliveryChanged = () => {};
    const m = (await entry(fake().env).e.manifest()) as G;
    expect(m.hooks.map((h: G) => h.id).sort()).toEqual([
      "cloudflare.deliveryChanged",
      "cloudflare.deployChanged.background",
      "cloudflare.workerException",
    ]);

    const row = {
      edge_request_id: "230b030023ae2822",
      ts: "2026-12-10T10:00:00.000Z",
      method: "GET",
      host: "example.com",
      path: "/a",
      status: 403,
      edge_region: "SJC",
      total_ms: 3,
      cloudflare: { origin_status: null, security_action: "block", worker_script: "api" },
    };
    const { env, seen } = fake((op, args) => {
      if (op === "cloudflare_edge.http_log")
        return args.id === "gone"
          ? { ok: false, error: { code: "not_found", message: "no row" } }
          : { ok: true, data: { http_log: args.id === "worker-only" ? null : row } };
      if (op === "cloudflare.set_worker_export")
        return { ok: false, error: { code: "forbidden_capability", message: "cloudflare:admin" } };
      return { ok: true, data: [{ id: op }] };
    });
    g.feedback.submitted = async () => {
      const cf = g.utils.cloudflare;
      const log = await cf.edgeLog("230b030023ae2822-SJC");
      return [
        (await cf.destinations())[0].id,
        (await cf.workers())[0].id,
        (await cf.logpushJobs())[0].id,
        log,
        await cf.edgeLog("gone"),
        await cf.edgeLog("worker-only"),
        await cf.setWorkerExport("api", { traces: true }).catch((e: G) => e.code),
      ];
    };
    const out = (await entry(env).e.invoke(call("feedback.submitted"))) as G;
    expect(out.result).toEqual([
      "cloudflare.destinations",
      "cloudflare.workers",
      "cloudflare.logpush_jobs",
      {
        rayId: "230b030023ae2822",
        ts: Date.parse(row.ts),
        method: "GET",
        host: "example.com",
        path: "/a",
        status: 403,
        originStatus: null,
        colo: "SJC",
        cacheStatus: null,
        securityAction: "block",
        workerScript: "api",
        totalMs: 3,
      },
      null,
      null,
      "forbidden_capability",
    ]);
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops.find((o) => o.op === "cloudflare.set_worker_export")?.args).toMatchObject({
      worker: "api",
      traces: true,
    });
  });

  test("utils.app.db: sql, mongo collections, http replies gain json()/text()", async () => {
    const { env, seen } = fake((_op, args) => {
      if (args.kind_op === "get")
        return {
          ok: true,
          data: { status: 200, headers: {}, body: '{"id":42}', truncated: false },
        };
      if (args.kind_op === "head")
        return {
          ok: true,
          data: { status: 204, headers: {}, body: { $base64: "aGk=" }, truncated: false },
        };
      return { ok: true, data: args.kind_op === "hget" ? "v" : { rows: [] } };
    });
    g.crash.report = async () => {
      const db = g.utils.app.db("main");
      const r = await db.get("/customers/42");
      const h = await db.head("/x");
      return {
        rows: await db.query("SELECT 1", [], { maxRows: 5 }),
        doc: await db.collection("users").findOne({ a: 1 }),
        redis: await db.hget("k", "f"),
        status: r.status,
        json: r.json(),
        text: h.text(),
      };
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toMatchObject({ redis: "v", status: 200, json: { id: 42 }, text: "hi" });
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]).map((o) => o.args as G);
    expect(ops).toContainEqual(
      expect.objectContaining({
        kind_op: "sql.query",
        payload: { sql: "SELECT 1", params: [] },
        max_rows: 5,
      }),
    );
    expect(ops).toContainEqual(
      expect.objectContaining({
        kind_op: "collection.findOne",
        payload: { collection: "users", args: [{ a: 1 }] },
      }),
    );
  });

  test("snapshot ModelRefs are interned: ctx.requestedModel === ctx.models(alias) (03 §8 ex. 1)", async () => {
    const { env } = fake();
    g.ai.onRequest.initialPickModel = (ctx: G) => ({
      requested: ctx.requestedModel === ctx.models("default"),
      convo: ctx.conversation.model === ctx.models("cheaper"),
      raw: ctx.model,
    });
    const models = [
      { alias: "default", id: "mdl_d", tags: [] },
      { alias: "cheaper", id: "mdl_c", tags: [] },
    ];
    const out = (await entry(env).e.invoke(
      call("ai.onRequest.initialPickModel", {
        ctx: {
          requestedModel: { alias: "default", id: "mdl_d" },
          model: { alias: null, id: "raw:x/y" },
          conversation: { id: "cnv_1", model: { alias: "cheaper", id: "mdl_c" } },
        },
        config: { v: 1, vars: {}, models, clients: [] },
      }),
    )) as G;
    expect(out.result).toEqual({
      requested: true,
      convo: true,
      raw: { alias: null, id: "raw:x/y" },
    });
  });

  test("ModelRef ids are late-bound placeholders: setModel, ai.complete and resolveAlias keep them (R-27)", async () => {
    const { env, seen } = fake();
    g.ai.onRequest.initialPickModel = async (ctx: G) => {
      ctx.conversation.setModel(ctx.models("cheaper"));
      await g.ai.complete({ model: ctx.models("cheaper"), messages: [] });
      return ctx.models("cheaper");
    };
    g.ai.onRequest.resolveAlias = (ctx: G) =>
      ctx.alias === "a" ? ctx.models("cheaper") : undefined;
    const models = [{ alias: "cheaper", id: "$$ket:alias=cheaper", resolvedId: "mdl_c", tags: [] }];
    const ctx = { models, conversation: { id: "cnv_1", model: null } };
    const out = (await entry(env).e.invoke(call("ai.onRequest.initialPickModel", { ctx }))) as G;
    expect(out.result).toMatchObject({ id: "$$ket:alias=cheaper", resolvedId: "mdl_c" });
    expect(out.effects).toContainEqual({
      t: "ai.conversation.set_model",
      model: "$$ket:alias=cheaper",
    });
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops.find((o) => o.op === "ai.complete")?.args).toMatchObject({
      model_alias: "$$ket:alias=cheaper",
    });
    const r = (await entry(env).e.invoke(
      call("ai.onRequest.resolveAlias", { ctx: { models, alias: "a" } }),
    )) as G;
    expect(r.result).toMatchObject({ id: "$$ket:alias=cheaper" });
  });

  test("ctx.textModelInference / embeddingModelInference send ai.inference and return the OpenAI object (R-29)", async () => {
    const completion = {
      object: "chat.completion",
      choices: [{ index: 0, message: { role: "assistant", content: "hi" }, finish_reason: "stop" }],
      ket: { requestId: "air_1", droppedParams: ["seed"] },
    };
    const { env, seen } = fake((op, args) =>
      op === "ai.inference"
        ? { ok: true, data: args.kind === "chat" ? completion : { object: "list", data: [] } }
        : { ok: true, data: {} },
    );
    let got: G[] = [];
    g.crash.report = async (ctx: G) => {
      got = [
        await ctx.textModelInference(
          ctx.models("cheaper"),
          { messages: [{ role: "user", content: "x" }], seed: 1 },
          { timeoutMs: 900 },
        ),
        await ctx.embeddingModelInference("oai/emb", { input: ["a"] }),
      ];
    };
    const models = [{ alias: "cheaper", id: "$$ket:alias=cheaper", resolvedId: "mdl_c", tags: [] }];
    await entry(env).e.invoke(call("crash.report", { ctx: { models } }));
    expect(got[0]).toEqual(completion);
    expect(got[1]).toEqual({ object: "list", data: [] });
    const ops = seen.flatMap((s) => s.ops ?? [{ op: s.op, args: s.args }]);
    expect(ops.filter((o) => o.op === "ai.inference").map((o) => o.args)).toEqual([
      {
        kind: "chat",
        model: "$$ket:alias=cheaper",
        body: { messages: [{ role: "user", content: "x" }], seed: 1 },
        timeout_ms: 900,
      },
      { kind: "embeddings", model: "oai/emb", body: { input: ["a"] } },
    ]);
  });

  test("utils helpers", async () => {
    let u: G = {};
    g.crash.report = () => {
      u = g.utils;
    };
    await entry(fake().env).e.invoke(call("crash.report"));
    expect(u.time("2026-01-01T00:00:00Z")).toBe(Date.UTC(2026, 0, 1));
    expect(u.time(1_700_000_000)).toBe(1_700_000_000_000);
    expect(u.time("nope")).toBeNull();
    expect([u.int("12px"), u.int("x", 7), u.float("1.5e1"), u.bool("YES"), u.bool(0)]).toEqual([
      12,
      7,
      15,
      true,
      false,
    ]);
    expect(u.clamp(9, 0, 5)).toBe(5);
    expect(u.hash("a")).toBe("ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb");
    expect(u.bucket("u1", "s")).toBe(u.bucket("u1", "s"));
    expect(u.days(2)).toBe(172_800_000);
  });

  test("verifyHmac: standard-webhooks and raw", async () => {
    const secret = `whsec_${Buffer.from("k3y").toString("base64")}`;
    const { createHmac } = await import("node:crypto");
    const ts = String(Math.floor(Date.now() / 1000));
    const sig = createHmac("sha256", "k3y").update(`m1.${ts}.body`).digest("base64");
    const raw = createHmac("sha256", secret).update("body").digest("hex");
    const { env } = fake(() => ({ ok: true, data: { value: secret } }));
    g.crash.report = async () => ({
      std: await g.utils.verifyHmac({
        secret: "s",
        payload: "body",
        scheme: "standard-webhooks",
        headers: { "webhook-id": "m1", "webhook-timestamp": ts, "webhook-signature": `v1,${sig}` },
      }),
      stdBad: await g.utils.verifyHmac({
        secret: "s",
        payload: "bodyX",
        scheme: "standard-webhooks",
        headers: { "webhook-id": "m1", "webhook-timestamp": ts, "webhook-signature": `v1,${sig}` },
      }),
      raw: await g.utils.verifyHmac({ secret: "s", payload: "body", signature: raw }),
    });
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({ std: true, stdBad: false, raw: true });
  });
});

describe("traces (03 §14.2)", () => {
  test("every bridge op gets a span {op, start_offset_us, dur_us, status}; batched ops share the call's timing", async () => {
    g.crash.report = async (ctx: G) => {
      await Promise.all([ctx.user.kv.get("a"), ctx.user.kv.get("b")]);
      await ctx.user.kv.get("c").catch(() => {});
      return "ok";
    };
    const { env } = fake((_op, args) =>
      args.keys?.[0] === "c"
        ? { ok: false, error: { code: "not_found" } }
        : { ok: true, data: { values: {} } },
    );
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.spans).toHaveLength(3);
    expect(out.spans.map((s: G) => s.status)).toEqual(["ok", "ok", "not_found"]);
    for (const s of out.spans) {
      expect(s.op).toBe("user.kv.get");
      expect(s.start_offset_us).toBeGreaterThanOrEqual(0);
      expect(s.dur_us).toBeGreaterThanOrEqual(0);
    }
    expect(out.spans[0].start_offset_us).toBe(out.spans[1].start_offset_us);
    expect(out.spans[2].start_offset_us).toBeGreaterThanOrEqual(out.spans[0].start_offset_us);
  });

  test("utils.trace (13 §23): script spans with attributes and events, errors marked, requestId", async () => {
    g.crash.report = async (ctx: G) => {
      const id = g.utils.trace.requestId;
      g.utils.trace.event("alone", { n: 1 });
      const v = await g.utils.trace.span(
        "score",
        async () => {
          g.utils.trace.event("half", { at: "mid", bad: { nested: true } });
          await ctx.user.kv.get("a");
          return 7;
        },
        { model: "m", long: "x".repeat(2000) },
      );
      await g.utils.trace
        .span("boom", () => {
          throw new Error("no");
        })
        .catch(() => {});
      return { id, v };
    };
    const { env } = fake(() => ({ ok: true, data: { values: {} } }));
    const out = (await entry(env).e.invoke(call("crash.report", { requestId: "req_abc" }))) as G;
    expect(out.result).toEqual({ id: "req_abc", v: 7 });
    const user = out.spans.filter((s: G) => s.kind === "user");
    expect(user.map((s: G) => [s.op, s.status])).toEqual([
      ["alone", "ok"],
      ["score", "ok"],
      ["boom", "error"],
    ]);
    const score = user[1];
    expect(score.attrs.model).toBe("m");
    expect(score.attrs.long).toHaveLength(1024);
    expect(score.events).toEqual([
      { name: "half", offset_us: expect.any(Number), attrs: { at: "mid" } },
    ]);
    // the bridge call inside the span is still its own span
    expect(out.spans.some((s: G) => s.op === "user.kv.get" && s.kind === undefined)).toBe(true);
  });

  test("utils.trace outside a request: requestId null, span just runs", async () => {
    g.crash.report = async () => ({
      id: g.utils.trace.requestId,
      v: await g.utils.trace.span("x", () => 1),
    });
    const { env } = fake(() => ({ ok: true, data: {} }));
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({ id: null, v: 1 });
    expect(await g.utils.trace.span("y", () => 2)).toBe(2);
  });
});

describe("experiments", () => {
  test("experiments.* reach their bridge ops with the Op inputs", async () => {
    const { env, seen } = fake((op) => {
      if (op === "experiments.results")
        return { ok: true, data: { results: [{ computed_at: "t" }], next: null } };
      if (op === "experiments.compute")
        return { ok: true, data: { result: { engine: "frequentist" } } };
      if (op === "experiments.conclude")
        return { ok: true, data: { experiment: { key: "e" }, flag: null } };
      return { ok: true, data: { n_per_arm: 10 } };
    });
    g.crash.report = async () => {
      const latest = await g.experiments.results("e");
      const res = await g.experiments.compute({ control: "off", variants: [], metrics: [] });
      const done = await g.experiments.conclude("e", "on", { applyFlag: false });
      const power = await g.experiments.power({ metric: "m", nPerArm: 1000 });
      await g.experiments.readout("e");
      await g.experiments.restart("e");
      return { latest, res, done, power };
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      latest: { computed_at: "t" },
      res: { engine: "frequentist" },
      done: { key: "e" },
      power: { n_per_arm: 10 },
    });
    const ops = seen.flatMap((s) =>
      s.kind === "call" ? [{ op: s.op, args: s.args }] : (s.ops ?? []),
    );
    expect(ops.map((o) => o.op)).toEqual([
      "experiments.results",
      "experiments.compute",
      "experiments.conclude",
      "experiments.power",
      "experiments.readout",
      "experiments.restart",
    ]);
    expect(ops[4]?.args).toEqual({ id: "e" });
    expect(ops[0]?.args).toEqual({ id: "e", limit: 1 });
    expect(ops[2]?.args).toEqual({ id: "e", variant: "on", apply_flag: false });
    expect(ops[3]?.args).toEqual({ metric: "m", n_per_arm: 1000 });
  });
});

describe("flag schedules and guards", () => {
  test("schedule, scheduledChange and checkGuards reach their bridge ops with the Op inputs", async () => {
    const { env, seen } = fake(() => ({ ok: true, data: { id: "fsc_1" } }));
    g.crash.report = async () => {
      await g.flags.flag("f").schedule({ enabled: true }, { at: "2026-12-01T09:00:00Z" });
      await g.flags.flag("f").scheduledChanges({ status: "pending" });
      await g.flags.scheduledChange("fsc_1").update({ at: "2026-12-02T09:00:00Z" });
      await g.flags.scheduledChange("fsc_1").cancel("no");
      await g.flags.flag("f").rollout("r2").checkGuards({ dryRun: true });
      return "ok";
    };
    await entry(env).e.invoke(call("crash.report"));
    const ops = seen.flatMap((s) =>
      s.kind === "call" ? [{ op: s.op, args: s.args }] : (s.ops ?? []),
    );
    expect(ops).toEqual([
      {
        op: "flags.schedule_change",
        args: { key: "f", patch: { enabled: true }, run_at: "2026-12-01T09:00:00Z" },
      },
      { op: "flags.list_scheduled_changes", args: { status: "pending", key: "f" } },
      {
        op: "flags.update_scheduled_change",
        args: { id: "fsc_1", run_at: "2026-12-02T09:00:00Z" },
      },
      { op: "flags.cancel_scheduled_change", args: { id: "fsc_1", comment: "no" } },
      { op: "flags.check_rollout_guards", args: { key: "f", rule_id: "r2", dry_run: true } },
    ]);
  });
});

describe("policies", () => {
  test("policies.policy(k) reaches the policies.* bridge ops with the Op inputs", async () => {
    const { env, seen } = fake((op) => {
      if (op === "policies.fit")
        return { ok: true, data: { id: "pol_1", queued: true, model: null } };
      if (op === "policies.model") return { ok: true, data: { version: 2, biased: true } };
      return { ok: true, data: { key: "checkout" } };
    });
    g.crash.report = async () => {
      const p = g.policies.policy("checkout");
      await p.update({
        preset: "conservative",
        deltaSource: "randomized",
        targets: [{ key: "buyer", weight: 2 }],
      });
      const fit = await p.fit({ wait: false });
      const model = await p.model();
      return { fit, model };
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      fit: { id: "pol_1", queued: true, model: null },
      model: { version: 2, biased: true },
    });
    const ops = seen.flatMap((s) =>
      s.kind === "call" ? [{ op: s.op, args: s.args }] : (s.ops ?? []),
    );
    expect(ops.map((o) => o.op)).toEqual(["policies.update", "policies.fit", "policies.model"]);
    expect(ops[0]?.args).toEqual({
      id: "checkout",
      preset: "conservative",
      delta_source: "randomized",
      target_weights: { buyer: 2 },
    });
    expect(ops[1]?.args).toEqual({ id: "checkout", wait: false });
    expect(ops[2]?.args).toEqual({ id: "checkout" });
  });
});

describe("policy serving", () => {
  test("assignment, explain, lifecycle, assign and preview reach their Ops", async () => {
    const { env, seen } = fake((op) => {
      if (op === "policies.assignment")
        return { ok: true, data: { assignment: { banner: "ten" }, model_version: 3 } };
      if (op === "policies.explain") return { ok: true, data: { reason: "policy", biased: false } };
      if (op === "policies.assign")
        return { ok: true, data: { id: "pol_1", queued: true, busy: false, run: null } };
      return { ok: true, data: { key: "checkout" } };
    });
    g.crash.report = async () => {
      const p = g.policies.policy("checkout");
      const a = await p.assignment({ id: "usr_1", appId: "u42" });
      const e = await p.explain("usr_2");
      await p.update({ status: "paused" });
      await p.update({ exploreBp: 500, holdoutBp: 1000, status: "active" });
      await p.halt({ note: "refunds" });
      const run = await p.assign({ mode: "incremental" });
      await p.preview({ sample: 50, minMarginZ: 2 });
      return { a, e, run };
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      a: { banner: "ten" },
      e: { reason: "policy", biased: false },
      run: { id: "pol_1", queued: true, busy: false, run: null },
    });
    const ops = seen.flatMap((s) =>
      s.kind === "call" ? [{ op: s.op, args: s.args }] : (s.ops ?? []),
    );
    expect(ops.map((o) => o.op)).toEqual([
      "policies.assignment",
      "policies.explain",
      "policies.pause",
      "policies.update",
      "policies.start",
      "policies.halt",
      "policies.assign",
      "policies.preview",
    ]);
    expect(ops[0]?.args).toEqual({ id: "checkout", user_id: "usr_1", app_user_id: "u42" });
    expect(ops[1]?.args).toEqual({ id: "checkout", user_id: "usr_2" });
    expect(ops[3]?.args).toEqual({ id: "checkout", explore_bp: 500, holdout_bp: 1000 });
    expect(ops[5]?.args).toEqual({ id: "checkout", note: "refunds" });
    expect(ops[6]?.args).toEqual({ id: "checkout", mode: "incremental" });
    expect(ops[7]?.args).toEqual({ id: "checkout", sample: 50, min_margin_z: 2 });
  });
});

describe("dataset.preprocess (04 §15.3)", () => {
  test("ai.dataset.preprocess registers the hook and returns the transformed batch", async () => {
    const { env } = fake();
    g.ai.dataset.preprocess = (ctx: G) =>
      ctx.entries
        .filter((e: G) => e.expected)
        .map((e: G) => ({ ...e, expected: e.expected.trim() }));
    const m = (await entry(env).e.manifest()) as G;
    expect(m.hooks.map((h: G) => h.id)).toContain("dataset.preprocess");
    const out = (await entry(env).e.invoke({
      ...call("dataset.preprocess"),
      ctx: {
        user: null,
        project: { timezone: "UTC" },
        entries: [
          { id: "dsi_1", input: "a", expected: " x " },
          { id: "dsi_2", input: "b" },
        ],
      },
    })) as G;
    expect(out.result).toEqual([{ id: "dsi_1", input: "a", expected: "x" }]);
  });
});

describe("policy hooks and evaluation", () => {
  test("target/decide register the keyed hooks; results and check reach their Ops", async () => {
    const { env, seen } = fake((op) =>
      op === "policies.check"
        ? { ok: true, data: { halted: true, status: "halted" } }
        : { ok: true, data: { halted: false, status: "active" } },
    );
    g.policies.policy("checkout").target = () => ({ dims: { "evt:buy": 2 } });
    g.policies.policy("checkout").decide = (ctx: G) =>
      Object.fromEntries(ctx.batch.map((u: G) => [u.userId, null]));
    g.crash.report = async () => {
      const p = g.policies.policy("checkout");
      return { r: await p.results(), c: await p.check() };
    };
    const m = (await entry(env).e.manifest()) as G;
    expect(m.hooks.map((h: G) => h.id)).toEqual(
      expect.arrayContaining(["policies.target:checkout", "policies.decide:checkout"]),
    );
    const t = (await entry(env).e.invoke(call("policies.target:checkout"))) as G;
    expect(t.result).toEqual({ dims: { "evt:buy": 2 } });
    const d = (await entry(env).e.invoke({
      ...call("policies.decide:checkout"),
      ctx: {
        user: null,
        project: { timezone: "UTC" },
        batch: [{ userId: "usr_1" }, { userId: "usr_2" }],
      },
    })) as G;
    expect(d.result).toEqual({ usr_1: null, usr_2: null });
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      r: { halted: false, status: "active" },
      c: { halted: true, status: "halted" },
    });
    const ops = seen.flatMap((s) =>
      s.kind === "call" ? [{ op: s.op, args: s.args }] : (s.ops ?? []),
    );
    expect(ops).toEqual([
      { op: "policies.results", args: { id: "checkout" } },
      { op: "policies.check", args: { id: "checkout" } },
    ]);
  });
});

describe("behavior", () => {
  test("behavior.vector shapes the top dims; behavior.clusters reaches the clusters Op", async () => {
    const { env, seen } = fake((op) => {
      if (op === "behavior.vector")
        return {
          ok: true,
          data: {
            user_id: "usr_1",
            vectors: [
              {
                space_key: "core",
                model_version: 3,
                cluster: 2,
                dims: ["evt:a", "evt:b", "evt:c"],
                vec: [0.5, -2, 1],
              },
            ],
          },
        };
      return {
        ok: true,
        data: {
          model_version: 3,
          k: 1,
          clusters: [
            { cluster: 1, share: 1, vectors: 10, centroid: [1], top: [{ dim: "evt:a", value: 1 }] },
          ],
        },
      };
    });
    g.crash.report = async () => ({
      v: await g.behavior.vector("usr_1", "core"),
      c: await g.behavior.clusters("core", { version: 3 }),
    });
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      v: {
        space: "core",
        modelVersion: 3,
        cluster: 2,
        dims: { "evt:b": -2, "evt:c": 1, "evt:a": 0.5 },
      },
      c: {
        modelVersion: 3,
        k: 1,
        clusters: [{ cluster: 1, share: 1, vectors: 10, centroid: [1], top: { "evt:a": 1 } }],
      },
    });
    const ops = seen.flatMap((s) =>
      s.kind === "call" ? [{ op: s.op, args: s.args }] : (s.ops ?? []),
    );
    expect(ops).toEqual([
      { op: "behavior.vector", args: { user_id: "usr_1", space: "core" } },
      { op: "behavior.clusters", args: { id: "core", version: 3 } },
    ]);
  });
});

describe("scratch runs (03 §22)", () => {
  const SCRATCH = Symbol.for("ket.scratch");
  const gs = globalThis as unknown as Record<symbol, unknown>;
  const scratchCall = (scratch: object) =>
    call("scratch", { ctx: { scratch, project: { timezone: "UTC" } } });

  test("the scratch export runs once: result, console lines streamed by log.flush, then settled", async () => {
    const { env, seen } = fake((op, args) =>
      op === "scratchpad.load"
        ? { ok: true, data: { id: args.id, kind: args.kind, props: { plan: "pro" } } }
        : { ok: true, data: {} },
    );
    gs[SCRATCH] = async () => {
      console.log("hello", { n: 1 });
      const u = await g.utils.scratchpad.user("usr_1");
      const here = await g.utils.scratchpad.current();
      console.warn("plan", u.props.plan);
      return { plan: u.props.plan, here: here.kind, args: g.utils.scratchpad.args() };
    };
    try {
      const out = (await entry(env).e.invoke(
        scratchCall({ context: { kind: "flag", id: "new-checkout" }, args: [1, 2] }),
      )) as G;
      expect(out.error).toBeUndefined();
      expect(out.result).toEqual({ plan: "pro", here: "flag", args: [1, 2] });
      const flushed = seen
        .flatMap((s) => (s.kind === "call" ? [s] : []))
        .filter((s) => s.op === "log.flush")
        .flatMap((s) => (s.args as G).lines.map((l: G) => [l.lvl, l.msg]));
      expect(flushed).toEqual([
        ["info", 'hello {"n":1}'],
        ["warn", "plan pro"],
      ]);
      expect(out.logs.map((l: G) => l.msg)).toEqual(['hello {"n":1}', "plan pro"]);
      expect(out.pending).toBe(0);
      const loads = seen
        .flatMap((s) => (s.kind === "call" ? [{ op: s.op, args: s.args }] : (s.ops ?? [])))
        .filter((o) => o.op === "scratchpad.load");
      expect(loads.map((o) => o.args)).toEqual([
        { kind: "user", id: "usr_1" },
        { kind: "flag", id: "new-checkout" },
      ]);
    } finally {
      delete gs[SCRATCH];
    }
  });

  test("a throw is the run's error; current() without a context is null", async () => {
    gs[SCRATCH] = async () => {
      if ((await g.utils.scratchpad.current()) === null) throw new RangeError("no context");
    };
    try {
      const out = (await entry(fake().env).e.invoke(scratchCall({}))) as G;
      expect(out.error).toMatchObject({ name: "RangeError", message: "no context" });
    } finally {
      delete gs[SCRATCH];
    }
  });

  test("utils.scratchpad and console capture stay out of hooks", async () => {
    const { env, seen } = fake();
    g.crash.report = async () => {
      console.log("not captured");
      return g.utils.scratchpad.user("usr_1");
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.error).toMatchObject({ code: "forbidden_capability" });
    expect(out.logs).toEqual([]);
    expect(seen).toEqual([]);
  });
});

describe("insights (15 §10)", () => {
  // a 1×1 PNG, as insights.export answers it inline
  const png = Buffer.from(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==",
    "base64",
  );

  test("the plan's weekly schedule posts the exported PNG to a Discord webhook", async () => {
    const { env, seen } = fake((op) => {
      if (op === "insights.export")
        return {
          ok: true,
          data: {
            status: "done",
            name: "Weekly traffic.png",
            content_type: "image/png",
            rows: null,
            truncated: false,
            export_id: "exr_1",
            content_base64: png.toString("base64"),
          },
        };
      return { ok: true, data: { status: 204, headers: {} } };
    });
    g.capabilities({ insights: "read" });
    g.schedules.cron("weekly-traffic", "0 8 * * 1").run = async () => {
      const file = await g.insights.export(
        { insight: "ins_01jdcweeklytraffic00000000" },
        { format: "png", theme: "dark", scale: 2, range: "28d" },
      );
      return g.utils.discordWebhook(g.secrets.ref("opsDiscord"), {
        content: "Traffic, last 4 weeks",
        files: [file],
      });
    };
    const out = (await entry(env).e.invoke(call("schedules.cron:weekly-traffic"))) as G;
    expect(out.result).toMatchObject({ ok: true, status: 204 });
    const ex = seen.find((s) => s.op === "insights.export")?.args as G;
    expect(ex).toMatchObject({
      insight_id: "ins_01jdcweeklytraffic00000000",
      format: "png",
      theme: "dark",
      scale: 2,
      inline: true,
      variables: { date_from: "-28d" },
    });
    const f = seen.find((s) => s.op === "net.fetch")?.args as G;
    expect(f.url_ref).toBe("https://ket-secret.invalid/opsDiscord");
    expect(f.headers["content-type"]).toMatch(/^multipart\/form-data; boundary=/);
    const body = Buffer.from(f.body_b64, "base64");
    expect(body.includes(png)).toBe(true);
    expect(body.toString("latin1")).toContain('filename="Weekly traffic.png"');
    expect(body.toString("latin1")).toContain("Traffic, last 4 weeks");
  });

  test("insights.run reads the json table; a dashboard export waits for the dashboards.export file", async () => {
    const table = { columns: [{ name: "Time", type: "time" }], rows: [[1767225600]] };
    const { env, seen } = fake((op) =>
      op === "insights.export"
        ? {
            ok: true,
            data: {
              name: "x.json",
              content_type: "application/json",
              rows: 1,
              truncated: false,
              export_id: "exr_2",
              content_base64: Buffer.from(JSON.stringify(table)).toString("base64"),
            },
          }
        : {
            ok: true,
            data: {
              status: "done",
              name: "Growth.svg",
              content_type: "image/svg+xml",
              export_id: "exr_3",
              tiles: 2,
              hidden: [],
              content_base64: Buffer.from("<svg/>").toString("base64"),
            },
          },
    );
    g.crash.report = async () => {
      const t = await g.insights.run("ins_1", { dateFrom: "2026-01-01" });
      const f = await g.insights.export({ dashboard: "dsh_1" }, { format: "svg", range: "30d" });
      return { t, file: [f.name, f.contentType, new TextDecoder().decode(f.data)] };
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual({
      t: {
        columns: table.columns,
        data: table.rows,
        meta: { name: "x.json", rows: 1, truncated: false },
      },
      file: ["Growth.svg", "image/svg+xml", "<svg/>"],
    });
    expect(seen.find((s) => s.op === "dashboards.export")?.args).toMatchObject({
      id: "dsh_1",
      format: "svg",
      variables: { date_from: "-30d" },
      wait: true,
      inline: true,
    });
    expect(seen.find((s) => s.op === "insights.export")?.args).toMatchObject({
      insight_id: "ins_1",
      format: "json",
      store: false,
      variables: { date_from: "2026-01-01" },
    });
  });

  test("a report export reads the reports.export file of the latest run", async () => {
    const { env, seen } = fake(() => ({
      ok: true,
      data: {
        status: "done",
        name: "Weekly growth.xlsx",
        content_type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        export_id: "exr_4",
        run_id: "rpr_1",
        content_base64: Buffer.from("PK").toString("base64"),
      },
    }));
    g.crash.report = async () => {
      const f = await g.insights.export({ report: "rpt_1" }, { format: "xlsx" });
      return [f.name, new TextDecoder().decode(f.data)];
    };
    const out = (await entry(env).e.invoke(call("crash.report"))) as G;
    expect(out.result).toEqual(["Weekly growth.xlsx", "PK"]);
    expect(seen.find((s) => s.op === "reports.export")?.args).toMatchObject({
      id: "rpt_1",
      format: "xlsx",
      inline: true,
    });
  });
});
