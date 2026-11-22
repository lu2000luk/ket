import { describe, expect, test, vi } from "vitest";
import { fake, frameOf, mk, mockEdge, newKey, tick } from "./helpers.ts";

const jwt = (exp: number) => `h.${btoa(JSON.stringify({ sub: "u1", exp })).replace(/=/g, "")}.s`;

describe("identify, alias, reset", () => {
  test("identify attaches the app user and keeps the anonymous id; it survives a reload", async () => {
    const key = newKey();
    const edge = mockEdge();
    const a = mk({ consent: "granted" }, key);
    const anon = a.anonymousId;
    a.track("before");
    a.identify("u_1", { plan: "pro" });
    a.track("after");
    await a.flush();
    await a.shutdown();
    const evs = edge.kpk()[0].events;
    expect(evs.map((e) => [e.event, e.app_user_id, e.anonymous_id])).toEqual([
      ["before", null, anon],
      ["$identify", "u_1", anon],
      ["after", "u_1", anon],
    ]);
    const b = mk({ consent: "granted" }, key);
    expect(b.anonymousId).toBe(anon);
    expect(b.appUserId).toBe("u_1");
  });

  test("identifying again as the same user with nothing new sends nothing", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.identify("u_1");
    ket.identify("u_1");
    ket.identify("u_1", { a: 1 });
    await ket.flush();
    expect(edge.kpk()[0].events.map((e) => e.event)).toEqual(["$identify", "$identify"]);
  });

  test("identify as another user without reset() still works, and warns in debug", async () => {
    const edge = mockEdge();
    const debug = vi.spyOn(console, "debug").mockImplementation(() => {});
    const ket = mk({ consent: "granted", debug: true });
    ket.identify("u_1");
    ket.identify("u_2");
    await ket.flush();
    expect(edge.kpk()[0].events.map((e) => e.app_user_id)).toEqual(["u_1", "u_2"]);
    expect(debug.mock.calls.some((c) => String(c[1]).includes("reset()"))).toBe(true);
  });

  test("reset() on logout: a new anonymous id and session, no app user, no super properties", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.register({ plan: "pro" });
    ket.group("company", "acme");
    ket.identify("u_1");
    ket.track("in");
    const [anon, ses] = [ket.anonymousId, ket.sessionId];
    ket.reset();
    expect(ket.appUserId).toBeNull();
    expect(ket.anonymousId).not.toBe(anon);
    expect(ket.sessionId).not.toBe(ses);
    ket.track("out");
    ket.identify("u_2");
    await ket.flush();
    const evs = edge.kpk()[0].events;
    const out = evs.find((e) => e.event === "out");
    expect(out).toMatchObject({ app_user_id: null, anonymous_id: ket.anonymousId });
    expect(out?.properties).not.toHaveProperty("plan");
    expect(out?.groups).toEqual([]);
    expect(evs.at(-1)).toMatchObject({
      event: "$identify",
      app_user_id: "u_2",
      anonymous_id: ket.anonymousId,
    });
    expect(evs.find((e) => e.event === "in")?.properties.plan).toBe("pro");
  });

  test("a reset survives a reload", async () => {
    const key = newKey();
    mockEdge();
    const a = mk({ consent: "granted" }, key);
    a.identify("u_1");
    a.reset();
    const anon = a.anonymousId;
    await a.shutdown();
    const b = mk({ consent: "granted" }, key);
    expect(b.appUserId).toBeNull();
    expect(b.anonymousId).toBe(anon);
  });

  test("alias carries the previous id, defaulting to the anonymous id", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.alias("u_9");
    await ket.flush();
    const e = edge.kpk()[0].events[0];
    expect(e).toMatchObject({ event: "$create_alias", app_user_id: "u_9" });
    expect(e.properties.$previous_id).toBe(ket.anonymousId);
  });

  test("alias is disabled in cookieless mode", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted", cookieless: true });
    ket.alias("u_9");
    ket.track("a");
    await ket.flush();
    expect(edge.kpk()[0].events.map((e) => e.event)).toEqual(["a"]);
  });

  test("register and unregister super properties; event properties win", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.register({ a: 1, b: 2 });
    ket.unregister("b");
    ket.track("e", { a: 9 });
    await ket.flush();
    const p = edge.kpk()[0].events[0].properties;
    expect(p.a).toBe(9);
    expect(p).not.toHaveProperty("b");
  });
});

describe("sessions", () => {
  test("rotates after the idle window and after 24 h, and persists across a reload", async () => {
    fake();
    const key = newKey();
    mockEdge();
    const a = mk({ consent: "granted", sessionIdleMinutes: 30 }, key);
    a.track("one");
    const s1 = a.sessionId;
    vi.setSystemTime(Date.now() + 29 * 60_000);
    a.track("two");
    expect(a.sessionId).toBe(s1);
    await a.shutdown();
    const b = mk({ consent: "granted", sessionIdleMinutes: 30 }, key);
    expect(b.sessionId).toBe(s1); // same tab (sessionStorage) within the window
    vi.setSystemTime(Date.now() + 31 * 60_000);
    b.track("three");
    const s2 = b.sessionId;
    expect(s2).not.toBe(s1);
    // Activity keeps a session alive, until 24 h after it started.
    for (let i = 0; i < 52; i++) {
      vi.setSystemTime(Date.now() + 29 * 60_000);
      b.track("tick");
    }
    expect(b.sessionId).not.toBe(s2);
  });

  test("the idle window is clamped to 5..240 minutes", async () => {
    fake();
    mockEdge();
    const ket = mk({ consent: "granted", sessionIdleMinutes: 1 });
    ket.track("a");
    const s = ket.sessionId;
    vi.setSystemTime(Date.now() + 4 * 60_000);
    ket.track("b");
    expect(ket.sessionId).toBe(s);
    vi.setSystemTime(Date.now() + 6 * 60_000);
    ket.track("c");
    expect(ket.sessionId).not.toBe(s);
  });

  test("the session id is a uuid on events and ses_ + base32 for display", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("a");
    await ket.flush();
    expect(edge.kpk()[0].events[0].session_id).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-7/);
    expect(ket.sessionId).toMatch(/^ses_[0-9a-z]{26}$/);
  });

  test("a session id is also written to a first-party cookie", () => {
    mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("a");
    expect(document.cookie).toMatch(/ket_ses_/);
  });
});

describe("user tokens (identity verification)", () => {
  test("the token rides in the IDENTITY section, one entry per identified user", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("anon");
    ket.identify("u_1", undefined, undefined, { userToken: "aaa.bbb.ccc" });
    ket.track("a");
    ket.track("b");
    await ket.flush();
    expect(edge.kpk()[0].identity).toEqual([{ app_user_id: "u_1", token: "aaa.bbb.ccc" }]);
  });

  test("reset() keeps the token for the old user's events that are still queued", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.identify("u_1", undefined, undefined, { userToken: "aaa.bbb.ccc" });
    ket.track("checkout");
    ket.reset();
    ket.track("after");
    await ket.flush();
    expect(edge.kpk()[0].identity).toEqual([{ app_user_id: "u_1", token: "aaa.bbb.ccc" }]);
    expect(ket.ai.headers()).not.toHaveProperty("ket-user-token");
  });

  test("a hanging getUserToken does not block sending", async () => {
    fake();
    const edge = mockEdge();
    const ket = mk({ consent: "granted", getUserToken: () => new Promise<string>(() => {}) });
    ket.identify("u_1");
    let over = false;
    const done = ket.flush().then(() => {
      over = true;
    });
    for (let i = 0; i < 40 && !over; i++) {
      await tick(3);
      await vi.advanceTimersByTimeAsync(1_000);
    }
    await done;
    expect(edge.batches()).toHaveLength(1);
    expect(edge.kpk()[0].identity).toEqual([]);
    vi.useRealTimers();
  });

  test("no token, no entry: the user's events stay unverified", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.identify("u_1");
    await ket.flush();
    expect(edge.kpk()[0].identity).toEqual([]);
  });

  test("a non-ASCII token is not sent", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.identify("u_1", undefined, undefined, { userToken: "tökén" });
    await ket.flush();
    expect(edge.kpk()[0].identity).toEqual([]);
  });

  test("getUserToken mints a token when none is set, and again before exp", async () => {
    fake();
    const now = Math.floor(Date.now() / 1000);
    const getUserToken = vi
      .fn<() => string>()
      .mockReturnValueOnce(jwt(now + 600))
      .mockReturnValue(jwt(now + 6000));
    const edge = mockEdge();
    const ket = mk({ consent: "granted", getUserToken });
    ket.identify("u_1");
    ket.track("a");
    await ket.flush();
    expect(getUserToken).toHaveBeenCalledTimes(1);
    expect(edge.kpk()[0].identity[0].token).toBe(jwt(now + 600));
    vi.setSystemTime(Date.now() + 560_000); // within 60 s of exp
    ket.track("b");
    await ket.flush();
    expect(getUserToken).toHaveBeenCalledTimes(2);
    expect(edge.kpk()[1].identity[0].token).toBe(jwt(now + 6000));
  });

  test("setUserToken and the JSON fallback (user_token)", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted", wire: "json" });
    ket.identify("u_1");
    ket.setUserToken("t.o.k");
    ket.track("a");
    await ket.flush();
    expect(JSON.parse(edge.batches()[0].body as string).user_token).toBe("t.o.k");
  });

  test("ai.headers carries the user, session, conversation and token", () => {
    mockEdge();
    const ket = mk({ consent: "granted" });
    // the recorded consent goes along for the AI proxy's ai_logging (06 §5.3.3 step 4)
    expect(Object.keys(ket.ai.headers())).toEqual(["ket-session-id", "ket-consent"]);
    ket.identify("u_1", undefined, undefined, { userToken: "t.o.k" });
    expect(ket.ai.headers({ conversationId: "c1" })).toEqual({
      "ket-user-id": "u_1",
      "ket-session-id": ket.sessionId,
      "ket-conversation-id": "c1",
      "ket-user-token": "t.o.k",
      "ket-consent": String(0x401f),
    });
  });
});

describe("client-side limits and hooks", () => {
  test("drops events with a bad name or oversized id; counts them in SDK_STATS", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("x".repeat(201));
    ket.track("");
    ket.track("é".repeat(101)); // 202 bytes
    ket.track("ok");
    await ket.flush();
    expect(edge.kpk()[0].events.map((e) => e.event)).toEqual(["ok"]);
    expect(edge.kpk()[0].sdk_stats).toMatchObject({ dropped: 3 });
  });

  test("names starting with $ are reserved", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("$pageview");
    ket.track("fine");
    await ket.flush();
    expect(edge.kpk()[0].events.map((e) => e.event)).toEqual(["fine"]);
  });

  test("long keys are dropped, long strings truncated to 64 KiB, extra properties dropped", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    const props: Record<string, unknown> = { ["k".repeat(201)]: 1, big: "a".repeat(100_000) };
    for (let i = 0; i < 600; i++) props[`p${i}`] = i;
    ket.track("e", props);
    await ket.flush();
    const p = edge.kpk()[0].events[0].properties;
    expect(Object.keys(p).some((k) => k.startsWith("kkkk"))).toBe(false);
    expect((p.big as string).length).toBe(64 * 1024);
    const own = Object.keys(p).filter((k) => !k.startsWith("$") && !k.startsWith("big"));
    expect(own.length).toBe(511); // 512 properties including `big`
  });

  test("an event over 256 KiB is dropped before it reaches the queue", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    const props: Record<string, string> = {};
    for (let i = 0; i < 5; i++) props[`s${i}`] = "z".repeat(60_000);
    ket.track("huge", props);
    ket.track("small");
    await ket.flush();
    expect(edge.kpk()[0].events.map((e) => e.event)).toEqual(["small"]);
  });

  test("values that cannot be encoded are dropped and counted as dropped_values", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    const cyc: Record<string, unknown> = {};
    cyc.self = cyc;
    ket.track("e", { cyc, ok: 1, big: 10n, fn: () => 1, nan: Number.NaN });
    await ket.flush();
    const p = edge.kpk()[0].events[0].properties;
    expect(p).toMatchObject({ ok: 1, big: 10, nan: null });
    expect(p).not.toHaveProperty("fn");
    expect(edge.kpk()[0].sdk_stats).toMatchObject({ dropped_values: 1 });
  });

  test("beforeSend redacts or drops; it runs last", async () => {
    const edge = mockEdge();
    const ket = mk({
      consent: "granted",
      beforeSend: (e) => {
        if (e.event === "secret") return null;
        return { ...e, properties: { ...e.properties, email: "[redacted]" } };
      },
    });
    ket.track("secret");
    ket.track("keep", { email: "a@b.c" });
    await ket.flush();
    const evs = edge.kpk()[0].events;
    expect(evs.map((e) => e.event)).toEqual(["keep"]);
    expect(evs[0].properties.email).toBe("[redacted]");
  });

  test("a throwing beforeSend keeps the event", async () => {
    const edge = mockEdge();
    const ket = mk({
      consent: "granted",
      beforeSend: () => {
        throw new Error("boom");
      },
    });
    ket.track("a");
    await ket.flush();
    expect(edge.kpk()[0].events).toHaveLength(1);
  });

  test("init validates its arguments, and repeat inits share one instance", () => {
    mockEdge();
    expect(() => mk({ host: "" })).toThrow(/host/);
    expect(() => mk({}, "nope" as never)).toThrow(/ket_pk_/);
    const key = newKey();
    expect(mk({}, key)).toBe(mk({}, key));
  });

  test("track options: explicit uuid, ts, set and setOnce", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    const uuid = "019aa0f1-2c3d-7a11-9b22-334455667788";
    ket.track("e", {}, { uuid, ts: 1795168800000, set: { a: 1 }, setOnce: { b: 2 } });
    await ket.flush();
    const [d] = edge.kpk();
    expect(d.events[0]).toMatchObject({
      uuid,
      ts: 1795168800000,
      set: { a: 1 },
      set_once: { b: 2 },
    });
    expect(frameOf(edge.batches()[0]).events).toHaveLength(1);
  });

  test("plugins can capture built-in events, and run hide callbacks before the flush", async () => {
    const edge = mockEdge();
    const order: string[] = [];
    const ket = mk({
      consent: "granted",
      autocapture: false,
      plugins: [
        (api) => {
          expect(api.autocapture.clicks).toBe(false);
          api.onHide(() => {
            order.push("hide");
            api.capture("$pageleave", { $prev_pageview_duration_ms: 5 });
          });
          return () => order.push("teardown");
        },
      ],
    });
    window.dispatchEvent(new Event("pagehide"));
    await vi.waitFor(() => expect(edge.batches()).toHaveLength(1));
    expect(edge.kpk()[0].events[0]).toMatchObject({ event: "$pageleave" });
    await ket.shutdown();
    expect(order).toEqual(["hide", "teardown"]);
  });
});
