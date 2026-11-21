import { describe, expect, test, vi } from "vitest";
import { type Frame, MemStore, openIdb } from "../src/store.ts";
import { deriveUuid } from "../src/util.ts";
import {
  adv,
  fake,
  frameOf,
  mk,
  mockEdge,
  newKey,
  type Req,
  setOnline,
  stubLocks,
} from "./helpers.ts";

const WIRE_PROBLEM = {
  status: 400,
  body: { type: "unsupported_wire_version", code: "unsupported_wire_version" },
};
const isKpk = (r: Req) => r.headers["content-type"] === "application/vnd.ket.kpk";
const BATCH = "/i/v1/batch";
const many = (ket: ReturnType<typeof mk>, n: number) => {
  for (let i = 0; i < n; i++)
    ket.track("bulk", { i, text: `lorem ipsum ${i % 5} `.repeat(20), k: `v${i}` });
};
const fr = (id: string, n = 1): Frame => ({
  id,
  created: 1,
  events: Array.from({ length: n }, () => ({ event: "e", ts: 1, anonymous_id: "a" })),
  bytes: new Uint8Array(40),
  codec: 0,
  identity: [],
  stats: null,
});
const ev = (ts: number) => ({ event: "e", ts, anonymous_id: "a" });

describe("persistence and atomic freeze", () => {
  test("a frozen batch survives a reload and is resent with the same batch_id and RETRY", async () => {
    stubLocks();
    const key = newKey();
    let down = true;
    const edge = mockEdge((r) => (down && r.path === BATCH ? "network" : undefined));
    const a = mk({ consent: "granted" }, key);
    a.track("kept", { n: 1 });
    a.track("kept", { n: 2 });
    await a.flush();
    const first = edge.batches()[0];
    expect(first).toBeTruthy();
    await a.shutdown();

    down = false;
    const b = mk({ consent: "granted" }, key);
    await b.flush();
    const sent = edge.batches().at(-1) as Req;
    const [x, y] = [frameOf(first), frameOf(sent)];
    expect(y.batch_id).toBe(x.batch_id);
    expect(y.retry).toBe(true);
    expect(y.events.map((e) => e.properties.n)).toEqual([1, 2]);
    // Acknowledged: another load has nothing to send.
    const n = edge.batches().length;
    await b.shutdown();
    const c = mk({ consent: "granted" }, key);
    await c.flush();
    expect(edge.batches().length).toBe(n);
  });

  test("unfrozen events persist in IndexedDB across a reopen", async () => {
    const a = await openIdb("db1");
    await a.put(ev(1));
    await a.put(ev(2));
    const b = await openIdb("db1");
    expect((await b.pending(10)).events.map((e) => e.ts)).toEqual([1, 2]);
  });

  test("freeze is atomic: an event is in the queue or in the frame, never both or neither", async () => {
    const a = await openIdb("db2");
    const b = await openIdb("db2");
    for (let ts = 1; ts <= 3; ts++) await a.put(ev(ts));
    const { keys } = await a.pending(10);
    const results = await Promise.all([a.freeze(keys, fr("f1", 3)), b.freeze(keys, fr("f2", 3))]);
    expect(results.filter(Boolean)).toHaveLength(1);
    expect(await a.count()).toBe(0);
    expect(await a.frames()).toHaveLength(1);
    // A freeze that names a missing event changes nothing.
    await a.put(ev(9));
    const k2 = (await a.pending(10)).keys;
    expect(await a.freeze([...k2, 9999], fr("f3"))).toBe(false);
    expect(await a.count()).toBe(1);
    expect(await a.frames()).toHaveLength(1);
  });

  test("the persisted cap drops the oldest events and reports them", async () => {
    for (const s of [
      new MemStore({ events: 3, bytes: 1e9 }),
      await openIdb("db3", { events: 3, bytes: 1e9 }),
    ]) {
      let dropped = 0;
      for (let ts = 1; ts <= 5; ts++) dropped += await s.put(ev(ts));
      expect(dropped).toBe(2);
      expect((await s.pending(10)).events.map((e) => e.ts)).toEqual([3, 4, 5]);
    }
  });

  test("replace swaps a frame for its halves in one step", async () => {
    const s = await openIdb("db4");
    await s.put(ev(1));
    await s.freeze((await s.pending(1)).keys, fr("old", 2));
    await s.replace("old", [fr("a"), fr("b")]);
    expect((await s.frames()).map((f) => f.id).sort()).toEqual(["a", "b"]);
  });
});

describe("fallback queues keep explicit uuids", () => {
  for (const persistence of ["localStorage", "memory"] as const) {
    test(persistence, async () => {
      stubLocks();
      const edge = mockEdge();
      const ket = mk({ consent: "granted", persistence });
      ket.track("x");
      await ket.flush();
      const d = edge.kpk()[0];
      expect(d.events[0].uuid).not.toBe(deriveUuid(d.events[0].ts, d.batch_id, 0));
      expect(d.events[0].uuid).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-7/);
    });
  }

  test("a localStorage queue survives a reload, frame bytes included", async () => {
    const key = newKey();
    let down = true;
    const edge = mockEdge((r) => (down && r.path === BATCH ? "network" : undefined));
    const a = mk({ consent: "granted", persistence: "localStorage" }, key);
    a.track("kept");
    await a.flush();
    await a.shutdown();
    down = false;
    const b = mk({ consent: "granted", persistence: "localStorage" }, key);
    await b.flush();
    const [x, y] = [edge.batches()[0], edge.batches().at(-1) as Req];
    expect(frameOf(y).batch_id).toBe(frameOf(x).batch_id);
    expect(frameOf(y).events[0].event).toBe("kept");
  });

  test("IndexedDB without Web Locks also sets explicit uuids", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("x");
    await ket.flush();
    const d = edge.kpk()[0];
    expect(d.events[0].uuid).not.toBe(deriveUuid(d.events[0].ts, d.batch_id, 0));
  });
});

describe("triggers", () => {
  test("flushAt events trigger a send without flush()", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted", flushAt: 3 });
    ket.track("a");
    ket.track("a");
    await ket.flush();
    expect(edge.batches()).toHaveLength(1);
    ket.track("b");
    ket.track("b");
    ket.track("b");
    await vi.waitFor(() => expect(edge.batches()).toHaveLength(2));
  });

  test("the interval timer sends, and does nothing while offline", async () => {
    fake();
    const edge = mockEdge();
    setOnline(false);
    const ket = mk({ consent: "granted", flushIntervalMs: 10_000 });
    ket.track("a");
    await vi.advanceTimersByTimeAsync(10_000);
    expect(edge.batches()).toHaveLength(0);
    setOnline(true);
    window.dispatchEvent(new Event("online"));
    await adv(10);
    expect(edge.batches()).toHaveLength(1); // coming back online sends what the timer skipped
  });

  test("a single sender: without the Web Locks lock nothing is sent", async () => {
    const locks = stubLocks();
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("a");
    locks.deny = true;
    await ket.flush();
    expect(edge.batches()).toHaveLength(0);
    locks.deny = false;
    await ket.flush();
    expect(edge.batches()).toHaveLength(1);
  });

  test("page hide flushes with keepalive", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("a");
    window.dispatchEvent(new Event("pagehide"));
    await vi.waitFor(() => expect(edge.batches()).toHaveLength(1));
    expect(edge.batches()[0].keepalive).toBe(true);
    await vi.waitFor(() => expect(edge.batches()).toHaveLength(1));
    ket.track("b");
    await ket.flush();
    expect(edge.batches()[1].keepalive).toBe(false);
  });

  test("a failed unload send goes out as a beacon and the frame stays persisted", async () => {
    const beacon = vi.fn(() => true);
    Object.defineProperty(navigator, "sendBeacon", { value: beacon, configurable: true });
    mockEdge((r) => (r.path === BATCH ? "network" : undefined));
    const ket = mk({ consent: "granted" });
    ket.track("a");
    window.dispatchEvent(new Event("pagehide"));
    await vi.waitFor(() => expect(beacon).toHaveBeenCalled());
    expect((beacon.mock.calls[0] as unknown as [string])[0]).toMatch(/\/i\/v1\/batch\?k=ket_pk_/);
    delete (navigator as { sendBeacon?: unknown }).sendBeacon;
  });
});

describe("retry and backoff", () => {
  test("full-jitter exponential backoff, base 1 s, cap 5 min", async () => {
    fake();
    vi.spyOn(Math, "random").mockReturnValue(1);
    const times: number[] = [];
    const edge = mockEdge((r) => {
      if (r.path !== BATCH) return undefined;
      times.push(Date.now());
      return times.length <= 12 ? { status: 503 } : undefined;
    });
    const ket = mk({ consent: "granted" });
    ket.track("a");
    await ket.flush();
    const gaps = [
      1000, 2000, 4000, 8000, 16000, 32000, 64000, 128000, 256000, 300000, 300000, 300000,
    ];
    for (const [i, g] of gaps.entries()) {
      await adv(g - 1);
      expect(times).toHaveLength(i + 1);
      await adv(1);
      expect(times).toHaveLength(i + 2);
    }
    // Same batch, byte-identical body; only sent_at and the RETRY flag differ.
    const [first, ...rest] = edge.batches().map((r) => r.body as Uint8Array);
    expect(first[5] & 4).toBe(0);
    for (const b of rest) {
      expect(b[5] & 4).toBe(4);
      expect(Buffer.from(b.subarray(6, 24)).equals(Buffer.from(first.subarray(6, 24)))).toBe(true);
      expect(Buffer.from(b.subarray(32)).equals(Buffer.from(first.subarray(32)))).toBe(true);
    }
  });

  test("jitter spreads the delay below the cap", async () => {
    fake();
    vi.spyOn(Math, "random").mockReturnValue(0.5);
    const times: number[] = [];
    mockEdge((r) => {
      if (r.path !== BATCH) return undefined;
      times.push(Date.now());
      return times.length < 3 ? { status: 500 } : undefined;
    });
    const ket = mk({ consent: "granted" });
    ket.track("a");
    await ket.flush();
    await adv(500);
    await adv(1000);
    expect(times.slice(1).map((t, i) => t - times[i])).toEqual([500, 1000]);
  });

  test("Retry-After is honored", async () => {
    fake();
    vi.spyOn(Math, "random").mockReturnValue(0);
    const times: number[] = [];
    mockEdge((r) => {
      if (r.path !== BATCH) return undefined;
      times.push(Date.now());
      return times.length === 1 ? { status: 429, headers: { "retry-after": "30" } } : undefined;
    });
    const ket = mk({ consent: "granted" });
    ket.track("a");
    await ket.flush();
    await adv(29_999);
    expect(times).toHaveLength(1);
    await adv(1);
    expect(times).toHaveLength(2);
  });

  for (const status of [404, 405, 408, 421, 429, 500, 502, 503]) {
    test(`${status} retries`, async () => {
      fake();
      vi.spyOn(Math, "random").mockReturnValue(1);
      let n = 0;
      const edge = mockEdge((r) => (r.path === BATCH && ++n === 1 ? { status } : undefined));
      const ket = mk({ consent: "granted" });
      ket.track("a");
      await ket.flush();
      await adv(1000);
      expect(edge.batches()).toHaveLength(2);
    });
  }

  test("a network error retries", async () => {
    fake();
    vi.spyOn(Math, "random").mockReturnValue(1);
    let n = 0;
    const edge = mockEdge((r) => (r.path === BATCH && ++n === 1 ? "network" : undefined));
    const ket = mk({ consent: "granted" });
    ket.track("a");
    await ket.flush();
    await adv(1000);
    expect(edge.batches()).toHaveLength(2);
  });

  test("a failing batch blocks the ones behind it, and is dropped after 7 days", async () => {
    fake();
    vi.spyOn(Math, "random").mockReturnValue(1);
    const edge = mockEdge((r) => (r.path === BATCH ? { status: 503 } : undefined));
    const ket = mk({ consent: "granted" });
    ket.track("first");
    await ket.flush();
    ket.track("second");
    await ket.flush();
    await adv(10_000);
    // Only the first batch is ever on the wire: head-of-line order, one in flight.
    expect(new Set(edge.batches().map((r) => frameOf(r).events[0].event))).toEqual(
      new Set(["first"]),
    );
    vi.setSystemTime(Date.now() + 8 * 86_400_000);
    await adv(300_000);
    // The first batch is dropped and counted; the second goes out carrying dropped=1.
    const seconds = edge.batches().filter((r) => frameOf(r).events[0].event === "second");
    expect(seconds.length).toBeGreaterThan(0);
    expect(frameOf(seconds[0]).sdk_stats).toMatchObject({ dropped: 1 });
  });

  test("401 and 403 pause sending for one hour", async () => {
    fake();
    for (const status of [401, 403]) {
      let n = 0;
      const edge = mockEdge((r) => (r.path === BATCH && ++n === 1 ? { status } : undefined));
      const ket = mk({ consent: "granted" });
      ket.track("a");
      await ket.flush();
      expect(edge.batches()).toHaveLength(1);
      ket.track("b");
      await ket.flush();
      await adv(3_599_000);
      expect(edge.batches()).toHaveLength(1);
      await adv(1_000);
      // The held batch goes first; the one behind it follows in the same drain.
      expect(edge.batches().length).toBeGreaterThanOrEqual(2);
      expect(frameOf(edge.batches()[1]).events[0].event).toBe("a");
      await ket.shutdown();
    }
  });
});

describe("response handling", () => {
  test("413 splits a batch in two: new batch ids, explicit uuids from the original derivation", async () => {
    stubLocks();
    const edge = mockEdge((r) =>
      r.path === BATCH && frameOf(r).events.length > 2 ? { status: 413 } : undefined,
    );
    const ket = mk({ consent: "granted" });
    for (let i = 0; i < 4; i++) ket.track("e", { i }, { ts: 1795168800000 + i });
    await ket.flush();
    const [orig, a, b] = edge.kpk();
    expect(orig.events).toHaveLength(4);
    expect([a.events.length, b.events.length]).toEqual([2, 2]);
    expect(new Set([orig.batch_id, a.batch_id, b.batch_id]).size).toBe(3);
    expect([...a.events, ...b.events].map((e) => e.uuid)).toEqual(orig.events.map((e) => e.uuid));
    expect([...a.events, ...b.events].map((e) => e.properties.i)).toEqual([0, 1, 2, 3]);
  });

  test("413 on a single event drops it and counts it", async () => {
    stubLocks();
    let n = 0;
    const edge = mockEdge((r) => (r.path === BATCH && ++n === 1 ? { status: 413 } : undefined));
    const ket = mk({ consent: "granted" });
    ket.track("a");
    await ket.flush();
    expect(edge.batches()).toHaveLength(1);
    ket.track("b");
    await ket.flush();
    expect(frameOf(edge.batches()[1]).sdk_stats).toMatchObject({ dropped: 1 });
  });

  test("415 re-encodes with codec 0, same batch_id, explicit uuids", async () => {
    stubLocks();
    let n = 0;
    const edge = mockEdge((r) => (r.path === BATCH && ++n === 1 ? { status: 415 } : undefined));
    const ket = mk({ consent: "granted", flushAt: 1000 });
    many(ket, 60);
    await ket.flush();
    const [x, y] = edge.batches().map((r) => r.body as Uint8Array);
    expect([x[4], y[4]]).toEqual([1, 0]);
    const [dx, dy] = edge.kpk();
    expect(dy.batch_id).toBe(dx.batch_id);
    expect(dy.events.map((e) => e.uuid)).toEqual(dx.events.map((e) => e.uuid));
    expect(dy.events.map((e) => e.properties.i)).toEqual(dx.events.map((e) => e.properties.i));
  });

  test("400 unsupported_wire_version switches to JSON, keeping batch_id and uuids", async () => {
    stubLocks();
    const edge = mockEdge((r) => (r.path === BATCH && isKpk(r) ? WIRE_PROBLEM : undefined));
    const ket = mk({ consent: "granted" });
    ket.track("a", { v: 1 });
    ket.track("a", { v: 2 });
    await ket.flush();
    const [k, j] = edge.batches();
    expect(isKpk(k)).toBe(true);
    const orig = frameOf(k);
    const json = JSON.parse(j.body as string);
    expect(json.batch_id).toBe(orig.batch_id);
    expect(json.events.map((e: { uuid: string }) => e.uuid)).toEqual(
      orig.events.map((e) => e.uuid),
    );
    // Stays on JSON until the next capabilities refresh.
    ket.track("b");
    await ket.flush();
    expect(edge.batches().at(-1)?.headers["content-type"]).toBe("application/json");
  });

  test("other 400s drop the batch; the count rides in the next frame, repeated unchanged by its retries", async () => {
    fake();
    vi.spyOn(Math, "random").mockReturnValue(1);
    let n = 0;
    const edge = mockEdge((r) => {
      if (r.path !== BATCH) return undefined;
      n++;
      if (n === 1) return { status: 400, body: { code: "invalid_frame" } };
      if (n === 2) return { status: 503 };
      return undefined;
    });
    const ket = mk({ consent: "granted" });
    ket.track("a");
    ket.track("a");
    await ket.flush();
    ket.track("b");
    await ket.flush();
    await adv(1000);
    ket.track("c");
    await ket.flush();
    const d = edge.kpk();
    expect(d).toHaveLength(4);
    expect(d[1].sdk_stats).toMatchObject({ dropped: 2 });
    expect(d[2].sdk_stats).toEqual(d[1].sdk_stats);
    expect(d[1].batch_id).toBe(d[2].batch_id);
    // The failed attempt of the second batch is counted once, in the frame after it.
    expect(d[3].sdk_stats).toMatchObject({ retries: 1 });
    expect(d[3].sdk_stats).not.toHaveProperty("dropped");
  });

  test("capabilities: a server without KPK v1 gets JSON from the start", async () => {
    const edge = mockEdge((r) =>
      r.path === "/i/v1/capabilities"
        ? { body: { kpk_versions: [2], codecs: ["none"] } }
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    await vi.waitFor(() =>
      expect(edge.reqs.some((r) => r.path === "/i/v1/capabilities")).toBe(true),
    );
    await new Promise((r) => setTimeout(r, 10));
    ket.track("a");
    await ket.flush();
    expect(edge.batches()[0].headers["content-type"]).toBe("application/json");
  });
});
