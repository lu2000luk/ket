import { afterEach, describe, expect, test, vi } from "vitest";

const encode = vi.fn();
vi.mock("../src/feedback/screenshot.ts", () => ({ encode }));
const { annotate } = await import("../src/feedback/annotate.ts");
const { strings } = await import("../src/feedback/i18n.ts");

afterEach(() => {
  document.body.replaceChildren();
  vi.restoreAllMocks();
});

describe("the annotation editor", () => {
  test("focuses the first tool; a failed re-encode keeps the editor open, never sends the clear image", async () => {
    // the image never loads, so the editor stays up without a real canvas
    vi.spyOn(HTMLImageElement.prototype, "decode").mockReturnValue(new Promise(() => {}));
    const s = strings("en");
    const a = annotate(document.body, new Blob(["img"], { type: "image/webp" }), s);
    const buttons = [...document.querySelectorAll<HTMLButtonElement>(".annot button")];
    expect(document.activeElement).toBe(buttons[0]);
    const canvas = document.querySelector(".annot canvas") as HTMLCanvasElement;
    canvas.dispatchEvent(new PointerEvent("pointerdown", { clientX: 1, clientY: 1 }));
    let settled = false;
    void a.result.then(() => {
      settled = true;
    });
    const done = buttons.find((b) => b.textContent === s.done) as HTMLButtonElement;
    encode.mockResolvedValueOnce(null);
    done.click();
    await vi.waitFor(() =>
      expect(document.querySelector(".annot [role=alert]")?.textContent).toBe(s.shotFailed),
    );
    encode.mockRejectedValueOnce(new Error("boom"));
    done.click();
    await Promise.resolve();
    expect(settled).toBe(false);
    expect(document.querySelector(".annot")).toBeTruthy();
    a.cancel();
    expect(await a.result).toBeNull();
  });
});
