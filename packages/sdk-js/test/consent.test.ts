import { describe, expect, test, vi } from "vitest";
import { fake, mk, mockEdge, newKey, tick } from "./helpers.ts";

const ALL = 0x401f;
const keys = () => Object.keys(localStorage).filter((k) => k.startsWith("ket"));

describe("consent states", () => {
  test("auto without a decision records no state (0) and sends", async () => {
    const edge = mockEdge();
    const ket = mk();
    ket.track("a");
    await ket.flush();
    expect(edge.kpk()[0].events[0].consent).toBe(0);
  });

  test("granted by the app writes PRESENT and every purpose", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("a");
    await ket.flush();
    expect(edge.kpk()[0].events[0].consent).toBe(ALL);
  });

  test("Global Privacy Control clears the marketing bit unless respectGpc is off", async () => {
    Object.defineProperty(navigator, "globalPrivacyControl", { value: true, configurable: true });
    const edge = mockEdge();
    const a = mk({ consent: "granted" });
    a.track("a");
    await a.flush();
    expect(edge.kpk()[0].events[0].consent).toBe(ALL & ~0x2);
    const b = mk({ consent: "granted", respectGpc: false });
    b.track("b");
    await b.flush();
    expect(edge.kpk()[1].events[0].consent).toBe(ALL);
    delete (navigator as { globalPrivacyControl?: unknown }).globalPrivacyControl;
  });

  test("denied: nothing is captured or sent; the queue stays empty", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "denied" });
    ket.track("a");
    await ket.flush();
    expect(ket.hasOptedOut()).toBe(true);
    expect(edge.batches()).toHaveLength(0);
  });
});

describe("pending: memory only until optIn", () => {
  test("sends nothing, stores nothing, then flushes on optIn with the new consent bits", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "pending" });
    ket.track("a");
    ket.track("b");
    await ket.flush();
    expect(edge.batches()).toHaveLength(0);
    // Nothing identifying was persisted before the decision.
    for (const k of keys()) expect(localStorage.getItem(k)).not.toMatch(/anon_/);
    expect(await indexedDB.databases()).toEqual([]);

    ket.optIn();
    await ket.flush();
    const [d] = edge.kpk();
    expect(d.events.map((e) => e.event)).toEqual(["a", "b", "$opt_in"]);
    expect(d.events.every((e) => e.consent === ALL)).toBe(true);
    expect(ket.hasOptedOut()).toBe(false);
  });

  test("optOut discards what was held", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "pending" });
    ket.track("a");
    ket.optOut();
    ket.optIn();
    await ket.flush();
    expect(edge.kpk()[0].events.map((e) => e.event)).toEqual(["$opt_in"]);
  });

  test("holds at most 100 events, for 30 s", async () => {
    fake();
    const edge = mockEdge();
    const ket = mk({ consent: "pending" });
    for (let i = 0; i < 130; i++) ket.track("n", { i });
    vi.setSystemTime(Date.now() + 31_000);
    ket.track("late");
    ket.optIn();
    await ket.flush();
    await tick();
    const names = edge.kpk().flatMap((d) => d.events.map((e) => e.event));
    // The 100 retained events are older than 30 s at the decision and are discarded.
    expect(names).toEqual(["late", "$opt_in"]);
  });

  test("a hundred held events are kept when the decision is quick", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "pending", flushAt: 1000 });
    for (let i = 0; i < 130; i++) ket.track("n", { i });
    ket.optIn();
    await ket.flush();
    const evs = edge.kpk().flatMap((d) => d.events);
    expect(evs.filter((e) => e.event === "n")).toHaveLength(100);
    expect(evs.find((e) => e.event === "n")?.properties.i).toBe(30);
  });
});

describe("optOut / optIn", () => {
  test("optOut drops the queue and persists the flag across loads", async () => {
    const key = newKey();
    let down = true;
    const edge = mockEdge((r) => (down && r.path === "/i/v1/batch" ? "network" : undefined));
    const a = mk({ consent: "granted" }, key);
    a.track("queued");
    await a.flush(); // frozen, persisted, undelivered
    a.track("unfrozen");
    a.optOut();
    expect(a.hasOptedOut()).toBe(true);
    a.track("ignored");
    await a.shutdown();
    down = false;
    const sent = edge.batches().length;

    const b = mk({ consent: "granted" }, key); // the stored decision beats the option
    expect(b.hasOptedOut()).toBe(true);
    b.track("still ignored");
    await b.flush();
    expect(edge.batches().length).toBe(sent);
    // The anonymous id is gone from storage: only the decision remains.
    expect(
      JSON.parse(localStorage.getItem(keys().find((k) => k.endsWith(":s")) as string) as string),
    ).toEqual({ dec: "denied" });

    b.optIn();
    b.track("back");
    await b.flush();
    const names = edge
      .kpk()
      .slice(sent)
      .flatMap((d) => d.events.map((e) => e.event));
    expect(names).toEqual(expect.arrayContaining(["$opt_in", "back"]));
    expect(names).not.toContain("queued");
  });
});

describe("cookieless", () => {
  test("stores nothing, sets bit 15, and identify is disabled", async () => {
    const edge = mockEdge();
    const ket = mk({ cookieless: true, consent: "granted" });
    ket.identify("u1");
    ket.track("a");
    ket.page();
    await ket.flush();
    expect(ket.appUserId).toBeNull();
    expect(keys()).toEqual([]);
    expect(Object.keys(sessionStorage)).toEqual([]);
    expect(document.cookie).toBe("");
    expect(await indexedDB.databases()).toEqual([]);
    const d = edge.kpk()[0];
    expect(d.events.map((e) => e.event)).toEqual(["a", "$pageview"]);
    expect(d.events.every((e) => (e.consent & 0x8000) === 0x8000)).toBe(true);
    expect(d.events[0].app_user_id).toBeNull();
    expect(d.events[0].anonymous_id).toBe(ket.anonymousId);
  });
});
