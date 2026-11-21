import { beforeEach, describe, expect, test, vi } from "vitest";
import { vitalsPlugin } from "../src/autocapture/vitals.ts";
import { fakeApi } from "./plugin-api.ts";

type Entry = Record<string, unknown>;
const ALL_TYPES = ["largest-contentful-paint", "paint", "layout-shift", "event", "first-input"];

/** A PerformanceObserver stub: `emit` delivers entries to observers of that type. */
class FakePO {
  static all: FakePO[] = [];
  static supported = ALL_TYPES;
  type = "";
  disconnected = false;
  pending: Entry[] = [];
  cb: (l: { getEntries: () => Entry[] }) => void;
  constructor(cb: (l: { getEntries: () => Entry[] }) => void) {
    this.cb = cb;
    FakePO.all.push(this);
  }
  observe(o: { type: string }) {
    if (!FakePO.supported.includes(o.type)) throw new TypeError("unsupported");
    this.type = o.type;
  }
  disconnect() {
    this.disconnected = true;
  }
  takeRecords() {
    const r = this.pending;
    this.pending = [];
    return r;
  }
  static emit(type: string, entries: Entry[]) {
    for (const o of FakePO.all)
      if (o.type === type && !o.disconnected)
        o.cb({ getEntries: () => entries.map((e) => ({ entryType: type, ...e })) });
  }
}

const nav = (responseStart: number) =>
  vi
    .spyOn(performance, "getEntriesByType")
    .mockReturnValue([{ responseStart, activationStart: 0 }] as unknown as PerformanceEntryList);

beforeEach(() => {
  FakePO.all = [];
  FakePO.supported = ALL_TYPES;
  vi.stubGlobal("PerformanceObserver", FakePO);
});

describe("web vitals", () => {
  test("reports LCP, FCP, CLS, INP and TTFB once at the first hide", () => {
    nav(120.4);
    const f = fakeApi();
    vitalsPlugin(f.api);
    FakePO.emit("paint", [
      { name: "first-paint", startTime: 50 },
      { name: "first-contentful-paint", startTime: 80.6 },
    ]);
    FakePO.emit("largest-contentful-paint", [{ startTime: 900 }]);
    FakePO.emit("largest-contentful-paint", [{ startTime: 1500.2 }]);
    // Window 1: 0.1 + 0.05; the input-driven shift is ignored; window 2 (after a gap > 1 s): 0.2.
    FakePO.emit("layout-shift", [
      { startTime: 100, value: 0.1, hadRecentInput: false },
      { startTime: 500, value: 0.05, hadRecentInput: false },
      { startTime: 600, value: 0.9, hadRecentInput: true },
      { startTime: 3000, value: 0.2, hadRecentInput: false },
    ]);
    FakePO.emit("first-input", [{ interactionId: 1, duration: 30 }]);
    FakePO.emit("event", [
      { interactionId: 1, duration: 64 },
      { interactionId: 2, duration: 200 },
      { interactionId: 0, duration: 999 }, // not an interaction
    ]);
    // Queued but not yet delivered at hide: picked up through takeRecords.
    FakePO.all
      .find((o) => o.type === "event")
      ?.pending.push({ entryType: "event", interactionId: 3, duration: 480 });
    f.hide();
    f.hide();
    expect(f.api.capture).toHaveBeenCalledTimes(1);
    expect(f.api.capture).toHaveBeenCalledWith("$web_vitals", {
      $current_url: location.href,
      $fcp: 81,
      $lcp: 1500,
      $cls: 0.2,
      $inp: 480,
      $ttfb: 120,
    });
  });

  test("CLS sums shifts inside one session window", () => {
    const f = fakeApi();
    vitalsPlugin(f.api);
    FakePO.emit("layout-shift", [
      { startTime: 100, value: 0.1, hadRecentInput: false },
      { startTime: 900, value: 0.15, hadRecentInput: false },
      { startTime: 3000, value: 0.2, hadRecentInput: false },
    ]);
    f.hide();
    expect(f.api.capture.mock.calls[0][1].$cls).toBe(0.25);
  });

  test("INP skips the worst interaction per 50", () => {
    const f = fakeApi();
    vitalsPlugin(f.api);
    FakePO.emit(
      "event",
      Array.from({ length: 60 }, (_, i) => ({ interactionId: i + 1, duration: i + 1 })),
    );
    f.hide();
    expect(f.api.capture.mock.calls[0][1].$inp).toBe(59);
  });

  test("unsupported types and missing data leave metrics out; nothing measured sends nothing", () => {
    FakePO.supported = ["paint"];
    nav(0);
    const f = fakeApi();
    vitalsPlugin(f.api);
    f.hide();
    expect(f.api.capture).not.toHaveBeenCalled();
  });

  test("teardown disconnects observers and the hide hook", () => {
    const f = fakeApi();
    const off = vitalsPlugin(f.api) as () => void;
    expect(FakePO.all).toHaveLength(5);
    off();
    expect(FakePO.all.every((o) => o.disconnected)).toBe(true);
    expect(f.hideCount()).toBe(0);
  });

  test("switch off: no observers", () => {
    const f = fakeApi({ webVitals: false });
    expect(vitalsPlugin(f.api)).toBeUndefined();
    expect(FakePO.all).toHaveLength(0);
    expect(f.hideCount()).toBe(0);
  });
});
