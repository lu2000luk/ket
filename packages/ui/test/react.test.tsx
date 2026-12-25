import { readFileSync } from "node:fs";
import { join } from "node:path";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, test, vi } from "vitest";
import { DataRequestButton, DataRequestForm } from "../src/dsr/react.tsx";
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

test("DataRequestForm renders the form in place and removes it; the button opens a dialog", async () => {
  const pages = JSON.parse(
    readFileSync(join(import.meta.dirname, "../../../apps/web/e2e/dsr/pages.json"), "utf8"),
  ) as { name: string; body: string }[];
  const body = pages.find((p) => p.name === "widget")?.body;
  const fetched = vi.fn(async () => new Response(body, { status: 200 }));
  vi.stubGlobal("fetch", fetched);
  const url = "https://ket.example.com/p/v1/dsr/acme/app/privacy";
  const root = () => document.querySelector("[data-ket-dsr]")?.shadowRoot;
  const { unmount } = render(<DataRequestForm url={url} className="box" />);
  await vi.waitFor(() => expect(root()?.querySelector("form")).toBeTruthy());
  expect(document.querySelector(".box [data-ket-dsr]")).not.toBeNull();
  unmount();
  await vi.waitFor(() => expect(document.querySelector("[data-ket-dsr]")).toBeNull());

  render(<DataRequestButton url={url}>My data</DataRequestButton>);
  await act(async () => {
    fireEvent.click(screen.getByRole("button", { name: "My data" }));
  });
  await vi.waitFor(() => expect(root()?.querySelector("dialog[open] form")).toBeTruthy());
  vi.unstubAllGlobals();
});
