import { describe, expect, test, vi } from "vitest";
import { parseStack } from "../src/crash.ts";
import { adv, fake, mk, mockEdge, type Req, tick } from "./helpers.ts";

const ENV = "/i/v1/envelope";

/** The envelope's three lines: header, item header, payload (06 §2.2.1). */
const parse = (r: Req) => {
  const [h, item, payload] = (r.body as string).split("\n");
  return { header: JSON.parse(h), item: JSON.parse(item), crash: JSON.parse(payload), payload };
};
const envelopes = (edge: ReturnType<typeof mockEdge>) =>
  edge.reqs.filter((r) => r.path === ENV).map(parse);
const until = async (edge: ReturnType<typeof mockEdge>, n = 1) =>
  vi.waitFor(() => expect(envelopes(edge).length).toBeGreaterThanOrEqual(n));

describe("stack parsing", () => {
  test("Chrome, Firefox and Safari stacks become frames, oldest call first", () => {
    const o = location.origin;
    const chrome = `TypeError: x is undefined
    at e (${o}/assets/index-4f9a.js:1:18342)
    at async Object.load (${o}/assets/index-4f9a.js:2:10)
    at https://cdn.example.com/lib.js:3:4`;
    expect(parseStack(chrome)).toEqual([
      { abs_path: "https://cdn.example.com/lib.js", lineno: 3, colno: 4, in_app: false },
      {
        function: "Object.load",
        abs_path: `${o}/assets/index-4f9a.js`,
        lineno: 2,
        colno: 10,
        in_app: true,
      },
      {
        function: "e",
        abs_path: `${o}/assets/index-4f9a.js`,
        lineno: 1,
        colno: 18342,
        in_app: true,
      },
    ]);
    const gecko = `e@${o}/a.js:1:2\nload/<@${o}/a.js:5:6\n@${o}/a.js:9:9`;
    expect(parseStack(gecko).map((f) => [f.function, f.lineno])).toEqual([
      [undefined, 9],
      ["load/<", 5],
      ["e", 1],
    ]);
    const safari = `e@${o}/a.js:1:2\nglobal code@${o}/a.js:7:1\n[native code]`;
    expect(parseStack(safari).map((f) => f.function)).toEqual(["global code", "e"]);
    expect(parseStack(undefined)).toEqual([]);
  });
});

describe("captureException", () => {
  test("one ket.crash envelope with the cause chain, breadcrumbs, release and identity", async () => {
    const edge = mockEdge();
    const ket = mk({
      consent: "granted",
      crashes: true,
      release: "web@1.4.2",
      dist: "a1b2",
      environment: "production",
      appVersion: "1.4.2",
      client: "web",
    });
    // Breadcrumbs start once the chunk is in: then fetch is wrapped.
    const raw = globalThis.fetch;
    await vi.waitFor(() => expect(globalThis.fetch).not.toBe(raw));
    ket.identify("u_1", undefined, undefined, { userToken: "aaa.bbb.ccc" });
    ket.track("checkout_started");

    await fetch("https://api.example.com/cart?coupon=SECRET");
    ket.addBreadcrumb({ type: "custom", message: "picked plan" });
    const cause = new RangeError("too big");
    ket.captureException(new Error("save failed", { cause }), {
      tags: { route: "/checkout" },
      n: 1,
    });
    await until(edge);
    const [e] = envelopes(edge);
    const r = edge.reqs.find((x) => x.path === ENV) as Req;
    expect(r.headers["content-type"]).toBe("application/x-ket-envelope");
    expect(r.headers.authorization).toMatch(/^Bearer ket_pk_/);
    expect(e.header).toMatchObject({
      event_id: e.crash.event_id,
      sdk: { name: "ket.js" },
      user_token: "aaa.bbb.ccc",
    });
    expect(typeof e.header.consent).toBe("number");
    expect(e.item).toEqual({
      type: "ket.crash",
      length: new TextEncoder().encode(e.payload).length,
      content_type: "application/json",
    });
    expect(e.crash).toMatchObject({
      platform: "javascript",
      level: "error",
      handled: true,
      release: "web@1.4.2",
      dist: "a1b2",
      environment: "production",
      client: "web",
      tags: { route: "/checkout" },
      extra: { n: 1 },
      user: { app_user_id: "u_1", anonymous_id: ket.anonymousId },
    });
    expect(e.crash.session_id).toMatch(/^[0-9a-f-]{36}$/);
    expect(
      e.crash.exception.map((x: { type: string; value: string }) => [x.type, x.value]),
    ).toEqual([
      ["RangeError", "too big"],
      ["Error", "save failed"],
    ]);
    expect(e.crash.exception[1].mechanism).toEqual({ type: "generic", handled: true });
    const crumbs = e.crash.breadcrumbs as { type: string; message?: string }[];
    expect(crumbs.map((b) => [b.type, b.message])).toEqual(
      expect.arrayContaining([
        ["event", "checkout_started"],
        ["http", "GET https://api.example.com/cart 200"],
        ["custom", "picked plan"],
      ]),
    );
    // Ket's own requests are not breadcrumbs, and no query string is kept.
    expect(JSON.stringify(crumbs)).not.toMatch(/SECRET|ket\.test/);
  });

  test("without a consent grant the crash is sent without identifiers or token", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "pending" });
    ket.captureException(new Error("x"));
    await until(edge);
    const [e] = envelopes(edge);
    expect(e.crash.user).toBeUndefined();
    expect(e.crash.session_id).toBeUndefined();
    expect(e.header.user_token).toBeUndefined();
  });

  test("captureMessage sends a message item; ignoreErrors, sampleRate, beforeSend and the repeat rule drop", async () => {
    const edge = mockEdge();
    const ket = mk({
      consent: "granted",
      crashes: {
        globalHandlers: false,
        ignoreErrors: ["ResizeObserver", /^Error: noisy/],
        beforeSend: (c) => (c.message === "drop me" ? null : c),
      },
    });
    ket.captureException(new Error("ResizeObserver loop limit exceeded"));
    ket.captureException(new Error("noisy thing"));
    ket.captureMessage("drop me");
    ket.captureMessage("checkout slow", "warning");
    ket.captureMessage("checkout slow", "warning"); // the same within 5 s
    await until(edge);
    await new Promise((r) => setTimeout(r, 10));
    expect(envelopes(edge).map((e) => [e.crash.message, e.crash.level])).toEqual([
      ["checkout slow", "warning"],
    ]);

    const none = mockEdge();
    const k2 = mk({ consent: "granted", crashes: { sampleRate: 0 } });
    k2.captureException(new Error("sampled out"));
    await new Promise((r) => setTimeout(r, 10));
    expect(envelopes(none)).toEqual([]);
  });

  test("a failed send is retried with backoff and kept in localStorage without the token", async () => {
    fake();
    let down = true;
    const edge = mockEdge((r) => (r.path === ENV && down ? { status: 503 } : undefined));
    const ket = mk({ consent: "granted" });
    ket.identify("u_1", undefined, undefined, { userToken: "tok.en.x" });
    ket.captureException(new Error("offline"));
    await adv(0);
    await vi.waitFor(() => expect(envelopes(edge)).toHaveLength(1));
    const stored = Object.keys(localStorage).find((k) => k.endsWith(":crashes")) as string;
    expect(stored).toBeTruthy();
    expect(localStorage.getItem(stored)).toContain("offline");
    expect(localStorage.getItem(stored)).not.toContain("tok.en.x");
    down = false;
    await adv(30_000);
    await vi.waitFor(() => expect(envelopes(edge)).toHaveLength(2));
    expect(envelopes(edge)[1].header.user_token).toBe("tok.en.x");
    expect(localStorage.getItem(stored)).toBeNull();
  });
});

describe("queue overflow", () => {
  test("a crash captured while one is in flight drops the oldest unsent one, not the in-flight one", async () => {
    fake();
    const edge = mockEdge();
    const inner = globalThis.fetch;
    let release = () => {};
    const gate = new Promise<void>((r) => {
      release = r;
    });
    let held = 0;
    vi.stubGlobal("fetch", async (u: string | URL, i?: RequestInit) => {
      if (String(u).endsWith(ENV) && held++ === 0) {
        await gate;
        return new Response("", { status: 503 }); // the in-flight send fails: it must be retried
      }
      return inner(u, i);
    });
    const ket = mk({ consent: "granted", crashes: { globalHandlers: false } });
    ket.captureMessage("m0");
    await vi.waitFor(() => expect(held).toBe(1));
    for (let i = 1; i <= 30; i++) {
      if (i === 15) vi.setSystemTime(Date.now() + 61_000); // past the 30-per-minute cap
      ket.captureMessage(`m${i}`);
    }
    await tick();
    release();
    await adv(0);
    await adv(30_000);
    await until(edge, 30);
    await tick();
    expect(envelopes(edge).map((e) => e.crash.message)).toEqual([
      "m0",
      ...Array.from({ length: 29 }, (_, i) => `m${i + 2}`),
    ]);
  });
});

describe("global handlers", () => {
  test("window error and unhandledrejection are unhandled crashes; consoleErrors reports console.error", async () => {
    const edge = mockEdge();
    const quiet = vi.spyOn(console, "error").mockImplementation(() => {});
    mk({ consent: "granted", crashes: { consoleErrors: true } });
    // The chunk installs its listeners once loaded: then console.error is wrapped.
    await vi.waitFor(() => expect(console.error).not.toBe(quiet));
    window.dispatchEvent(
      new ErrorEvent("error", { error: new TypeError("a is null"), message: "a is null" }),
    );
    window.dispatchEvent(
      Object.assign(new Event("unhandledrejection"), {
        reason: "nope",
        promise: Promise.resolve(),
      }),
    );
    console.error("render failed", { id: 3 });
    expect(quiet).toHaveBeenCalledWith("render failed", { id: 3 });
    await until(edge, 3);
    const got = envelopes(edge).map((e) => e.crash);
    expect(got[0]).toMatchObject({ level: "fatal", handled: false });
    expect(got[0].exception[0]).toMatchObject({
      type: "TypeError",
      value: "a is null",
      mechanism: { type: "onerror", handled: false },
    });
    expect(got[1].exception[0]).toMatchObject({
      type: "Error",
      value: "Non-Error promise rejection: nope",
      mechanism: { type: "onunhandledrejection", handled: false },
    });
    expect(got[2]).toMatchObject({ message: 'render failed {"id":3}', level: "error" });
    expect(got[2].breadcrumbs.some((b: { type: string }) => b.type === "console")).toBe(true);
  });

  test("shutdown removes the handlers and restores fetch and console", async () => {
    mockEdge();
    const fetch0 = globalThis.fetch;
    const log0 = console.log;
    const ket = mk({ consent: "granted", crashes: true });
    await vi.waitFor(() => expect(globalThis.fetch).not.toBe(fetch0));
    expect(console.log).not.toBe(log0);
    await ket.shutdown();
    expect(globalThis.fetch).toBe(fetch0);
    expect(console.log).toBe(log0);
  });
});
