// #64: local flag evaluation in the server client (05 §6.3–§6.5, §7.1, §19), against fake fetch,
// streams and timers.
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { gzipSync } from "node:zlib";
import { afterEach, describe, expect, test, vi } from "vitest";
import { init as edgeInit } from "../src/edge.ts";
import { init, type KetServer, type NodeServerOptions } from "../src/node.ts";
import { adv, fake, type Handler, mockEdge, sse, tick } from "./helpers.ts";

const KEY = "ket_sk_local" as const;
const HOST = "https://ket.test";
const RULES = "/f/v1/rules";
const STREAM = "/f/v1/stream";
const EVAL = "/f/v1/evaluate";
const HOUR = 3_600_000;
const CTX = { user: { appId: "u_1", anonymousId: "anon_1" } };

const made: KetServer[] = [];
const mk = (o: Partial<NodeServerOptions> = {}) => {
  const k = init(KEY, { host: HOST, flushIntervalMs: HOUR, ...o });
  made.push(k);
  return k;
};
afterEach(async () => {
  for (const k of made.splice(0)) await k.shutdown(0);
});

type Obj = Record<string, unknown>;
/** A local string flag serving variant `serve` ("a" → "A", "b" → "B") by default. */
const flag = (key: string, serve: string, more: Obj = {}) => ({
  key,
  id: `flg_${key}`,
  fv: 1,
  type: "string",
  salt: "salt",
  enabled: true,
  variants: [
    ["a", "A"],
    ["b", "B"],
  ],
  off: "a",
  prereq: [],
  targets: [],
  rules: [],
  default: { serve },
  bucketBy: "user",
  track: true,
  locality: "local",
  exp: null,
  ...more,
});
const stub = (key: string, more: Obj = {}) => ({
  key,
  type: "string",
  fv: 1,
  locality: "server",
  ...more,
});
const payload = (version: number, flags: unknown[]) => ({
  v: 1,
  version,
  flags,
  sets: {},
  regex: {},
  segments: {},
});

/** A mock Ket serving `h.rules` (with an ETag) and recording every stream it opens. */
function server(rules: unknown, more?: Handler) {
  const streams: ReturnType<typeof sse>[] = [];
  const st = { rules };
  const edge = mockEdge((r, n) => {
    const x = more?.(r, n);
    if (x !== undefined) return x;
    if (r.path === RULES) return { body: st.rules, headers: { etag: '"e1"' } };
    if (r.path === STREAM) {
      streams.push(sse());
      return streams[streams.length - 1].res;
    }
  });
  return Object.assign(st, {
    streams,
    edge,
    rulesReqs: () => edge.reqs.filter((r) => r.path === RULES),
    streamReqs: () => edge.reqs.filter((r) => r.path === STREAM),
    evals: () => edge.flagReqs(),
    events: async (k: KetServer, name: string) => {
      await k.flush();
      return edge
        .kpk()
        .flatMap((d) => d.events)
        .filter((e) => e.event === name);
    },
  });
}
const since = (r: { url: string }) => new URL(r.url).searchParams.get("since");

describe("flag-vectors through the SDK surface", () => {
  const V = JSON.parse(
    readFileSync(join(import.meta.dirname, "..", "..", "flag-vectors", "flags.json"), "utf8"),
  );

  test("every SDK case of flags.json (evaluate, and the typed getters)", async () => {
    fake();
    vi.setSystemTime(V.now);
    mockEdge();
    const k = mk({ flags: { rules: V.payloads.sdk } });
    await k.flags.ready();
    const f = k.flags;
    const getters: Record<string, (c: Obj, key: string, d: never) => unknown> = {
      boolean: f.getBool,
      string: f.getString,
      number: f.getNumber,
      integer: f.getInt,
      enum: f.getEnum,
      json: f.getJson,
    };
    expect(V.cases.length).toBeGreaterThan(50);
    for (const c of V.cases) {
      const ctx = V.contexts[c.context];
      if (c.type) {
        expect(getters[c.type](ctx, c.flag, c.default as never), c.name).toEqual(c.expect.value);
        continue;
      }
      const r = f.evaluate(ctx, c.flag, c.default ?? null) as unknown as Obj;
      for (const field of [
        "value",
        "variant",
        "reason",
        "reasonDetail",
        "ruleId",
        "errorCode",
        "experimentId",
      ])
        expect(r[field] ?? null, `${c.name}: ${field}`).toEqual(c.expect[field] ?? null);
      for (const field of ["flagVersion", "flagId"])
        if (field in c.expect) expect(r[field], `${c.name}: ${field}`).toEqual(c.expect[field]);
    }
  });
});

describe("rules and the server stream (05 §6.3, §6.4)", () => {
  test("rules, then the stream from that version: patch, put mid-stream, base mismatch", async () => {
    const h = server(payload(10, [flag("f", "a"), flag("g", "a")]));
    const k = mk();
    await k.flags.ready();
    await tick();
    expect(h.rulesReqs()).toHaveLength(1);
    expect(h.rulesReqs()[0].headers.authorization).toBe(`Bearer ${KEY}`);
    expect(h.streamReqs()).toHaveLength(1);
    expect(since(h.streamReqs()[0])).toBe("10");
    expect(k.flags.evaluate(CTX, "f", "z").value).toBe("A");

    h.streams[0].send("patch", {
      version: 11,
      base: 10,
      upsert: [flag("f", "b", { fv: 2 })],
      delete: ["g"],
      sets: {},
      setsDelete: [],
    });
    await tick();
    expect(k.flags.evaluate(CTX, "f", "z")).toMatchObject({ value: "B", flagVersion: 2 });
    expect(k.flags.evaluate(CTX, "g", "z")).toMatchObject({
      value: "z",
      errorCode: "FLAG_NOT_FOUND",
    });

    // a put in the middle of the stream replaces the whole rule set
    h.streams[0].send("put", payload(12, [flag("h", "b")]), true);
    await tick();
    expect(k.flags.evaluate(CTX, "f", "z").errorCode).toBe("FLAG_NOT_FOUND");
    expect(k.flags.evaluate(CTX, "h", "z").value).toBe("B");

    // a patch on another base: drop the stream, refetch the rules, reopen from their version
    h.rules = payload(14, [flag("h", "a")]);
    h.streams[0].send("patch", { version: 14, base: 13, upsert: [flag("h", "b")] });
    await tick();
    expect(h.streams[0].cancelled).toBe(true);
    expect(h.rulesReqs()).toHaveLength(2);
    expect(h.rulesReqs()[1].headers["if-none-match"]).toBe('"e1"');
    expect(h.streamReqs()).toHaveLength(2);
    expect(since(h.streamReqs()[1])).toBe("14");
    expect(k.flags.evaluate(CTX, "h", "z").value).toBe("A");
  });

  test("an archived flag (OD-49): rules keep evaluating with reason STATIC until it leaves the payload", async () => {
    const rule = { id: "r1", if: ["==", ["v", "user.props.plan"], "pro"], serve: "b" };
    const old = flag("old", "a", { archived: true, rules: [rule] });
    const h = server(payload(10, [old]));
    const k = mk();
    await k.flags.ready();
    await tick();
    const pro = { user: { appId: "u_1", props: { plan: "pro" } } };
    expect(k.flags.evaluate(pro, "old", "z")).toMatchObject({
      value: "B",
      variant: "b",
      reason: "STATIC",
      ruleId: "r1",
    });
    expect(k.flags.evaluate(CTX, "old", "z")).toMatchObject({ value: "A", reason: "STATIC" });
    expect(k.flags.getString(pro, "old", "z")).toBe("B");

    // 30 days later Ket rebuilds the payload without it: the caller's default
    h.streams[0].send("patch", { version: 11, base: 10, upsert: [], delete: ["old"] });
    await tick();
    expect(k.flags.evaluate(pro, "old", "z")).toMatchObject({
      value: "z",
      reason: "ERROR",
      errorCode: "FLAG_NOT_FOUND",
    });

    // flags.restore brings it back unchanged, no longer archived
    h.streams[0].send("patch", {
      version: 12,
      base: 11,
      upsert: [flag("old", "a", { rules: [rule] })],
    });
    await tick();
    expect(k.flags.evaluate(pro, "old", "z")).toMatchObject({
      value: "B",
      reason: "TARGETING_MATCH",
    });
  });

  test("60 s without data reconnects from the current version", async () => {
    fake();
    const h = server(payload(5, [flag("f", "a")]));
    const k = mk();
    await k.flags.ready();
    await tick();
    h.streams[0].send("ping", { t: 1 });
    await adv(59_000);
    expect(h.streamReqs()).toHaveLength(1);
    await adv(3_000); // idle abort at 60 s, then 0.5-1 s of backoff
    expect(h.streams[0].cancelled).toBe(true);
    expect(h.streamReqs()).toHaveLength(2);
    expect(since(h.streamReqs()[1])).toBe("5");
    expect(k.flags.evaluate(CTX, "f", "z").value).toBe("A");
  });

  test("3 stream failures in a row: the rules are polled every 30 s with the ETag", async () => {
    fake();
    const h = server(payload(1, [flag("f", "a")]), (r) =>
      r.path === STREAM
        ? "network"
        : r.path === RULES && r.headers["if-none-match"]
          ? new Response(null, { status: 304 })
          : undefined,
    );
    const k = mk();
    await k.flags.ready();
    await adv(3_000); // failures 1-3: 0.5-1 s, then 1-2 s apart
    expect(h.streamReqs().length).toBeGreaterThanOrEqual(3);
    expect(h.rulesReqs()).toHaveLength(1);
    await adv(30_000);
    expect(h.rulesReqs()).toHaveLength(2);
    expect(h.rulesReqs()[1].headers["if-none-match"]).toBe('"e1"');
    await adv(30_000);
    expect(h.rulesReqs()).toHaveLength(3);
    expect(k.flags.evaluate(CTX, "f", "z").value).toBe("A"); // a 304 keeps the rules
    expect(h.streamReqs().length).toBeGreaterThan(4); // the stream is still retried
  });

  test("before the first payload: the default with NOT_READY; ready() gives up after initTimeoutMs", async () => {
    fake();
    mockEdge((r) => (r.path.startsWith("/f/") ? "network" : undefined));
    const k = mk({ flags: { initTimeoutMs: 500 } });
    expect(k.flags.evaluate(CTX, "f", "dflt")).toEqual({
      key: "f",
      value: "dflt",
      reason: "ERROR",
      errorCode: "NOT_READY",
    });
    let done = false;
    void k.flags.ready().then(() => {
      done = true;
    });
    await adv(400);
    expect(done).toBe(false);
    await adv(200);
    expect(done).toBe(true);
    expect(k.flags.getBool(CTX, "f", true)).toBe(true);
    expect((await k.flags.evaluateAsync(CTX, "f", 1)).errorCode).toBe("NOT_READY");
  });

  test("rulesPath (Node): a gzipped rules file, no download and no stream", async () => {
    const file = join(mkdtempSync(join(tmpdir(), "ket-rules-")), "rules.json.gz");
    writeFileSync(file, gzipSync(JSON.stringify(payload(3, [flag("f", "b")]))));
    const edge = mockEdge();
    const k = mk({ flags: { rulesPath: file } });
    await k.flags.ready();
    expect(k.flags.getString(CTX, "f", "z")).toBe("B");
    await tick();
    expect(edge.reqs.filter((r) => r.path.startsWith("/f/"))).toEqual([]);
  });

  test("edge: takes the parsed rules object", async () => {
    mockEdge();
    const k = edgeInit(KEY, {
      host: HOST,
      flags: { rules: payload(3, [flag("f", "b")]) as never },
    });
    made.push(k);
    expect(k.flags.evaluate(CTX, "f", "z").value).toBe("B");
  });
});

describe("server-locality flags (05 §6.3)", () => {
  const answer = (n: { n: number }) => (r: { path: string }) =>
    r.path === EVAL
      ? {
          body: {
            version: 1,
            flags: {
              vip: {
                value: `V${++n.n}`,
                variant: "v",
                reason: "TARGETING_MATCH",
                fv: 3,
                id: "flg_vip",
              },
              vip2: { value: "W", variant: "w", reason: "DEFAULT", fv: 1 },
            },
          },
        }
      : undefined;

  test("one evaluate per context and tick, cached 30 s, invalidated by a patch touching them", async () => {
    fake();
    const n = { n: 0 };
    const h = server(payload(1, [stub("vip"), stub("vip2"), flag("f", "a")]), answer(n));
    const k = mk();
    await k.flags.ready();
    await tick();
    expect(k.flags.evaluate(CTX, "vip", "d")).toMatchObject({
      value: "d",
      reason: "ERROR",
      errorCode: "NEEDS_REMOTE",
    });
    k.flags.evaluate(CTX, "vip2", "d");
    k.flags.evaluate(CTX, "vip", "d");
    await tick();
    expect(h.evals()).toHaveLength(1);
    expect(JSON.parse(h.evals()[0].body as string)).toEqual({
      context: CTX,
      keys: ["vip", "vip2"],
      exposures: "none",
    });
    expect(k.flags.evaluate(CTX, "vip", "d")).toEqual({
      key: "vip",
      value: "V1",
      variant: "v",
      reason: "TARGETING_MATCH",
      flagVersion: 3,
      flagId: "flg_vip",
    });
    expect(k.flags.getString(CTX, "vip", "d")).toBe("V1");
    expect(k.flags.getInt(CTX, "vip", 7)).toBe(7); // typed reads apply to remote values too

    // another context is its own entry; evaluateAsync waits for it
    expect((await k.flags.evaluateAsync({ user: { appId: "u_2" } }, "vip", "d")).value).toBe("V2");
    expect(h.evals()).toHaveLength(2);

    // a patch touching vip drops it from every context; vip2 stays cached
    h.streams[0].send("patch", { version: 2, base: 1, upsert: [stub("vip", { fv: 4 })] });
    await tick();
    expect(k.flags.evaluate(CTX, "vip", "d").errorCode).toBe("NEEDS_REMOTE");
    expect(k.flags.evaluate(CTX, "vip2", "d").value).toBe("W");
    await tick();
    expect(h.evals()).toHaveLength(3);
    expect(JSON.parse(h.evals()[2].body as string).keys).toEqual(["vip"]);
    expect(k.flags.evaluate(CTX, "vip", "d").value).toBe("V3");

    // past serverFlagTtlMs the value is fetched again
    await adv(29_000);
    expect(k.flags.evaluate(CTX, "vip", "d").value).toBe("V3");
    await adv(2_000);
    expect(k.flags.evaluate(CTX, "vip", "d").errorCode).toBe("NEEDS_REMOTE");
    await tick();
    expect(k.flags.evaluate(CTX, "vip", "d").value).toBe("V4");

    // a put clears every cached value
    h.streams[0].send("put", payload(3, [stub("vip"), stub("vip2")]));
    await tick();
    expect(k.flags.evaluate(CTX, "vip2", "d").errorCode).toBe("NEEDS_REMOTE");
  });

  test("a failed evaluate backs off for every context: no POST per read while Ket is down", async () => {
    fake();
    vi.spyOn(Math, "random").mockReturnValue(0); // the first backoff is 0.5 × 1 s
    const h = server(payload(1, [stub("vip")]), (r) =>
      r.path === EVAL ? { status: 503 } : undefined,
    );
    const k = mk();
    await k.flags.ready();
    k.flags.evaluate(CTX, "vip", "d");
    await tick();
    expect(h.evals()).toHaveLength(1);
    k.flags.evaluate(CTX, "vip", "d");
    k.flags.evaluate({ user: { appId: "u_2" } }, "vip", "d");
    expect((await k.flags.evaluateAsync(CTX, "vip", "d")).errorCode).toBe("REMOTE_ERROR");
    await tick();
    expect(h.evals()).toHaveLength(1);
    await adv(600);
    k.flags.evaluate(CTX, "vip", "d");
    await tick();
    expect(h.evals()).toHaveLength(2);
  });

  test("track: false on a remote result: no exposure, and the bootstrap entry says so", async () => {
    fake();
    const h = server(payload(1, [stub("vip")]), (r) =>
      r.path === EVAL
        ? {
            body: {
              version: 1,
              flags: { vip: { value: "V", reason: "DEFAULT", fv: 1, track: false } },
            },
          }
        : undefined,
    );
    const k = mk();
    await k.flags.ready();
    expect(await k.flags.evaluateAsync(CTX, "vip", "d")).toEqual({
      key: "vip",
      value: "V",
      reason: "DEFAULT",
      flagVersion: 1,
    });
    expect(await h.events(k, "$flag_exposure")).toEqual([]);
    const boot = await k.flags.bootstrap(CTX, { clientOnly: false });
    expect(boot.flags.vip).toMatchObject({ value: "V", track: false });
  });

  test("evaluateAsync gives up after 50 ms (REMOTE_TIMEOUT); the late answer still fills the cache", async () => {
    fake();
    server(payload(1, [stub("vip")]));
    const mocked = globalThis.fetch;
    let hold: ((r: Response) => void) | undefined;
    vi.stubGlobal("fetch", (u: string, i?: RequestInit) =>
      String(u).endsWith(EVAL)
        ? new Promise<Response>((res) => {
            hold = res;
          })
        : mocked(u, i),
    );
    const k = mk();
    await k.flags.ready();
    const p = k.flags.evaluateAsync(CTX, "vip", "d");
    await adv(60);
    expect(await p).toMatchObject({ value: "d", reason: "ERROR", errorCode: "REMOTE_TIMEOUT" });
    hold?.(
      new Response(
        JSON.stringify({ version: 1, flags: { vip: { value: "V", reason: "DEFAULT" } } }),
        {
          headers: { "content-type": "application/json" },
        },
      ),
    );
    await tick();
    expect(k.flags.evaluate(CTX, "vip", "d").value).toBe("V");
  });
});

describe("exposures and eval counts (05 §6.3, §7.1)", () => {
  test("exposures go on the event queue, once per (unit, flag, variant) per hour", async () => {
    fake();
    const h = server(payload(1, [flag("f", "b"), flag("quiet", "b", { track: false })]));
    const k = mk();
    await k.flags.ready();
    for (let i = 0; i < 3; i++) k.flags.evaluate(CTX, "f", "z");
    k.flags.evaluate({ user: { appId: "u_2" } }, "f", "z");
    k.flags.evaluate(CTX, "quiet", "z");
    k.flags.evaluate(CTX, "missing", "z");
    await adv(HOUR);
    k.flags.evaluate(CTX, "f", "z");
    const ex = await h.events(k, "$flag_exposure");
    expect(ex.map((e) => e.properties.$unit)).toEqual(["u_1", "u_2", "u_1"]);
    expect(ex[0]).toMatchObject({
      app_user_id: "u_1",
      anonymous_id: "anon_1",
      properties: {
        $flag: "f",
        $flag_id: "flg_f",
        $variant: "b",
        $reason: "DEFAULT",
        $flag_version: 1,
        $eval_source: "local",
      },
    });
  });

  test("one $flag_eval_summary per minute with (flag, variant, source) counts", async () => {
    fake();
    const minute = 1_800_000_000_000;
    vi.setSystemTime(minute + 10_000);
    const h = server(payload(1, [flag("f", "b"), flag("g", "a")]));
    const k = mk();
    await k.flags.ready();
    for (let i = 0; i < 3; i++) k.flags.evaluate(CTX, "f", "z");
    k.flags.getString(CTX, "g", "z");
    k.flags.evaluate(CTX, "missing", "z");
    await adv(50_000);
    const s = await h.events(k, "$flag_eval_summary");
    expect(s).toHaveLength(1);
    expect(s[0].ts).toBe(minute);
    expect(s[0].properties.$evals).toEqual([
      { flag_key: "f", variant: "b", source: "local", evals: 3 },
      { flag_key: "g", variant: "a", source: "local", evals: 1 },
    ]);
  });
});

describe("bootstrap() (05 §6.5)", () => {
  test("local: only client-visible flags, server-locality ones in one evaluate, no exposures", async () => {
    const h = server(
      payload(7, [
        flag("pub", "b", { clientVisible: true }),
        flag("secret", "b", { clientVisible: false }),
        stub("vip", { clientVisible: true, type: "enum", enum: ["v", "w"] }),
        stub("hidden", { clientVisible: false }),
      ]),
      (r) =>
        r.path === EVAL
          ? {
              body: { version: 7, flags: { vip: { value: "v", variant: "v", reason: "DEFAULT" } } },
            }
          : undefined,
    );
    const k = mk();
    await k.flags.ready();
    const boot = await k.flags.bootstrap(CTX);
    expect(boot).toMatchObject({ version: 7, appUserId: "u_1", anonymousId: "anon_1" });
    expect(Object.keys(boot.flags).sort()).toEqual(["pub", "vip"]);
    expect(boot.flags.pub).toEqual({
      key: "pub",
      value: "B",
      variant: "b",
      reason: "DEFAULT",
      flagId: "flg_pub",
      flagVersion: 1,
    });
    expect(boot.flags.vip).toEqual({
      key: "vip",
      value: "v",
      variant: "v",
      reason: "DEFAULT",
      enum: ["v", "w"],
    });
    expect(h.evals().map((r) => JSON.parse(r.body as string).keys)).toEqual([["vip"]]);

    const all = await k.flags.bootstrap(CTX, { clientOnly: false });
    expect(Object.keys(all.flags).sort()).toEqual(["pub", "secret", "vip"]); // Ket left `hidden` out
    expect(h.evals().map((r) => JSON.parse(r.body as string).keys)).toEqual([["vip"], ["hidden"]]);
    expect(await h.events(k, "$flag_exposure")).toEqual([]);
  });

  test("a payload marking every flag (05 §6.5): all-local flags need no Ket call at all", async () => {
    const h = server(
      payload(7, [
        flag("pub", "b", { clientVisible: true }),
        flag("secret", "b", { clientVisible: false }),
        stub("hidden", { clientVisible: false }),
      ]),
    );
    const k = mk();
    await k.flags.ready();
    const boot = await k.flags.bootstrap(CTX);
    expect(Object.keys(boot.flags)).toEqual(["pub"]);
    expect(boot.flags.pub.value).toBe("B");
    expect(h.evals()).toEqual([]);
  });

  test("rules that do not mark client visibility: the default blob stays remote, with client_only", async () => {
    const h = server(payload(7, [flag("pub", "b")]), (r) =>
      r.path === EVAL
        ? { body: { version: 7, flags: { pub: { value: "B", reason: "DEFAULT" } } } }
        : undefined,
    );
    const k = mk();
    await k.flags.ready();
    const boot = await k.flags.bootstrap(CTX);
    expect(boot.flags.pub.value).toBe("B");
    expect(JSON.parse(h.evals()[0].body as string)).toEqual({
      context: CTX,
      exposures: "none",
      client_only: true,
    });
    await k.flags.bootstrap(CTX, { clientOnly: false }); // every flag is the sk's to see: local
    expect(h.evals()).toHaveLength(1);
  });
});

describe("setUserOverride and getConfig (05 §19, §9)", () => {
  test("POST /f/v1/overrides with the sk; null clears; an error answer rejects", async () => {
    const h = server(payload(1, [flag("f", "a")]), (r) =>
      r.path === "/f/v1/overrides"
        ? JSON.parse(r.body as string).key === "nope"
          ? { status: 404, body: { code: "not_found" } }
          : { body: { key: "f", variant: "b" } }
        : undefined,
    );
    const k = mk();
    await k.flags.ready();
    await k.flags.setUserOverride({ appId: "u_1" }, "f", "b", { ttlMs: 60_000 });
    await k.flags.clearUserOverride({ appId: "u_1" }, "f");
    await expect(k.flags.setUserOverride({ appId: "u_1" }, "nope", "b")).rejects.toThrow(/404/);
    const reqs = h.edge.reqs.filter((r) => r.path === "/f/v1/overrides");
    expect(reqs.map((r) => JSON.parse(r.body as string))).toEqual([
      { user: { appId: "u_1" }, key: "f", variant: "b", ttlMs: 60_000 },
      { user: { appId: "u_1" }, key: "f", variant: null },
      { user: { appId: "u_1" }, key: "nope", variant: "b" },
    ]);
    expect(reqs[0].headers.authorization).toBe(`Bearer ${KEY}`);
  });

  test("21 §6.5: a call made inside a span carries the registered traceparent; the rules poll does not", async () => {
    const h = server(payload(1, [flag("f", "a")]), (r) =>
      r.path === "/f/v1/overrides" ? { body: { key: "f", variant: "b" } } : undefined,
    );
    const g = globalThis as Record<symbol, unknown>;
    const tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    g[Symbol.for("ket.trace.headers")] = () => ({ traceparent: tp });
    try {
      const k = mk();
      await k.flags.ready();
      await k.flags.setUserOverride({ appId: "u_1" }, "f", "b");
      const o = h.edge.reqs.find((r) => r.path === "/f/v1/overrides");
      expect(o?.headers.traceparent).toBe(tp);
      expect(
        h.edge.reqs.find((r) => r.path === "/f/v1/rules")?.headers.traceparent,
      ).toBeUndefined();
    } finally {
      delete g[Symbol.for("ket.trace.headers")];
    }
  });

  test("getConfig: the object of a json flag, else the default", async () => {
    server(
      payload(1, [
        flag("cfg", "a", {
          type: "json",
          variants: [
            ["a", { limit: 3 }],
            ["b", "text"],
          ],
        }),
        flag("txt", "b", {
          type: "json",
          variants: [
            ["a", { limit: 3 }],
            ["b", "text"],
          ],
        }),
      ]),
    );
    const k = mk();
    await k.flags.ready();
    expect(k.flags.getConfig(CTX, "cfg", { limit: 1 })).toEqual({ limit: 3 });
    expect(k.flags.getConfig(CTX, "txt", { limit: 1 })).toEqual({ limit: 1 });
    expect(k.flags.getConfig(CTX, "cfg", [0])).toEqual([0]);
  });
});
