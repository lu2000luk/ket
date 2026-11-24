import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { DEFAULT_CONFIG } from "../src/feedback/index.ts";
import { FeedbackButton } from "../src/feedback/react.tsx";

afterEach(cleanup);

test("FeedbackButton opens its widget and removes it on unmount", async () => {
  const client = { config: vi.fn(async () => DEFAULT_CONFIG), send: vi.fn() };
  const { unmount } = render(
    <FeedbackButton client={client} openWith={{ mode: "crash", links: { crashId: "crs_1" } }} />,
  );
  const btn = screen.getByRole("button", { name: "Feedback" });
  expect(btn.getAttribute("aria-haspopup")).toBe("dialog");
  await act(async () => {
    fireEvent.click(btn);
  });
  await vi.waitFor(() => expect(btn.getAttribute("aria-expanded")).toBe("true"));
  const root = document.querySelector("[data-ket-feedback]")?.shadowRoot as ShadowRoot;
  expect(root.querySelector("#kfb-t")?.textContent).toBe("It looks like something went wrong");
  unmount();
  await vi.waitFor(() => expect(document.querySelector("[data-ket-feedback]")).toBeNull());
});
