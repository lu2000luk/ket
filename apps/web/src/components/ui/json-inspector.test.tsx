// The shared JSON inspector and Disclosure: previews, lazy ranges, keyboard, copy value/path, JSON inside log text.
import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { toastManager } from "@/components/ui/toast";
import { Disclosure } from "@/components/ui/disclosure";
import { JsonInspector, JsonText, jsonPath, splitJson } from "@/components/ui/json-inspector";

const rows = (tree: HTMLElement) => within(tree).getAllByRole("treeitem");

describe("JsonInspector", () => {
  it("shows a one-line preview with counts and opens the first level", () => {
    render(
      <JsonInspector
        label="Payload"
        value={{ user: { id: 7, name: "Ada" }, tags: ["a", "b", "c"], ok: true, none: null }}
      />,
    );
    const tree = screen.getByRole("tree", { name: "Payload" });
    const [root, ...kids] = rows(tree);
    expect(root.getAttribute("aria-expanded")).toBe("true");
    expect(root.textContent).toBe('{user: {…}, tags: Array(3), ok: true, none: null}');
    expect(kids.map((r) => r.textContent)).toEqual([
      'user: {id: 7, name: "Ada"}',
      'tags: (3) ["a", "b", "c"]',
      "ok: true",
      "none: null",
    ]);
    // children of a closed node are not rendered
    expect(rows(tree)).toHaveLength(5);
  });

  it("opens long collections as ranges of 100, rendering only the opened range", async () => {
    const user = userEvent.setup();
    render(<JsonInspector label="Big" value={Array.from({ length: 250 }, (_, i) => i)} />);
    const tree = screen.getByRole("tree", { name: "Big" });
    expect(rows(tree).map((r) => r.textContent).slice(1)).toEqual([
      "[0 … 99]",
      "[100 … 199]",
      "[200 … 249]",
    ]);
    await user.click(within(tree).getByText("[200 … 249]"));
    expect(rows(tree)).toHaveLength(1 + 3 + 50);
    expect(rows(tree).at(-1)?.textContent).toBe("249: 249");
  });

  it("moves with the arrows, opens with Right, goes to the parent with Left, copies value and path", async () => {
    const user = userEvent.setup();
    const writeText = vi.fn(async () => {});
    Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true });
    render(<JsonInspector label="Doc" value={{ a: { "content-type": [1, 2] } }} />);
    const tree = screen.getByRole("tree", { name: "Doc" });
    rows(tree)[0].focus();
    await user.keyboard("{ArrowDown}{ArrowRight}");
    expect(rows(tree)).toHaveLength(3);
    await user.keyboard("{ArrowDown}{ArrowRight}{ArrowDown}");
    expect(document.activeElement?.textContent).toBe("0: 1");
    await user.keyboard("p");
    expect(writeText).toHaveBeenLastCalledWith('a["content-type"][0]');
    await user.keyboard("{ArrowLeft}");
    expect(document.activeElement?.textContent).toBe('"content-type": (2) [1, 2]');
    await user.keyboard("c");
    expect(writeText).toHaveBeenLastCalledWith("[\n  1,\n  2\n]");
    // only the focused row is a tab stop
    expect(rows(tree).filter((r) => r.tabIndex === 0)).toEqual([document.activeElement]);
  });

  it("formats paths and finds JSON inside log text", () => {
    expect(jsonPath(["a", 0, "b c", "$x"])).toBe('a[0]["b c"].$x');
    expect(splitJson('user {"id":1} and [2] {not json} x{"y":1}')).toEqual([
      "user ",
      { id: 1 },
      ' and [2] {not json} x{"y":1}',
    ]);
    // a one-item array of a primitive is text ("[200] OK"); a longer one or one of objects is JSON
    expect(splitJson("[200] OK")).toEqual(["[200] OK"]);
    expect(splitJson("a [1, 2] b [{}]")).toEqual(["a ", [1, 2], " b ", [{}]]);
  });

  it("copies the right-clicked row's value and path from the context menu", async () => {
    const user = userEvent.setup();
    const writeText = vi.fn(async () => {});
    Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true });
    render(<JsonInspector label="Doc" value={{ a: { b: 1 } }} expandDepth={2} />);
    const tree = screen.getByRole("tree", { name: "Doc" });
    await user.pointer({ keys: "[MouseRight]", target: rows(tree)[2] });
    await user.click(await screen.findByRole("menuitem", { name: /Copy path/ }));
    expect(writeText).toHaveBeenLastCalledWith("a.b");
    await user.pointer({ keys: "[MouseRight]", target: rows(tree)[1] });
    await user.click(await screen.findByRole("menuitem", { name: /Copy value/ }));
    expect(writeText).toHaveBeenLastCalledWith('{\n  "b": 1\n}');
  });

  it("shows the rest of a long string with Enter, and toasts when there is no clipboard", async () => {
    const user = userEvent.setup();
    Object.defineProperty(navigator, "clipboard", { value: undefined, configurable: true });
    const add = vi.spyOn(toastManager, "add");
    render(<JsonInspector label="Long" value={{ s: "x".repeat(600) }} />);
    const tree = screen.getByRole("tree", { name: "Long" });
    const row = rows(tree)[1];
    expect(row.textContent).toContain("… 100 more");
    row.focus();
    await user.keyboard("{Enter}");
    expect(row.textContent).toBe(`s: "${"x".repeat(600)}"`);
    await user.keyboard("c");
    await vi.waitFor(() =>
      expect(add).toHaveBeenCalledWith(expect.objectContaining({ type: "error" })),
    );
    add.mockRestore();
  });

  it("shows a log line's attrs as one more tree", () => {
    render(<JsonText text="saved" attrs={{ id: 1 }} label="Logged" />);
    expect(screen.getByText("saved")).toBeTruthy();
    expect(screen.getByRole("treeitem").textContent).toBe("{id: 1}");
  });
});

describe("Disclosure", () => {
  it("mounts its panel on first open and toggles aria-expanded", async () => {
    const user = userEvent.setup();
    render(
      <Disclosure title="Built-in exchange rates">
        <p>rates</p>
      </Disclosure>,
    );
    const button = screen.getByRole("button", { name: "Built-in exchange rates" });
    expect(button.getAttribute("aria-expanded")).toBe("false");
    expect(screen.queryByText("rates")).toBeNull();
    await user.click(button);
    expect(button.getAttribute("aria-expanded")).toBe("true");
    expect(screen.getByText("rates")).toBeTruthy();
    await user.click(button);
    // kept mounted, inert, so it can animate shut
    expect(screen.getByText("rates").closest("[inert]")).toBeTruthy();
  });
});
