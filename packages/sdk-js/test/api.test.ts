// The §14.2/§14.3 API surface beyond track/identify, and the transport fixes of the SDK review.
import { describe, expect, test, vi } from "vitest";
import { type Frame, openIdb } from "../src/store.ts";
import { frameOf, mk, mockEdge, newKey, type Req, stubLocks } from "./helpers.ts";

const BATCH = "/i/v1/batch";
const events = (edge: ReturnType<typeof mockEdge>) => edge.kpk().flatMap((d) => d.events);

describe("user and super properties, groups", () => {
  test("setOnce, unset, registerOnce, superProperties, groups and resetGroups", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.setOnce({ first_seen: "2026-01-01" });
    ket.unset(["old"]);
    ket.register({ plan: "pro" });
    ket.registerOnce({ plan: "free", theme: "dark" });
    expect(ket.superProperties).toEqual({ plan: "pro", theme: "dark" });
    ket.group("company", "acme");
    ket.group("team", "t1");
    expect(ket.groups).toEqual({ company: "acme", team: "t1" });
    ket.resetGroups("team");
    expect(ket.groups).toEqual({ company: "acme" });
    ket.track("e");
    ket.resetGroups();
    ket.track("f");
    await ket.flush();
    const evs = events(edge);
    expect(evs[0]).toMatchObject({ event: "$set", set_once: { first_seen: "2026-01-01" } });
    expect(evs[1]).toMatchObject({ event: "$set", unset: ["old"] });
    const e = evs.find((x) => x.event === "e");
    expect(e?.properties).toMatchObject({ plan: "pro", theme: "dark" });
    expect(e?.groups).toEqual([["company", "acme"]]);
    expect(evs.find((x) => x.event === "f")?.groups).toEqual([]);
  });
});

describe("consent helpers", () => {
  test("consent, hasOptedIn and hasOptedOut follow the decision", () => {
    mockEdge();
    const ket = mk({ consent: "pending" });
    expect([ket.consent.get().analytics, ket.hasOptedIn(), ket.hasOptedOut()]).toEqual([
      "pending",
      false,
      false,
    ]);
    ket.optIn();
    expect([ket.consent.get().analytics, ket.hasOptedIn(), ket.hasOptedOut()]).toEqual([
      "granted",
      true,
      false,
    ]);
    ket.optOut();
    expect([ket.consent.get().analytics, ket.hasOptedIn(), ket.hasOptedOut()]).toEqual([
      "denied",
      false,
      true,
    ]);
  });

  test("a denied page load does not create the IndexedDB queue", async () => {
    mockEdge();
    const key = newKey();
    localStorage.clear();
    const a = mk({ consent: "denied" }, key);
    a.track("x");
    await a.flush();
    await new Promise((r) => setTimeout(r, 20));
    expect((await indexedDB.databases()).map((d) => d.name)).toEqual([]);
  });

  test("a denied page load clears a queue an earlier load left", async () => {
    mockEdge();
    const key = newKey();
    const host = "https://ket.test";
    const { hash } = await import("../src/util.ts");
    const name = `ket-${hash(`${key}@${host}`)}`;
    const s = await openIdb(name);
    await s.put({ event: "old", ts: 1, anonymous_id: "a" });
    mk({ consent: "denied" }, key);
    await vi.waitFor(async () => expect(await s.count()).toBe(0));
  });
});

describe("flags while opted out (05 §7.1)", () => {
  test("they keep evaluating, log no exposure and keep no cache; the first read after optIn is exposed", async () => {
    const edge = mockEdge((r) =>
      r.path === "/f/v1/evaluate"
        ? {
            body: {
              version: 1,
              flags: { f: { value: true, variant: "on", reason: "SPLIT", id: "flg_1" } },
            },
          }
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    ket.optOut();
    await ket.flags.ready();
    expect(ket.flags.isEnabled("f")).toBe(true);
    expect(Object.keys(localStorage).some((k) => k.endsWith(":flags"))).toBe(false);
    ket.optIn();
    expect(ket.flags.isEnabled("f")).toBe(true);
    await ket.flush();
    const exp = events(edge).filter((e) => e.event === "$flag_exposure");
    expect(exp).toHaveLength(1);
    expect(exp[0].properties).toMatchObject({ $flag: "f", $flag_id: "flg_1", $variant: "on" });
  });

  test("flags.disableWhenOptedOut: no flag requests while opted out, defaults with DISABLED", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "denied", flags: { disableWhenOptedOut: true } });
    await ket.flags.ready();
    expect(ket.flags.getDetails("f", "d")).toEqual({ key: "f", value: "d", reason: "DISABLED" });
    await new Promise((r) => setTimeout(r, 10));
    expect(edge.reqs.filter((r) => r.path.startsWith("/f/v1/"))).toEqual([]);
    ket.optIn();
    await vi.waitFor(() => expect(edge.reqs.some((r) => r.path.startsWith("/f/v1/"))).toBe(true));
  });
});

describe("sampling, bot signals, helpers", () => {
  test("sampleRate drops whole sessions but never identity events", async () => {
    const edge = mockEdge();
    const out = mk({ consent: "granted", sampleRate: 0 });
    out.track("dropped");
    out.identify("u_1");
    const all = mk({ consent: "granted", sampleRate: 1 });
    all.track("kept");
    const half = mk({ consent: "granted", sampleRate: 0.999999 });
    half.track("maybe");
    await out.flush();
    await all.flush();
    await half.flush();
    const evs = events(edge);
    expect(evs.map((e) => e.event)).not.toContain("dropped");
    expect(evs.map((e) => e.event)).toEqual(expect.arrayContaining(["$identify", "kept"]));
    expect(evs.find((e) => e.event === "kept")?.properties.$sample_rate).toBeUndefined();
    expect(evs.find((e) => e.event === "$identify")?.properties.$sample_rate).toBeUndefined();
    const maybe = evs.find((e) => e.event === "maybe");
    if (maybe) expect(maybe.properties.$sample_rate).toBe(0.999999);
  });

  test("$webdriver and $headless go in the context only when set", async () => {
    Object.defineProperty(navigator, "webdriver", { value: true, configurable: true });
    const ua = vi
      .spyOn(navigator, "userAgent", "get")
      .mockReturnValue("Mozilla/5.0 HeadlessChrome/140");
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("x");
    await ket.flush();
    expect(events(edge)[0].properties).toMatchObject({ $webdriver: true, $headless: true });
    ua.mockRestore();
    delete (navigator as { webdriver?: unknown }).webdriver;
  });

  test("sessionHeaders and ai.trackInteraction", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    expect(ket.sessionHeaders()).toEqual({ "x-ket-session": ket.sessionId });
    ket.ai.trackInteraction({
      conversationId: "cnv_1",
      messageId: "msg_1",
      type: "thumbs_down",
      comment: "wrong",
    });
    ket.ai.trackInteraction({ conversationId: "cnv_1", type: "dwell", dwellMs: 1200 });
    ket.ai.trackInteraction({ conversationId: "cnv_1", type: "copy", charsCopied: 40 });
    await ket.flush();
    expect(events(edge).map((e) => e.properties)).toEqual([
      expect.objectContaining({
        $ai_conversation_id: "cnv_1",
        $ai_message_id: "msg_1",
        signal: "thumbs",
        value: "down",
        comment: "wrong",
      }),
      expect.objectContaining({ signal: "dwell", ms: 1200 }),
      expect.objectContaining({ signal: "copy", chars: 40 }),
    ]);
  });
});

describe("sessions across tabs", () => {
  test("a newer session another tab wrote to the cookie is adopted", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("a");
    const mine = ket.sessionId;
    const cookie = document.cookie.split("; ").find((c) => c.startsWith("ket_ses_")) as string;
    const [name] = cookie.split("=");
    const other = "0193f1c2-0000-7000-8000-00000000abcd";
    const now = Date.now() + 5;
    // biome-ignore lint/suspicious/noDocumentCookie: another tab's session
    document.cookie = `${name}=${other}.${now - 1000}.${now}; path=/`;
    ket.track("b");
    await ket.flush();
    const evs = events(edge);
    expect(evs[0].session_id).not.toBe(other);
    expect(evs[1].session_id).toBe(other);
    expect(ket.sessionId).not.toBe(mine);
  });
});

describe("tokens and the JSON forms", () => {
  test("persisted frames carry no token; the token is added when the frame is sent", async () => {
    stubLocks();
    const key = newKey();
    const edge = mockEdge((r) => (r.path === BATCH ? "network" : undefined));
    const ket = mk({ consent: "granted" }, key);
    ket.identify("u_1", undefined, undefined, { userToken: "sec.ret.tok" });
    ket.track("x");
    await ket.flush();
    const { hash } = await import("../src/util.ts");
    const s = await openIdb(`ket-${hash(`${key}@https://ket.test`)}`);
    const frames: Frame[] = await s.frames();
    expect(frames).toHaveLength(1);
    expect(new TextDecoder().decode(frames[0].bytes)).not.toContain("sec.ret.tok");
    expect(JSON.stringify(frames[0].events)).not.toContain("sec.ret.tok");
    // The sent body did carry it (the request failed, but it went out signed).
    expect(frameOf(edge.batches()[0]).identity).toEqual([
      { app_user_id: "u_1", token: "sec.ret.tok" },
    ]);
  });

  test("JSON: a batch of two identified users goes as two requests, one user_token each", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted", wire: "json" });
    ket.identify("u_1", undefined, undefined, { userToken: "t.one.1" });
    ket.track("a");
    ket.reset();
    ket.identify("u_2", undefined, undefined, { userToken: "t.two.2" });
    ket.track("b");
    await ket.flush();
    const bodies = edge.batches().map((r) => JSON.parse(r.body as string));
    expect(
      bodies.map((b) => [b.user_token, b.events.map((e: { event: string }) => e.event)]),
    ).toEqual([
      ["t.one.1", ["$identify", "a"]],
      ["t.two.2", ["$identify", "b"]],
    ]);
    // Split frames keep explicit uuids, so a retry dedups.
    expect(bodies.every((b) => b.events.every((e: { uuid?: string }) => e.uuid))).toBe(true);
  });

  test("the unload beacon is the JSON form as text/plain", async () => {
    const beacon = vi.fn((_u: string, _b: Blob) => true);
    Object.defineProperty(navigator, "sendBeacon", { value: beacon, configurable: true });
    mockEdge((r) => (r.path === BATCH ? "network" : undefined));
    const ket = mk({ consent: "granted" });
    ket.track("a");
    window.dispatchEvent(new Event("pagehide"));
    await vi.waitFor(() => expect(beacon).toHaveBeenCalled());
    const blob = beacon.mock.calls[0][1];
    expect(blob.type).toBe("text/plain");
    const j = JSON.parse(await blob.text());
    expect(j.events.map((e: { event: string }) => e.event)).toEqual(["a"]);
    delete (navigator as { sendBeacon?: unknown }).sendBeacon;
  });

  test("capabilities max_events caps the batch size", async () => {
    const edge = mockEdge((r: Req) =>
      r.path === "/i/v1/capabilities"
        ? { body: { kpk_versions: [1], codecs: ["none", "deflate-raw"], max_events: 2 } }
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    await vi.waitFor(() =>
      expect(edge.reqs.some((r) => r.path === "/i/v1/capabilities")).toBe(true),
    );
    await new Promise((r) => setTimeout(r, 10));
    for (let i = 0; i < 5; i++) ket.track("e", { i });
    await ket.flush();
    expect(edge.kpk().map((d) => d.events.length)).toEqual([2, 2, 1]);
  });
});
