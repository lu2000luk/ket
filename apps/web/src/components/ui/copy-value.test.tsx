// CopyValue: the copy button's name, the clipboard call, the "Copied" announcement, and the facts lists that use it.
import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { Facts } from "@/components/settings/kit";
import { CopyValue } from "@/components/ui/copy-value";

function mockClipboard() {
  const writeText = vi.fn(async () => {});
  Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true });
  return writeText;
}

describe("CopyValue", () => {
  it("copies the value and announces it", async () => {
    const user = userEvent.setup();
    const writeText = mockClipboard();
    render(<CopyValue value="prj_01abc" label="Project ID" />);
    expect(screen.getByText("prj_01abc")).toBeTruthy();
    const button = screen.getByRole("button", { name: "Copy Project ID" });
    expect(screen.getByRole("status").textContent).toBe("");
    await user.click(button);
    expect(writeText).toHaveBeenCalledWith("prj_01abc");
    expect(screen.getByRole("status").textContent).toBe("Copied");
  });

  it("copies the full value when the text is shortened", async () => {
    const user = userEvent.setup();
    const writeText = mockClipboard();
    render(<CopyValue value="0123456789abcdef">0123456</CopyValue>);
    await user.click(screen.getByRole("button", { name: "Copy" }));
    expect(writeText).toHaveBeenCalledWith("0123456789abcdef");
  });

  it("is on the mono facts of a settings card, and only those", async () => {
    const user = userEvent.setup();
    const writeText = mockClipboard();
    render(
      <Facts
        items={[
          ["Project ID", "prj_01abc", true],
          ["Slug", "app", true],
          ["Environments", "Dev, Prod"],
        ]}
      />,
    );
    expect(screen.getAllByRole("button").map((b) => b.getAttribute("aria-label"))).toEqual([
      "Copy Project ID",
      "Copy Slug",
    ]);
    await user.click(screen.getByRole("button", { name: "Copy Slug" }));
    expect(writeText).toHaveBeenCalledWith("app");
  });
});
