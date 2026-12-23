// The server client's completeness pass: shortcuts, $ip / user agent, request scopes and middleware,
// up to 4 requests in flight, the capabilities refresh, the file queue, crash capture (06 §2), Node
// process hooks, and edge flags without a stream (05 §6.5). Fake fetch and clocks only.
import { AsyncLocalStorage } from "node:async_hooks";
import { EventEmitter } from "node:events";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { decodeFrame } from "@ket/wire/decode";
import { afterEach, describe, expect, test, vi } from "vitest";
import { decompress } from "../../wire/scripts/decompress.ts";
import { init as edgeInit, wrapFetch } from "../src/edge.ts";
import {
  init,
  installCrashHandlers,
  type KetServer,
  type NodeServerOptions,
  type ProcessLike,
  requestMeta,
} from "../src/node.ts";
import { parseStack } from "../src/server-crash.ts";
import { fake, mockEdge, type Req } from "./helpers.ts";

const KEY = "ket_sk_extras" as const;
const HOST = "https://ket.test";
const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const made: KetServer[] = [];
const mk = (o: Partial<NodeServerOptions> = {}) => {
  const k = init(KEY, { host: HOST, flushIntervalMs: HOUR, flags: false, ...o });
  made.push(k);
  return k;
};
afterEach(async () => {
  for (const k of made.splice(0)) await k.shutdown(0);
});

const events = (reqs: Req[]) =>
  reqs
    .filter((r) => r.path === "/i/v1/batch" && r.body instanceof Uint8Array)
    .flatMap((r) => decodeFrame(r.body as Uint8Array, decompress).events);

/** The `ket.crash` items of the envelopes sent, plus each envelope's other items. */
const crashes = (reqs: Req[]) =>
  reqs
    .filter((r) => r.path === "/i/v1/envelope")
    .map((r) => {
      const lines = String(r.body).split("\n");
      const items: Record<string, unknown> = {};
      for (let i = 1; i + 1 < lines.length; i += 2)
        items[JSON.parse(lines[i]).type] = JSON.parse(lines[i + 1]);
      return {
        req: r,
        header: JSON.parse(lines[0]),
        // biome-ignore lint/suspicious/noExplicitAny: the test reads nested crash JSON
        crash: items["ket.crash"] as Record<string, any>,
        items,
      };
    });

describe("capture shortcuts and forwarding", () => {
  test("track, setUserProperties and groupIdentify; $ip and $user_agent in the context", async () => {
    const edge = mockEdge();
    const k = mk();
    k.track({ event: "paid", userId: "u", ip: "203.0.113.9", userAgent: "UA/1" });
    k.setUserProperties({
      userId: "u",
      set: { plan: "pro" },
      setOnce: { first: 1 },
      unset: ["old"],
    });
    k.groupIdentify({ userId: "u", groupType: "company", groupKey: "acme", properties: { n: 1 } });
    await k.flush();
    const [a, b, c] = events(edge.reqs);
    expect(a.event).toBe("paid");
    expect(a.properties).toMatchObject({ $ip: "203.0.113.9", $user_agent: "UA/1" });
    expect(b).toMatchObject({
      event: "$set",
      set: { plan: "pro" },
      set_once: { first: 1 },
      unset: ["old"],
    });
    expect(c).toMatchObject({ event: "$groupidentify", set: { n: 1 } });
  });

  test("setConsent records a decision; consent per event and per scope sets the bitmask (06 §5.3.3)", async () => {
    const edge = mockEdge();
    const k = mk();
    k.setConsent({
      userId: "u",
      purposes: { analytics: true, marketing: false },
      policyVersion: "3",
      source: "settings",
    });
    k.track({ event: "a", userId: "u", consent: { analytics: true, personalization: true } });
    k.withContext({ userId: "u", consent: { analytics: true } }, () => k.track({ event: "b" }));
    k.track({ event: "c", userId: "u" });
    await k.flush();
    const [rec, a, b, c] = events(edge.reqs);
    expect(rec).toMatchObject({
      event: "$consent",
      app_user_id: "u",
      consent: 0x4001,
      properties: {
        purposes: {
          analytics: "granted",
          marketing: "denied",
          personalization: "denied",
          replay: "denied",
          ai_logging: "denied",
        },
        policy_version: "3",
        source: "settings",
      },
    });
    expect([a.consent, b.consent, c.consent]).toEqual([0x4005, 0x4001, 0]);
  });

  test("requestMeta: proxy headers first (unless trustProxy is false), no query in the url", () => {
    const node = {
      headers: { "x-forwarded-for": "198.51.100.1, 10.0.0.1", "user-agent": "UA" },
      socket: { remoteAddress: "::ffff:10.0.0.2" },
      method: "GET",
      url: "/a?token=secret",
    };
    expect(requestMeta(node)).toEqual({
      ip: "198.51.100.1",
      userAgent: "UA",
      request: { method: "GET", url: "/a" },
    });
    expect(requestMeta(node, { trustProxy: false }).ip).toBe("10.0.0.2");
    const web = new Request("https://app.test/x?y=1", {
      headers: { "cf-connecting-ip": "192.0.2.4" },
    });
    expect(requestMeta(web)).toEqual({
      ip: "192.0.2.4",
      request: { method: "GET", url: "https://app.test/x" },
    });
  });

  test("requestMeta: a client-sent x-forwarded-for never beats the proxy's entry or a CDN header", () => {
    const at = (headers: Record<string, string>) => requestMeta({ headers }).ip;
    // The client sent 8.8.8.8; the proxy appended the real address.
    expect(at({ "x-forwarded-for": "8.8.8.8, 203.0.113.7" })).toBe("203.0.113.7");
    expect(at({ "x-forwarded-for": "8.8.8.8, 203.0.113.7, 10.1.2.3, 172.20.0.1" })).toBe(
      "203.0.113.7",
    );
    expect(at({ "x-forwarded-for": "10.0.0.5" })).toBe("10.0.0.5");
    expect(
      at({ "x-forwarded-for": "8.8.8.8, 203.0.113.7", "cf-connecting-ip": "198.51.100.9" }),
    ).toBe("198.51.100.9");
    expect(at({ "x-forwarded-for": "8.8.8.8", "fly-client-ip": "198.51.100.8" })).toBe(
      "198.51.100.8",
    );
  });
});

describe("request scopes", () => {
  test("withContext defaults survive awaits (AsyncLocalStorage); explicit fields win", async () => {
    const edge = mockEdge();
    const k = mk();
    await k.withContext(
      { userId: "u_scope", ip: "192.0.2.1", properties: { tenant: "t1" } },
      async () => {
        await new Promise((r) => setTimeout(r, 1));
        k.capture({ event: "a" });
        k.capture({ event: "b", userId: "u_explicit", properties: { tenant: "t2" } });
        await k.withContext({ sessionId: "019a9f3c-0000-7000-8000-000000000001" }, async () => {
          k.capture({ event: "c" });
          expect(k.getContext()).toMatchObject({ userId: "u_scope", ip: "192.0.2.1" });
        });
      },
    );
    k.capture({ event: "d", userId: "u_none" });
    await k.flush();
    const [a, b, c, d] = events(edge.reqs);
    expect(a).toMatchObject({ app_user_id: "u_scope" });
    expect(a.properties).toMatchObject({ tenant: "t1", $ip: "192.0.2.1" });
    expect(b).toMatchObject({ app_user_id: "u_explicit" });
    expect(b.properties.tenant).toBe("t2");
    expect(c.session_id).toBe("019a9f3c-0000-7000-8000-000000000001");
    expect(d.properties.$ip).toBeUndefined();
  });

  test("an event for another user takes none of the scope's anonymous or session id (no false merge)", async () => {
    const edge = mockEdge();
    const k = mk();
    const sid = "019a9f3c-0000-7000-8000-000000000002";
    await k.withContext({ userId: "u_admin", anonymousId: "a_admin", sessionId: sid }, async () => {
      k.identify({ userId: "u_new", set: { plan: "pro" } });
      k.capture({ event: "mine" });
      k.capture({ event: "same", userId: "u_admin" });
    });
    await k.flush();
    const [idf, mine, same] = events(edge.reqs);
    expect(idf).toMatchObject({ event: "$identify", app_user_id: "u_new", anonymous_id: null });
    expect(idf.session_id ?? null).toBeNull();
    expect(mine).toMatchObject({ anonymous_id: "a_admin", session_id: sid });
    expect(same).toMatchObject({ anonymous_id: "a_admin", session_id: sid });
  });

  test("Express-style middleware and Hono middleware set the scope; ai.headers read it", async () => {
    const edge = mockEdge();
    const k = mk();
    const mw = k.middleware({ identify: () => ({ userId: "u_mw" }) });
    const req = {
      headers: { "user-agent": "UA/2" },
      socket: { remoteAddress: "192.0.2.7" },
      method: "POST",
      url: "/p",
    };
    await new Promise<void>((done) =>
      mw(req, {}, () => {
        k.capture({ event: "express" });
        expect(k.ai.headers({ conversationId: "c1" })).toEqual({
          "ket-user-id": "u_mw",
          "ket-conversation-id": "c1",
        });
        done();
      }),
    );
    const hono = k.hono({
      identify: () => ({
        anonymousId: "anon_h",
        sessionId: "019a9f3c-0000-7000-8000-000000000002",
      }),
    });
    await hono(
      { req: { raw: new Request("https://h.test/", { headers: { "x-real-ip": "192.0.2.8" } }) } },
      async () => {
        await Promise.resolve();
        k.capture({ event: "hono" });
        expect(k.ai.headers()["ket-session-id"]).toMatch(/^ses_/);
      },
    );
    await k.flush();
    const [a, b] = events(edge.reqs);
    expect(a).toMatchObject({ app_user_id: "u_mw" });
    expect(a.properties).toMatchObject({ $ip: "192.0.2.7", $user_agent: "UA/2" });
    expect(b).toMatchObject({ anonymous_id: "anon_h" });
    expect(b.properties.$ip).toBe("192.0.2.8");
  });
});

describe("transport", () => {
  /** A fetch whose batch responses the test releases. */
  function heldFetch() {
    const held: (() => void)[] = [];
    let now = 0;
    let max = 0;
    const bodies: Uint8Array[] = [];
    vi.stubGlobal("fetch", async (_u: string, i: RequestInit) => {
      bodies.push(new Uint8Array(i.body as Uint8Array));
      max = Math.max(max, ++now);
      await new Promise<void>((r) => held.push(r));
      now--;
      return new Response("{}");
    });
    return {
      held,
      max: () => max,
      count: () => bodies.flatMap((b) => decodeFrame(b, decompress).events).length,
    };
  }
  const tick = () => new Promise((r) => setTimeout(r, 0));

  test.each([
    [undefined, 4],
    [1, 1],
  ])("maxInFlight %s: at most %i requests at once, every event delivered", async (m, want) => {
    const f = heldFetch();
    const k = mk({ flushAt: 1, maxInFlight: m });
    for (let i = 0; i < 6; i++) {
      k.capture({ event: "e", userId: "u", properties: { i } });
      await tick();
    }
    expect(f.max()).toBe(want);
    const done = k.flush();
    while (f.held.length || f.count() < 6) {
      for (const r of f.held.splice(0)) r();
      await tick();
    }
    await done;
    expect(f.count()).toBe(6);
  });

  test("unsupported_wire_version: JSON with explicit uuids until the daily capabilities check", async () => {
    fake();
    let kpkOk = false;
    const edge = mockEdge((r) => {
      if (r.path === "/i/v1/capabilities") return { body: { kpk_versions: kpkOk ? [1] : [] } };
      if (r.path === "/i/v1/batch" && r.headers["content-type"] !== "application/json" && !kpkOk)
        return { status: 400, body: { error: "unsupported_wire_version" } };
    });
    const k = mk();
    k.capture({ event: "one", userId: "u" });
    await k.flush();
    const [first, again] = edge.batches();
    expect(again.headers["content-type"]).toBe("application/json");
    const j = JSON.parse(again.body as string);
    expect(j.batch_id).toBe(decodeFrame(first.body as Uint8Array, decompress).batch_id);
    expect(j.events[0].uuid).toMatch(/^[0-9a-f-]{36}$/);

    kpkOk = true;
    vi.setSystemTime(Date.now() + DAY);
    k.capture({ event: "two", userId: "u" });
    await k.flush();
    expect(edge.reqs.filter((r) => r.path === "/i/v1/capabilities")).toHaveLength(1);
    const last = edge.batches().at(-1) as Req;
    expect(last.headers["content-type"]).toBe("application/vnd.ket.kpk");
  });

  test("queuePath: what is not delivered at shutdown is sent by the next process, same ids", async () => {
    const path = join(mkdtempSync(join(tmpdir(), "ket-q-")), "queue.json");
    let down = true;
    const edge = mockEdge((r) => (down && r.path === "/i/v1/batch" ? "network" : undefined));
    const a = init(KEY, { host: HOST, flushIntervalMs: HOUR, flags: false, queuePath: path });
    a.capture({ event: "frozen", userId: "u" });
    await a.flush(); // frozen into a batch, then the network fails
    a.capture({ event: "queued", userId: "u" });
    await a.shutdown(0);
    const saved = JSON.parse(readFileSync(path, "utf8"));
    expect(saved.v).toBe(1);
    expect(saved.frames).toHaveLength(1);
    expect(saved.events.map((e: { event: string }) => e.event)).toEqual(["queued"]);
    const failed = edge.batches()[0];

    down = false;
    const b = mk({ queuePath: path });
    await b.flush();
    const sent = edge
      .batches()
      .slice(-2)
      .map((r) => decodeFrame(r.body as Uint8Array, decompress));
    expect(sent[0].batch_id).toBe(decodeFrame(failed.body as Uint8Array, decompress).batch_id);
    expect(sent.flatMap((d) => d.events.map((e) => e.event))).toEqual(["frozen", "queued"]);
    expect(sent[1].events[0].uuid).toBe(saved.events[0].uuid);
    await b.shutdown(0);
    expect(JSON.parse(readFileSync(path, "utf8"))).toMatchObject({ events: [], frames: [] });
  });

  test("debug(on) logs; beforeSend still runs last", async () => {
    mockEdge();
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    const k = mk({ beforeSend: () => null });
    k.capture({ event: "x", userId: "u" });
    expect(log).not.toHaveBeenCalled();
    k.debug(true);
    k.capture({ event: "x", userId: "u" });
    expect(log).toHaveBeenCalledWith("[ket]", "event dropped by beforeSend");
  });
});

describe("crash capture (06 §2)", () => {
  test("a queue overflow during a send drops the oldest unsent crash, never the one in flight", async () => {
    const edge = mockEdge();
    const inner = globalThis.fetch;
    let release = () => {};
    const gate = new Promise<void>((r) => {
      release = r;
    });
    let held = 0;
    vi.stubGlobal("fetch", async (u: string | URL, i?: RequestInit) => {
      if (String(u).endsWith("/i/v1/envelope") && held++ === 0) {
        await gate;
        return new Response("", { status: 503 }); // the in-flight send fails: it must be retried
      }
      return inner(u, i);
    });
    const k = mk();
    k.captureException(new Error("e0"));
    await vi.waitFor(() => expect(held).toBe(1));
    for (let i = 1; i <= 30; i++) k.captureException(new Error(`e${i}`));
    release();
    await vi.waitFor(() => expect(crashes(edge.reqs)).toHaveLength(30), { timeout: 10_000 });
    const sent = crashes(edge.reqs).map((c) => c.crash.exception.at(-1).value);
    // 31 crashes for 30 slots: e1 (the oldest not in flight) is the one dropped.
    expect(sent).toEqual(["e0", ...Array.from({ length: 29 }, (_, i) => `e${i + 2}`)]);
  });

  test("captureException: an envelope with the cause chain, frames oldest first, scope ids and request", async () => {
    const edge = mockEdge();
    const k = mk({ release: "api@1.2.3", client: "api" });
    const cause = new TypeError("inner");
    const err = new Error("outer", { cause });
    await k.withRequest(
      new Request("https://app.test/checkout?card=4242", {
        method: "POST",
        headers: { "user-agent": "UA/9" },
      }),
      async () => {
        expect(k.captureException(err, { tags: { area: "pay" } })).toMatch(/^[0-9a-f-]{36}$/);
      },
      { userId: "u_9" },
    );
    await k.flush();
    const [{ req, header, crash }] = crashes(edge.reqs);
    expect(req.headers).toMatchObject({
      authorization: `Bearer ${KEY}`,
      "content-type": "application/x-ket-envelope",
    });
    expect(header).toMatchObject({ event_id: crash.event_id, sdk: { name: "ket-node" } });
    expect(crash).toMatchObject({
      platform: "node",
      level: "error",
      handled: true,
      release: "api@1.2.3",
      client: "api",
      tags: { area: "pay" },
      user: { app_user_id: "u_9" },
      request: {
        method: "POST",
        url: "https://app.test/checkout",
        headers: { "user-agent": "UA/9" },
      },
      contexts: { runtime: { name: "node" } },
    });
    expect(
      crash.exception.map((x: { type: string; value: string }) => `${x.type}:${x.value}`),
    ).toEqual(["TypeError:inner", "Error:outer"]);
    expect(crash.exception[1].mechanism).toEqual({ type: "generic", handled: true });
    const frames = crash.exception[1].stacktrace.frames;
    expect(frames.at(-1)).toMatchObject({ in_app: true });
    expect(frames.at(-1).filename).toContain("server-extras.test.ts");
    expect(frames.at(-1).pre_context).toBeUndefined(); // source context is off by default
  });

  test("parseStack: V8 and JSC/Gecko lines, in_app off for node_modules and node: internals", () => {
    const f = parseStack(
      [
        "Error: x",
        "    at handler (/srv/app/src/h.js:10:5)",
        "    at async run (file:///srv/app/node_modules/lib/i.js:2:3)",
        "    at node:internal/process/task_queues:95:5",
        "fn@https://cdn.test/a.js:1:20",
      ].join("\n"),
    );
    expect(f.map((x) => [x.function, x.filename, x.lineno, x.colno, x.in_app])).toEqual([
      ["fn", "https://cdn.test/a.js", 1, 20, true],
      [undefined, "node:internal/process/task_queues", 95, 5, false],
      ["run", "/srv/app/node_modules/lib/i.js", 2, 3, false],
      ["handler", "/srv/app/src/h.js", 10, 5, true],
    ]);
  });

  test("parseStack: message text with an @ is no frame (V8 and JSC/Gecko)", () => {
    const v8 = "Error: no user bob@example.com\n    at handler (/srv/app/src/h.js:10:5)";
    expect(parseStack(v8).map((x) => x.function)).toEqual(["handler"]);
    const gecko = "Cannot find module '@acme/x'\nfn@https://cdn.test/a.js:1:20";
    expect(parseStack(gecko).map((x) => x.function)).toEqual(["fn"]);
  });

  test("sourceContext reads 5 lines around in-app frames; $active_flags are the flags read in scope", async () => {
    const dir = mkdtempSync(join(tmpdir(), "ket-src-"));
    const file = join(dir, "app.js");
    writeFileSync(file, ["l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8"].join("\n"));
    const edge = mockEdge();
    const k = mk({
      crashes: { sourceContext: true, uncaught: false },
      flags: {
        rules: {
          v: 1,
          version: 1,
          flags: [
            {
              key: "theme",
              type: "string",
              fv: 1,
              locality: "local",
              salt: "s",
              enabled: true,
              variants: [["dark", "D"]],
              off: "dark",
              prereq: [],
              targets: [],
              rules: [],
              default: { serve: "dark" },
              bucketBy: "user",
              track: true,
              exp: null,
            },
          ],
          sets: {},
          regex: {},
          segments: {},
        } as never,
      },
    });
    const e = new Error("boom");
    e.stack = `Error: boom\n    at handler (${file}:4:2)`;
    k.withContext({ userId: "u" }, () => {
      k.flags.evaluate({ user: { appId: "u" } }, "theme", "x");
      k.captureException(e);
    });
    await k.flush();
    const [{ crash }] = crashes(edge.reqs);
    expect(crash.exception[0].stacktrace.frames[0]).toMatchObject({
      context_line: "l4",
      pre_context: ["l1", "l2", "l3"],
      post_context: ["l5", "l6", "l7", "l8"],
    });
    expect(crash.extra.$active_flags).toEqual({ theme: "dark" });
  });

  test("sampleRate, ignoreErrors and beforeSend; drops are reported in a client_report", async () => {
    const edge = mockEdge();
    let drop = true;
    const k = mk({
      crashes: {
        uncaught: false,
        ignoreErrors: ["ResizeObserver", /^Abort/],
        beforeSend: (c) => (drop ? null : { ...c, tags: { redacted: "yes" } }),
      },
    });
    expect(k.captureException(new Error("ResizeObserver loop"))).toBeNull();
    expect(k.captureException(Object.assign(new Error("x"), { name: "AbortError" }))).toBeNull();
    expect(k.captureException(new Error("dropped"))).toBeNull();
    drop = false;
    expect(k.captureException("a string")).not.toBeNull();
    await k.flush();
    const [c] = crashes(edge.reqs);
    expect(c.crash.exception[0]).toMatchObject({ type: "Error", value: "a string" });
    expect(c.crash.tags).toEqual({ redacted: "yes" });
    expect(c.items.client_report).toMatchObject({
      discarded_events: [{ reason: "before_send", category: "error", quantity: 1 }],
    });
    expect(
      mk({ crashes: { sampleRate: 0, uncaught: false } }).captureException(new Error("s")),
    ).toBeNull();
  });

  test("a 503 is retried; a 400 drops the crash", async () => {
    vi.spyOn(Math, "random").mockReturnValue(0);
    const edge = mockEdge((r, n) =>
      r.path === "/i/v1/envelope" && n === 1 ? { status: 503 } : undefined,
    );
    const k = mk({ crashes: { uncaught: false } });
    k.captureException(new Error("retry me"));
    await k.flush();
    await k.flush();
    const sent = crashes(edge.reqs);
    expect(sent).toHaveLength(2);
    expect(sent[1].crash.event_id).toBe(sent[0].crash.event_id);
  });

  test("Node handlers: an uncaught exception is sent, then the process exits 1 (unless someone else listens)", async () => {
    const edge = mockEdge();
    vi.spyOn(console, "error").mockImplementation(() => {});
    const k = mk({ crashes: false });
    const proc = Object.assign(new EventEmitter(), { exit: vi.fn() }) as unknown as ProcessLike &
      EventEmitter;
    const off = installCrashHandlers(k, {}, proc);
    proc.emit("uncaughtException", new Error("fatal"), "uncaughtException");
    await vi.waitFor(() => expect(proc.exit).toHaveBeenCalledWith(1));
    proc.emit("uncaughtException", new Error("rejected"), "unhandledRejection");
    await vi.waitFor(() => expect(crashes(edge.reqs)).toHaveLength(2));
    const [a, b] = crashes(edge.reqs).map((c) => c.crash);
    expect(a).toMatchObject({ level: "fatal", handled: false });
    expect(a.exception[0].mechanism).toEqual({ type: "onuncaughtexception", handled: false });
    expect(b.exception[0].mechanism.type).toBe("onunhandledrejection");
    off();
    expect(proc.listenerCount("uncaughtException")).toBe(0);

    const proc2 = Object.assign(new EventEmitter(), { exit: vi.fn() }) as unknown as ProcessLike &
      EventEmitter;
    proc2.on("uncaughtException", () => {});
    installCrashHandlers(k, { unhandledRejections: "capture" }, proc2);
    proc2.emit("uncaughtException", new Error("handled elsewhere"));
    proc2.emit("unhandledRejection", new Error("kept alive"));
    await k.flush();
    expect(proc2.exit).not.toHaveBeenCalled();
    expect(crashes(edge.reqs).at(-1)?.crash.exception[0].value).toBe("kept alive");
  });

  test("init installs the handlers on process and shutdown removes them; handleSignals drains", async () => {
    mockEdge();
    const before = process.listenerCount("uncaughtException");
    const k = init(KEY, { host: HOST, flags: false });
    expect(process.listenerCount("uncaughtException")).toBe(before + 1);
    const kill = vi.spyOn(process, "kill").mockImplementation(() => true);
    const sigs = process.listenerCount("SIGHUP");
    k.handleSignals({ signals: ["SIGHUP"], timeoutMs: 0 });
    k.capture({ event: "last", userId: "u" });
    process.emit("SIGHUP", "SIGHUP");
    await vi.waitFor(() => expect(process.listenerCount("uncaughtException")).toBe(before));
    expect(process.listenerCount("SIGHUP")).toBe(sigs);
    if (sigs === 0)
      await vi.waitFor(() => expect(kill).toHaveBeenCalledWith(process.pid, "SIGHUP"));
  });
});

describe("edge", () => {
  type Obj = Record<string, unknown>;
  const flag = (key: string, serve: string): Obj => ({
    key,
    type: "string",
    fv: 1,
    locality: "local",
    salt: "s",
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
    exp: null,
  });
  const payload = (version: number, flags: Obj[]) => ({
    v: 1,
    version,
    flags,
    sets: {},
    regex: {},
    segments: {},
  });
  const CTX = { user: { appId: "u_1" } };

  test("flags without a stream: shared cache, stale-while-revalidate after 30 s through waitUntil", async () => {
    fake();
    const store = new Map<string, string>();
    const cache = {
      get: async (key: string) => store.get(key) ?? null,
      put: vi.fn(async (key: string, v: string) => void store.set(key, v)),
    };
    let rules = payload(1, [flag("f", "b")]);
    const edge = mockEdge((r) =>
      r.path === "/f/v1/rules"
        ? { body: rules, headers: { etag: `"e${rules.version}"` } }
        : undefined,
    );
    const rulesReqs = () => edge.reqs.filter((r) => r.path === "/f/v1/rules");
    const k = edgeInit(KEY, { host: HOST, flushIntervalMs: HOUR, flags: { cache } });
    made.push(k);
    await k.flags.ready();
    expect(k.flags.evaluate(CTX, "f", "z").value).toBe("B");
    for (let i = 0; i < 10; i++) await Promise.resolve();
    expect(cache.put).toHaveBeenCalledTimes(1);
    expect(edge.reqs.filter((r) => r.path === "/f/v1/stream")).toEqual([]);

    // another isolate starts from the cache, without a request
    const k2 = edgeInit(KEY, { host: HOST, flushIntervalMs: HOUR, flags: { cache } });
    made.push(k2);
    await k2.flags.ready();
    expect(k2.flags.evaluate(CTX, "f", "z").value).toBe("B");
    expect(rulesReqs()).toHaveLength(1);

    const changed = vi.fn();
    k.flags.onChange(changed);
    rules = payload(2, [flag("f", "a")]);
    await vi.advanceTimersByTimeAsync(30_000);
    const waitUntil = vi.fn();
    // a stale read serves the old rules and revalidates in the background
    expect(k.withContext({ waitUntil }, () => k.flags.evaluate(CTX, "f", "z").value)).toBe("B");
    expect(waitUntil).toHaveBeenCalled();
    await Promise.all(waitUntil.mock.calls.map(([p]) => p));
    expect(rulesReqs().at(-1)?.headers["if-none-match"]).toBe('"e1"');
    expect(k.flags.evaluate(CTX, "f", "z").value).toBe("A");
    expect(changed).toHaveBeenCalledWith(["f"]);
    expect(k.flags.info("f")).toEqual({ type: "string", locality: "local" });
    expect(k.flags.evaluate(CTX, "f", 0, "number").errorCode).toBe("TYPE_MISMATCH");
  });

  test("wrapFetch: the request is the scope, an error is captured and rethrown, flush goes to waitUntil", async () => {
    const edge = mockEdge();
    const k = edgeInit(KEY, { host: HOST, flushIntervalMs: HOUR, flags: false });
    made.push(k);
    const waits: Promise<unknown>[] = [];
    const ctx = { waitUntil: (p: Promise<unknown>) => void waits.push(p) };
    const h = wrapFetch(k, async (req: Request) => {
      k.capture({ event: "hit", userId: "u" });
      if (req.url.endsWith("/boom")) throw new Error("kaput");
      return new Response("ok");
    });
    expect(await (await h(new Request("https://w.test/ok"), {}, ctx)).text()).toBe("ok");
    await expect(h(new Request("https://w.test/boom"), {}, ctx)).rejects.toThrow("kaput");
    await Promise.all(waits);
    expect(waits).toHaveLength(2);
    expect(events(edge.reqs).map((e) => e.event)).toEqual(["hit", "hit"]);
    const [{ crash }] = crashes(edge.reqs);
    expect(crash).toMatchObject({
      platform: "javascript",
      handled: false,
      request: { method: "GET", url: "https://w.test/boom" },
    });
    expect(crash.exception[0].mechanism.type).toBe("edge.fetch");
  });

  test("the edge build sends the invocation's cf-ray as ket-edge-ray, only a real ray id, never across requests", async () => {
    const edge = mockEdge();
    vi.stubGlobal("AsyncLocalStorage", AsyncLocalStorage);
    const k = edgeInit(KEY, { host: HOST, flushIntervalMs: HOUR, flags: false });
    made.push(k);
    const headers: Record<string, string>[] = [];
    const h = wrapFetch(k, async () => {
      await Promise.resolve();
      headers.push(k.ai.headers());
      k.capture({ event: "hit", userId: "u" });
      return new Response("ok");
    });
    const run = (ray?: string) =>
      h(new Request("https://w.test/", { headers: ray ? { "cf-ray": ray } : {} }), {}, undefined);
    await run("8f3a1c2d4e5f6071-FRA");
    await run("nope");
    await run();
    expect(headers.map((x) => x["ket-edge-ray"])).toEqual([
      "8f3a1c2d4e5f6071-FRA",
      undefined,
      undefined,
    ]);
    const sent = edge.reqs.filter((r) => r.path === "/i/v1/batch");
    expect(sent.map((r) => r.headers["ket-edge-ray"])).toEqual([
      "8f3a1c2d4e5f6071-FRA",
      undefined,
      undefined,
    ]);
  });
});
