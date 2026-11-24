import type { Ket } from "@ket/js";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { FeedbackButton, KetProvider, useFeedback } from "../src/index.tsx";

afterEach(cleanup);

const cfg = {
  version: "v",
  kinds: ["bug"],
  sentimentOptions: [
    { value: "no", label: "No", score: 0 },
    { value: "yes", label: "Yes", score: 1 },
  ],
  emailField: false,
  screenshots: false,
  consentText: null,
};

const fakeKet = () =>
  ({
    feedback: {
      config: vi.fn(async () => cfg),
      send: vi.fn(async () => ({ id: "fbk_1", duplicate: false })),
      open: vi.fn(async () => {}),
      close: vi.fn(),
    },
    showReportDialog: vi.fn(async () => {}),
  }) as unknown as Ket;

test("FeedbackButton sends through the provider's client", async () => {
  const ket = fakeKet();
  render(
    <KetProvider client={ket}>
      <FeedbackButton>Tell us</FeedbackButton>
    </KetProvider>,
  );
  await act(async () => {
    fireEvent.click(screen.getByRole("button", { name: "Tell us" }));
  });
  const root = await vi.waitFor(() => {
    const r = document.querySelector("[data-ket-feedback]")?.shadowRoot;
    expect(r?.querySelector("form")).toBeTruthy();
    return r as ShadowRoot;
  });
  expect([...root.querySelectorAll(".opts label")].map((l) => l.textContent)).toEqual([
    "No",
    "Yes",
  ]);
  (root.querySelector("textarea") as HTMLTextAreaElement).value = "great";
  (root.querySelector("form") as HTMLFormElement).requestSubmit();
  await vi.waitFor(() => expect(ket.feedback.send).toHaveBeenCalled());
  expect(vi.mocked(ket.feedback.send).mock.calls[0][0]).toMatchObject({
    message: "great",
    kind: "bug",
    source: "widget",
  });
});

let fb: ReturnType<typeof useFeedback> | undefined;
function Probe() {
  fb = useFeedback();
  return null;
}

test("useFeedback opens the client's widget and the crash report dialog", async () => {
  const ket = fakeKet();
  render(
    <KetProvider client={ket}>
      <Probe />
    </KetProvider>,
  );
  await fb?.open({ kind: "bug" });
  await fb?.showReportDialog({ crashId: "crs_1" });
  expect(ket.feedback.open).toHaveBeenCalledWith({ kind: "bug" });
  expect(ket.showReportDialog).toHaveBeenCalledWith({ crashId: "crs_1" });
});
