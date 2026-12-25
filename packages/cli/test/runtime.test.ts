// The local runtime in real workerd (03 §15.2): manifest, bridge emulator, capability and effect checks, deadlines,
// --remote through a fake dev bridge, dry run, the egress guard, and a `ket dev` session with hot reload.
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { request } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, test } from "node:test";
import { Api } from "../src/api.ts";
import { main } from "../src/cli.ts";
import { loadProject } from "../src/config.ts";
import { startDev } from "../src/dev.ts";
import { guard, newTrace, remoteBridge, runOp, World } from "../src/local/emulator.ts";
import * as fixtures from "../src/local/fixtures.ts";
import { LocalRuntime } from "../src/local/runtime.ts";
import { fakeKet, problem } from "./fake-server.ts";

const tmp = mkdtempSync(join(tmpdir(), "ket-rt-"));
after(() => rmSync(tmp, { recursive: true, force: true }));
const file = (name: string, src: string) => {
  const f = join(tmp, name);
  writeFileSync(f, src);
  return f;
};

const SCRIPT = `capabilities({ kv: "write", events: ["seen"] });
events.event("signup").trigger = async (ctx) => {
  const n = await ctx.user.kv.incr("signups");
  await events.trigger("seen", { user: ctx.user, props: { n } });
  const r = await fetch("https://api.example.com/hello");
  ctx.log.info("fetched", { status: r.status });
  return { n, body: await r.text() };
};
crash.report = async (ctx) => { ctx.setPriority(4); };
crash.report.background = async (ctx) => { ctx.skipAlerts(); };
users.created = async (ctx) => { await ctx.user.setProps({ plan: "pro" }); };
jobs.job("slow").run = async () => { await new Promise((r) => setTimeout(r, 10000)); };
`;

describe("LocalRuntime", () => {
  let rt: LocalRuntime;
  before(async () => {
    rt = await LocalRuntime.start();
    rt.world.passthrough = false;
    rt.world.fetchMocks = [{ url: "https://api.example.com/*", status: 200, body: "hi" }];
    await rt.load("main", file("main.ts", SCRIPT));
  });
  after(() => rt.stop());

  test("the manifest lists the hooks and capabilities", () => {
    const m = rt.get("main")?.manifest;
    assert.deepEqual(m?.hooks.map((h) => h.id).sort(), [
      "crash.report",
      "crash.report.background",
      "events.trigger:signup",
      "jobs.run:slow",
      "users.created",
    ]);
    assert.deepEqual(m?.capabilities, { kv: "write", events: ["seen"] });
  });

  test("bridge ops run against the emulator: KV, events.trigger, plain fetch() through Egress", async () => {
    const r1 = await rt.invoke("events.trigger:signup", fixtures.event("signup"));
    assert.equal(r1.status, "ok", JSON.stringify(r1.error));
    assert.deepEqual(r1.result, { n: 1, body: "hi" });
    const r2 = await rt.invoke("events.trigger:signup", fixtures.event("signup"));
    assert.deepEqual(r2.result, { n: 2, body: "hi" });
    assert.deepEqual(r2.triggered[0], {
      name: "seen",
      user: "usr_local000001",
      props: { n: 2 },
      data: undefined,
    });
    assert.equal(r2.fetches[0].url, "https://api.example.com/hello");
    assert.deepEqual(r2.logs.find((l) => l.msg === "fetched")?.attrs, { status: 200 });
  });

  test("a missing capability is refused like a deploy would grant it", async () => {
    const r = await rt.invoke("users.created", fixtures.userLifecycle());
    assert.equal(r.status, "error");
    assert.match(
      r.error?.message ?? "",
      /users\.set_props needs capabilities\(\{ users: "write" \}\)/,
    );
  });

  test("effects are checked per variant: skipAlerts is not allowed in .background", async () => {
    assert.deepEqual((await rt.invoke("crash.report", fixtures.crash())).effects, [
      { t: "crash.set_priority", v: 4 },
    ]);
    const bg = await rt.invoke("crash.report.background", fixtures.crash());
    assert.equal(bg.status, "effect_rejected");
    assert.deepEqual(bg.effects, []);
  });

  test("a handler past its deadline is a timeout", async () => {
    const r = await rt.invoke("jobs.run:slow", fixtures.job("slow"), { deadlineMs: 200 });
    assert.equal(r.status, "timeout");
  });

  test("dry run: writes become would-do entries and change nothing", async () => {
    const dry = Object.assign(Object.create(Object.getPrototypeOf(rt.world)), rt.world, {
      dryRun: true,
    });
    const before = rt.world.kvOf("usr_local000001").get("signups")?.v;
    const r = await rt.invoke("events.trigger:signup", fixtures.event("signup"), { world: dry });
    assert.equal(r.status, "ok", JSON.stringify(r.error));
    assert.deepEqual(
      r.would_do.map((w) => w.op),
      ["kv.incr", "events.trigger", "net.fetch"],
    );
    assert.equal(rt.world.kvOf("usr_local000001").get("signups")?.v, before);
  });

  test("a rebuild is a new version key (hot reload)", async () => {
    const k1 = rt.get("main")?.key;
    await rt.load("main", file("main.ts", `${SCRIPT}\nsessions.ended = async () => {};\n`));
    assert.notEqual(rt.get("main")?.key, k1);
    assert.ok(rt.get("main")?.manifest.hooks.some((h) => h.id === "sessions.ended"));
  });

  test("--remote: ops go to scripts.dev_bridge with the manifest and hook; would-do comes back", async () => {
    const srv = await fakeKet({
      "POST /api/v1/environments/:env_id/scripts/dev-bridge": (r) =>
        r.body.op === "user.kv.incr"
          ? {
              body: {
                ok: true,
                data: { value: 41, ver: 1 },
                would_do: [{ op: "kv.incr", key: "signups", from: 40, to: 41 }],
                read_only: true,
              },
            }
          : r.body.op === "events.trigger"
            ? {
                body: {
                  ok: false,
                  error: { code: "forbidden_capability", message: "no" },
                  would_do: [],
                },
              }
            : { body: { ok: true, data: {} } },
    });
    try {
      const remote = await LocalRuntime.start();
      remote.world.remote = remoteBridge(new Api({ url: srv.url, token: "ket_pat_x" }), "env_prod");
      remote.world.fetchMocks = [{ url: "https://api.example.com/*", body: "" }];
      await remote.load("main", file("remote.ts", SCRIPT));
      const r = await remote.invoke("events.trigger:signup", fixtures.event("signup"));
      await remote.stop();
      assert.equal(r.status, "error");
      assert.match(r.error?.message ?? "", /no/);
      assert.deepEqual(r.would_do, [{ op: "kv.incr", key: "signups", from: 40, to: 41 }]);
      const call = srv.reqs.find((q) => q.body.op === "user.kv.incr");
      assert.equal(call?.path, "/api/v1/environments/env_prod/scripts/dev-bridge");
      assert.deepEqual(call?.body.capabilities, { kv: "write", events: ["seen"] });
      assert.equal(call?.body.hook, "events.trigger:signup");
    } finally {
      await srv.close();
    }
  });
});

test("the egress guard refuses loopback, link-local and metadata targets", async () => {
  for (const u of [
    "http://127.0.0.1/x",
    "http://[::1]/",
    "http://169.254.169.254/latest",
    "file:///etc/passwd",
  ])
    await assert.rejects(guard(u), /refused|not allowed/, u);
  await guard("http://10.0.0.1/x"); // private ranges are reachable (OD-29)
});

test("ket dev: the local page lists hooks, invokes with a fixture, reloads, answers only localhost", async () => {
  const dir = join(tmp, "devproj");
  mkdirSync(join(dir, "scripts"), { recursive: true });
  writeFileSync(join(dir, "ket.config.json"), JSON.stringify({ dev: { clients: ["server"] } }));
  writeFileSync(
    join(dir, "scripts", "alert.ts"),
    `crash.report = async (ctx) => { if (ctx.client === ctx.clients("server")) ctx.setPriority(5); };\n`,
  );
  const p = await loadProject(dir);
  let out = "";
  const io = { out: (s: string) => (out += s), err: (s: string) => (out += s), cwd: dir };
  const s = await startDev(p, { port: 0, inspect: false, shadow: false, remote: false }, io);
  try {
    assert.match(out, /alert: crash\.report/);
    const scripts = (await (await fetch(`${s.url}/api/scripts`)).json()) as {
      name: string;
      hooks: { id: string }[];
    }[];
    assert.deepEqual(
      scripts.map((x) => [x.name, x.hooks.map((h) => h.id)]),
      [["alert", ["crash.report"]]],
    );
    const fx = (await (await fetch(`${s.url}/api/fixture?hook=crash.report`)).json()) as Record<
      string,
      unknown
    >;
    assert.ok((fx.crash as object) !== undefined);
    const inv = async (ctx: unknown) =>
      (await (
        await fetch(`${s.url}/api/invoke`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ hook: "crash.report", ctx }),
        })
      ).json()) as { effects: unknown[] };
    assert.deepEqual((await inv({ ...fx, client: "server" })).effects, [
      { t: "crash.set_priority", v: 5 },
    ]);
    assert.deepEqual((await inv(fx)).effects, []);
    assert.match(await (await fetch(s.url)).text(), /Invoke with fixture/);
    // a DNS-rebinding page reaches 127.0.0.1 under another Host
    const evil = await new Promise<number>((ok, fail) =>
      request(`${s.url}/api/scripts`, { headers: { host: "evil.example" } }, (res) => {
        res.resume();
        ok(res.statusCode ?? 0);
      })
        .on("error", fail)
        .end(),
    );
    assert.equal(evil, 403);

    writeFileSync(
      join(dir, "scripts", "alert.ts"),
      `crash.report = async (ctx) => { ctx.setPriority(1); };\n`,
    );
    await s.reload();
    assert.deepEqual((await inv(fx)).effects, [{ t: "crash.set_priority", v: 1 }]);
  } finally {
    await s.stop();
  }
});

test("ket dev via main starts and stops cleanly", async () => {
  const dir = join(tmp, "devmain");
  mkdirSync(join(dir, "scripts"), { recursive: true });
  writeFileSync(join(dir, "scripts", "a.ts"), "crash.report = async () => {};\n");
  let out = "";
  const code = await main(["dev", "--port", "0"], {
    out: (s) => (out += s),
    err: (s) => (out += s),
    cwd: dir,
    until: Promise.resolve(),
  });
  assert.equal(code, 0, out);
  assert.match(out, /ket dev: http:\/\/127\.0\.0\.1:\d+/);
});

test("ket dev re-runs ket types on --types-interval: prints changes only, reports a failure once", async () => {
  const dir = join(tmp, "devtypes");
  mkdirSync(join(dir, "scripts"), { recursive: true });
  writeFileSync(join(dir, "scripts", "a.ts"), "crash.report = async () => {};\n");
  // per request: startup v1, a tick unchanged, two failing ticks, then v2
  const answers = ["v1", "v1", "fail", "fail", "v2"];
  let n = 0;
  const srv = await fakeKet({
    "GET /api/v1/projects/:project_id/script-types": () => {
      const v = answers[Math.min(n++, answers.length - 1)];
      return v === "fail"
        ? problem(503, "unavailable", "down")
        : { body: { env_d_ts: `// ${v}\n`, counts: {} } };
    },
    "GET /api/v1/projects/:project_id/scripts/runtime": () => ({
      body: { workerd_version: "x", api_versions: ["2026-11"] },
    }),
  });
  writeFileSync(join(dir, "ket.config.json"), JSON.stringify({ url: srv.url, project: "prj_1" }));
  process.env.KET_TOKEN = "ket_sat_test";
  let out = "";
  let err = "";
  let done: () => void = () => {};
  const until = new Promise<void>((ok) => (done = ok));
  try {
    const code = await main(["dev", "--port", "0", "--types-interval", "0.01"], {
      out: (s) => {
        out += s;
        if (s.startsWith("types: wrote")) done();
      },
      err: (s) => (err += s),
      cwd: dir,
      until,
    });
    assert.equal(code, 0, err);
    assert.equal(out.match(/types: /g)?.length, 1, out);
    assert.match(out, /types: wrote .*env\.d\.ts/);
    assert.equal(err.match(/types: refresh failed/g)?.length, 1, err);
    assert.match(err, /types: refreshing again/);
    assert.equal(readFileSync(join(dir, ".ket", "env.d.ts"), "utf8"), "// v2\n");

    const bad = await main(["dev", "--types-interval", "10s"], {
      out: () => {},
      err: (s) => (err += s),
      cwd: dir,
      until: Promise.resolve(),
    });
    assert.equal(bad, 1);
    assert.match(err, /--types-interval is not a number of seconds\n {2}Fix: /);
  } finally {
    delete process.env.KET_TOKEN;
    await srv.close();
  }
});

test("the emulator checks ketPeers per peer and obs, and mocks one Op of one peer", async () => {
  const world = new World();
  world.ops = { "ket_peers.op:partner:flags.list": { flags: [] }, "obs.query": { partial: false } };
  const run = (capabilities: Record<string, unknown>, op: string, args: Record<string, unknown>) =>
    runOp({ world, trace: newTrace(), hook: "crash.report", capabilities }, op, args);
  const caps = { ketPeers: { partner: "read" }, obs: "read" };
  const list = { peer: "partner", op: "flags.list" };
  assert.deepEqual(await run(caps, "ket_peers.op", list), { ok: true, data: { flags: [] } });
  assert.deepEqual(await run(caps, "obs.query", {}), { ok: true, data: { partial: false } });
  assert.equal((await run(caps, "ket_peers.op", { ...list, op: "flags.get" })).ok, false);
  const other = await run(caps, "ket_peers.op", { ...list, peer: "other" });
  assert.match(JSON.stringify(other), /ketPeers: \{ \\"other\\": \\"read\\" \}/);
  assert.match(JSON.stringify(await run({}, "obs.query", {})), /obs: \\"read\\"/);
});

test("the emulator keeps flag overrides and setState like the server's flags ops", async () => {
  const world = new World();
  world.flags = { f: true };
  const inv = { world, trace: newTrace(), hook: "crash.report", capabilities: { flags: "write" } };
  const op = async (name: string, args: Record<string, unknown>) => {
    const r = await runOp(inv, name, args);
    assert.ok(r.ok, JSON.stringify(r));
    return r.data as Record<string, unknown>;
  };
  assert.equal((await op("flags.evaluate", { key: "f" })).value, true);
  await op("flags.override", { key: "f", user: "usr_1", variant: "off" });
  const o = (await op("flags.get_override", { key: "f", user: "usr_1" })).override as {
    variant: string;
  };
  assert.equal(o.variant, "off");
  assert.equal((await op("flags.evaluate", { key: "f", user: "usr_1" })).reasonDetail, "OVERRIDE");
  await op("flags.override", { key: "f", user: "usr_1", variant: null });
  assert.equal((await op("flags.get_override", { key: "f", user: "usr_1" })).override, null);
  await op("flags.override", { key: "f", user: "usr_2", variant: "off", ttl_ms: -1 });
  assert.equal((await op("flags.get_override", { key: "f", user: "usr_2" })).override, null);
  assert.equal((await op("flags.evaluate", { key: "f", user: "usr_2" })).value, true);
  const missing = await runOp(inv, "flags.set_state", {
    key: "nope",
    enabled: false,
    comment: "x",
  });
  assert.equal(!missing.ok && missing.error.code, "not_found");
  await op("flags.set_state", { key: "f", enabled: false, comment: "kill" });
  assert.equal((await op("flags.evaluate", { key: "f" })).reason, "DISABLED");
  assert.deepEqual(world.flagStates.f, { enabled: false, comment: "kill" });
  const bad = await runOp(inv, "flags.set_state", { key: "f", enabled: true });
  assert.equal(bad.ok, false);
  const denied = await runOp({ ...inv, capabilities: { flags: "override" } }, "flags.set_state", {
    key: "f",
    enabled: true,
    comment: "x",
  });
  assert.equal(!denied.ok && denied.error.code, "forbidden_capability");
});

test("a hook with deps gets a read-only bridge (03 §6.4): writes fail, reads and GET fetches run", async () => {
  const world = new World();
  world.passthrough = false;
  world.fetchMocks = [{ url: "https://api.example.com/*", status: 200, body: "hi" }];
  const inv = {
    world,
    trace: newTrace(),
    hook: "ai.onRequest.initialPickModel",
    capabilities: { kv: "write", events: ["seen"], net: ["api.example.com"] },
    readOnly: true,
  };
  for (const [op, args] of [
    ["user.kv.incr", { user: "usr_1", key: "n", by: 1 }],
    ["events.trigger", { name: "seen", props: {} }],
    ["net.fetch", { url_ref: "https://api.example.com/x", method: "POST" }],
  ] as const) {
    const r = await runOp(inv, op, args);
    assert.equal(!r.ok && r.error.code, "read_only_cached_hook", op);
  }
  assert.ok((await runOp(inv, "user.kv.get", { user: "usr_1", keys: ["n"] })).ok);
  const get = await runOp(inv, "net.fetch", {
    url_ref: "https://api.example.com/x",
    method: "GET",
  });
  assert.ok(get.ok, JSON.stringify(get));
  assert.ok(
    (await runOp({ ...inv, readOnly: false }, "user.kv.incr", { user: "usr_1", key: "n" })).ok,
  );
});
