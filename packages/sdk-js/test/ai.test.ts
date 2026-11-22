import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { ABANDON_MS, DEFAULT_SENTIMENT_OPTIONS, message, nearestOption } from "../src/ai.ts";
import type { KetEvent } from "../src/index.ts";
import { mk, mockEdge } from "./helpers.ts";

class FakeIO {
  static all: FakeIO[] = [];
  disconnected = false;
  cb: (es: { intersectionRatio: number }[]) => void;
  constructor(cb: (es: { intersectionRatio: number }[]) => void) {
    this.cb = cb;
    FakeIO.all.push(this);
  }
  observe() {}
  disconnect() {
    this.disconnected = true;
  }
  ratio(r: number) {
    this.cb([{ intersectionRatio: r }]);
  }
}

const IDS = { messageId: "msg_1", conversationId: "cnv_1" };
let seen: KetEvent[];
const ai = () => seen.filter((e) => e.event === "$ai_interaction").map((e) => e.properties);
const client = () => {
  mockEdge();
  return mk({
    persistence: "memory",
    consent: "granted",
    beforeSend: (e) => {
      seen.push(e);
      return e;
    },
  });
};
const el = () => document.body.appendChild(document.createElement("div"));
const hide = () => window.dispatchEvent(new Event("pagehide"));

beforeEach(() => {
  seen = [];
  FakeIO.all = [];
  vi.stubGlobal("IntersectionObserver", FakeIO);
});
afterEach(() => {
  document.body.innerHTML = "";
});

describe("ai message signals", () => {
  test("each explicit signal is one $ai_interaction linked to the conversation and message", () => {
    const m = message(client(), IDS);
    m.copied({ chars: 120 });
    m.regenerated();
    m.edited();
    m.stopped();
    m.shared();
    m.thumbs("down", { comment: "wrong API" });
    m.thumbs("up");
    m.rate(4);
    m.sentiment("meh");
    const ids = { $ai_message_id: "msg_1", $ai_conversation_id: "cnv_1" };
    expect(ai()).toEqual([
      { ...ids, signal: "copy", chars: 120 },
      { ...ids, signal: "regenerate" },
      { ...ids, signal: "edit" },
      { ...ids, signal: "stop" },
      { ...ids, signal: "share" },
      { ...ids, signal: "thumbs", value: "down", comment: "wrong API" },
      { ...ids, signal: "thumbs", value: "up" },
      { ...ids, signal: "rating", value: 4 },
      { ...ids, signal: "sentiment", value: "meh" },
    ]);
  });

  test("a DOM copy inside the element sends the copied length, never the text", () => {
    const m = message(client(), IDS);
    const div = el();
    m.observe(div);
    vi.spyOn(document, "getSelection").mockReturnValue({
      toString: () => "secret answer",
    } as Selection);
    div.dispatchEvent(new Event("copy", { bubbles: true }));
    expect(ai()).toEqual([
      { $ai_message_id: "msg_1", $ai_conversation_id: "cnv_1", signal: "copy", chars: 13 },
    ]);
    expect(JSON.stringify(seen)).not.toContain("secret");
  });

  test("no events after opt-out", () => {
    const k = client();
    const m = message(k, IDS);
    const off = m.observe(el());
    k.optOut();
    m.thumbs("up");
    m.copied();
    off();
    expect(ai()).toEqual([]);
  });
});

describe("dwell and abandon", () => {
  beforeEach(() => vi.useFakeTimers({ toFake: ["Date"] }));

  test("dwell counts time at ≥ 50 % visible and is sent on dispose", () => {
    const m = message(client(), IDS);
    const off = m.observe(el());
    m.regenerated(); // an action: no abandon in this test
    const io = FakeIO.all[0];
    io.ratio(0.6);
    vi.advanceTimersByTime(3000);
    io.ratio(0.3);
    vi.advanceTimersByTime(5000);
    io.ratio(1);
    vi.advanceTimersByTime(500);
    off();
    expect(ai().map((p) => [p?.signal, p?.ms])).toEqual([
      ["regenerate", undefined],
      ["dwell", 3500],
    ]);
  });

  test("page hide sends dwell so far and pauses until the page is visible again", () => {
    const m = message(client(), IDS);
    const off = m.observe(el());
    m.edited();
    FakeIO.all[0].ratio(1);
    vi.advanceTimersByTime(2000);
    const hidden = vi.spyOn(document, "hidden", "get").mockReturnValue(true);
    hide();
    vi.advanceTimersByTime(60_000);
    hidden.mockReturnValue(false);
    document.dispatchEvent(new Event("visibilitychange"));
    vi.advanceTimersByTime(1000);
    off();
    expect(
      ai()
        .filter((p) => p?.signal === "dwell")
        .map((p) => p?.ms),
    ).toEqual([2000, 1000]);
  });

  test("unmount soon after the message ended without an action is an abandon", () => {
    const m = message(client(), IDS);
    const off = m.observe(el());
    vi.advanceTimersByTime(2500);
    off();
    off(); // idempotent
    expect(ai()).toEqual([
      {
        $ai_message_id: "msg_1",
        $ai_conversation_id: "cnv_1",
        signal: "abandon",
        ms_after_end: 2500,
      },
    ]);
  });

  test("abandon counts from streamEnded and is sent on page hide", () => {
    const m = message(client(), IDS);
    m.streamStarted();
    m.observe(el());
    vi.advanceTimersByTime(30_000);
    m.streamEnded();
    vi.advanceTimersByTime(1000);
    hide();
    hide(); // once only
    expect(ai().map((p) => [p?.signal, p?.ms_after_end])).toEqual([["abandon", 1000]]);
  });

  test("no abandon after an action, while streaming, or later than the window", () => {
    const acted = message(client(), IDS);
    const off1 = acted.observe(el());
    acted.thumbs("up");
    off1();
    const streaming = message(client(), { ...IDS, messageId: "msg_2" });
    streaming.streamStarted();
    streaming.observe(el())();
    const late = message(client(), { ...IDS, messageId: "msg_3" });
    const off3 = late.observe(el());
    vi.advanceTimersByTime(ABANDON_MS + 1);
    off3();
    expect(ai().map((p) => p?.signal)).toEqual(["thumbs"]);
  });

  test("dispose removes the observers", () => {
    const m = message(client(), IDS);
    const div = el();
    const off = m.observe(div);
    m.shared();
    off();
    expect(FakeIO.all[0].disconnected).toBe(true);
    const n = ai().length;
    FakeIO.all[0].ratio(1);
    vi.advanceTimersByTime(1000);
    div.dispatchEvent(new Event("copy"));
    hide();
    expect(ai().length).toBe(n);
  });
});

describe("nearestOption (04 §13.2 prefilled widget)", () => {
  const o = DEFAULT_SENTIMENT_OPTIONS;
  test("uses the server's predicted value when it is a configured option", () => {
    expect(nearestOption(o, { predictedValue: "neutral", score: 0.95 })?.value).toBe("neutral");
  });
  test("else the option nearest the score, then the 1..5 rating; ties go to the lower option", () => {
    expect(nearestOption(o, { predictedValue: "gone", score: 0.9 })?.value).toBe("positive");
    expect(nearestOption(o, { predictedRating: 2 })?.value).toBe("negative");
    expect(nearestOption(o, { score: 0.25 })?.value).toBe("negative");
    expect(nearestOption(o, { score: 0.75 })?.value).toBe("neutral");
    expect(nearestOption(o, {})).toBeUndefined();
    expect(nearestOption(o, null)).toBeUndefined();
  });
});
