import { init, type Ket, type KetEvent } from "@ket/js";
import { act, cleanup, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { AIFeedback, KetAIMessage, KetProvider, useAIMessage } from "../src/index.tsx";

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
}

let n = 0;
let seen: KetEvent[];
let k: Ket;
const ai = () => seen.filter((e) => e.event === "$ai_interaction").map((e) => e.properties);
const ids = { $ai_message_id: "msg_1", $ai_conversation_id: "cnv_1" };

beforeEach(() => {
  seen = [];
  FakeIO.all = [];
  vi.stubGlobal("IntersectionObserver", FakeIO);
  vi.stubGlobal("fetch", async () => new Response("{}"));
  k = init(`ket_pk_ai${++n}`, {
    host: "https://ket.test",
    persistence: "memory",
    consent: "granted",
    autocapture: false,
    flushIntervalMs: 3_600_000,
    beforeSend: (e) => {
      seen.push(e);
      return e;
    },
  });
});
afterEach(async () => {
  cleanup();
  await k.shutdown();
  vi.unstubAllGlobals();
});

function Message() {
  const m = useAIMessage({ messageId: "msg_1", conversationId: "cnv_1" });
  return (
    <div ref={m.ref}>
      <button type="button" onClick={() => m.thumbs("down", { comment: "no" })}>
        down
      </button>
      <button type="button" onClick={() => m.rate(2)}>
        rate
      </button>
      <button type="button" onClick={() => m.regenerated()}>
        regen
      </button>
      <button type="button" onClick={() => m.edited()}>
        edit
      </button>
      <button type="button" onClick={() => m.stopped()}>
        stop
      </button>
    </div>
  );
}

test("useAIMessage signals carry the conversation and message ids", () => {
  render(
    <KetProvider client={k}>
      <Message />
    </KetProvider>,
  );
  for (const b of ["down", "rate", "regen", "edit", "stop"]) act(() => screen.getByText(b).click());
  expect(ai()).toEqual([
    { ...ids, signal: "thumbs", value: "down", comment: "no" },
    { ...ids, signal: "rating", value: 2 },
    { ...ids, signal: "regenerate" },
    { ...ids, signal: "edit" },
    { ...ids, signal: "stop" },
  ]);
});

test("<KetAIMessage> observes its div and cleans up on unmount (an abandon)", () => {
  const r = render(
    <KetProvider client={k}>
      <KetAIMessage messageId="msg_1" conversationId="cnv_1" className="msg">
        answer
      </KetAIMessage>
    </KetProvider>,
  );
  expect(screen.getByText("answer").className).toBe("msg");
  expect(FakeIO.all).toHaveLength(1);
  r.unmount();
  expect(FakeIO.all[0].disconnected).toBe(true);
  expect(ai()).toEqual([{ ...ids, signal: "abandon", ms_after_end: expect.any(Number) }]);
});

test("<AIFeedback> marks the predicted option, asks a question and sends only the user's pick", () => {
  const picked: string[] = [];
  render(
    <KetProvider client={k}>
      <AIFeedback
        messageId="msg_1"
        conversationId="cnv_1"
        prediction={{ predictedValue: "negative", predictedRating: 1, confidence: 0.9 }}
        onSubmit={(o) => picked.push(o.value)}
      />
    </KetProvider>,
  );
  expect(screen.getByRole("group").getAttribute("aria-label")).toBe("Was this not helpful?");
  expect(screen.getByText(/Negative/).getAttribute("data-predicted")).toBe("true");
  expect(screen.getByText(/Positive/).getAttribute("data-predicted")).toBeNull();
  expect(ai()).toEqual([]);
  act(() => screen.getByText(/Positive/).click());
  expect(ai()).toEqual([{ ...ids, signal: "sentiment", value: "positive" }]);
  expect(picked).toEqual(["positive"]);
  expect(screen.getByRole("status").textContent).toBe("Thanks for the feedback.");
  // one answer per message
  act(() => screen.getByText(/Negative/).click());
  expect(ai()).toHaveLength(1);
});

test("<AIFeedback> pre-selects nothing below the confidence floor and maps scores onto custom options", () => {
  const options = [
    { value: "bad", label: "Bad", score: 0 },
    { value: "ok", label: "OK", score: 0.6 },
    { value: "great", label: "Great", score: 1 },
  ];
  const r = render(
    <KetProvider client={k}>
      <AIFeedback
        messageId="msg_1"
        conversationId="cnv_1"
        options={options}
        prediction={{ score: 0.7, confidence: 0.4 }}
      />
    </KetProvider>,
  );
  expect(r.container.querySelector("[data-predicted]")).toBeNull();
  expect(screen.getByRole("group").getAttribute("aria-label")).toBe("Was this helpful?");
  r.rerender(
    <KetProvider client={k}>
      <AIFeedback
        messageId="msg_1"
        conversationId="cnv_1"
        options={options}
        prediction={{ score: 0.7, confidence: 0.8 }}
      />
    </KetProvider>,
  );
  expect(screen.getByText("OK").getAttribute("data-predicted")).toBe("true");
});
