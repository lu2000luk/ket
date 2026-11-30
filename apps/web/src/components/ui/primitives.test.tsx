// The shared interaction details (DESIGN.md "Product philosophy" 3): picker regrouping, the tooltip delay group,
// the submenu safe triangle, and the one action registry.
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuItem,
  MenuPopup,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { applyOrder, Picker, type PickerOption, pickerOrder } from "@/components/ui/picker";
import { ChromeTips, TIP_DELAY, Tip, TooltipProvider } from "@/components/ui/tooltip";
import { ACTIONS, actionForKey, shortcutText } from "@/lib/actions";

const OPTIONS: PickerOption[] = ["alpha", "bravo", "charlie", "delta"].map((v) => ({
  value: v,
  label: v[0].toUpperCase() + v.slice(1),
}));

const rowNames = () => screen.getAllByRole("option").map((o) => o.textContent);

function MultiPicker({ initial }: { initial: string[] }) {
  const [value, setValue] = useState(initial);
  return <Picker multiple label="Tags" options={OPTIONS} value={value} onChange={setValue} />;
}

describe("picker", () => {
  it("orders the selected options first, keeping option order inside each part", () => {
    expect(pickerOrder(OPTIONS, ["delta", "bravo"])).toEqual(["bravo", "delta", "alpha", "charlie"]);
    expect(applyOrder([...OPTIONS, { value: "echo", label: "Echo" }], ["delta", "gone", "alpha"]).map((o) => o.value)).toEqual(
      ["delta", "alpha", "bravo", "charlie", "echo"],
    );
  });

  it("opens with the filter focused, toggles in place and regroups only on the next open", async () => {
    const user = userEvent.setup();
    render(<MultiPicker initial={["charlie"]} />);
    await user.click(screen.getByRole("combobox", { name: /^Tags/ }));
    const input = await screen.findByRole("combobox", { name: "Filter…" });
    await waitFor(() => expect(document.activeElement).toBe(input));
    expect(rowNames()).toEqual(["Charlie", "Alpha", "Bravo", "Delta"]);

    // Enter toggles the highlighted row; nothing moves while the picker is open
    for (let i = 0; i < 6 && !screen.getByRole("option", { name: "Bravo" }).hasAttribute("data-highlighted"); i++)
      await user.keyboard("{ArrowDown}");
    await user.keyboard("{Enter}");
    expect(rowNames()).toEqual(["Charlie", "Alpha", "Bravo", "Delta"]);
    expect(screen.getByRole("option", { name: "Bravo" }).getAttribute("aria-selected")).toBe("true");
    // deselecting keeps its row too
    await user.click(screen.getByRole("option", { name: "Charlie" }));
    expect(rowNames()).toEqual(["Charlie", "Alpha", "Bravo", "Delta"]);

    // type to filter
    await user.keyboard("del");
    expect(rowNames()).toEqual(["Delta"]);

    await user.keyboard("{Escape}");
    await waitFor(() => expect(screen.queryByRole("listbox")).toBeNull());
    await user.click(screen.getByRole("combobox", { name: /^Tags/ }));
    await screen.findByRole("listbox");
    await waitFor(() => expect(rowNames()).toEqual(["Bravo", "Alpha", "Charlie", "Delta"]));
  });
});

describe("tooltips", () => {
  const hover = (el: HTMLElement) => {
    fireEvent.pointerEnter(el, { pointerType: "mouse" });
    fireEvent.mouseEnter(el);
    fireEvent.mouseMove(el);
  };
  const leave = (el: HTMLElement) => {
    fireEvent.pointerLeave(el, { pointerType: "mouse" });
    fireEvent.mouseLeave(el);
  };
  // fake timers: the delays are asserted exactly, so a loaded CI cannot stretch a wait past them
  const wait = (ms: number) =>
    act(async () => {
      await vi.advanceTimersByTimeAsync(ms);
    });
  afterEach(() => {
    vi.useRealTimers();
  });

  it("an icon-only button names its action and shortcut from the registry", async () => {
    render(
      <TooltipProvider delay={TIP_DELAY.content} timeout={TIP_DELAY.group}>
        <ChromeTips>
          <Button size="icon-sm" aria-label="Toggle sidebar" shortcut="sidebar">
            x
          </Button>
        </ChromeTips>
      </TooltipProvider>,
    );
    const button = screen.getByRole("button", { name: "Toggle sidebar" });
    expect(button.getAttribute("aria-keyshortcuts")).toBe("[");
    expect(button.getAttribute("title")).toBeNull();
    hover(button);
    const tip = await screen.findByText("Toggle sidebar", { selector: "[data-slot=tooltip-popup] *" });
    expect(tip.parentElement?.textContent).toBe(`Toggle sidebar${shortcutText("sidebar")}`);
  });

  it("chrome tooltips wait 200 ms, content 500 ms, and neighbours open at once (the delay group)", async () => {
    vi.useFakeTimers();
    render(
      <TooltipProvider delay={TIP_DELAY.content} timeout={TIP_DELAY.group}>
        <Tip label="Content A">
          <button type="button">a</button>
        </Tip>
        <Tip label="Content B">
          <button type="button">b</button>
        </Tip>
        <ChromeTips>
          <Tip label="Chrome C">
            <button type="button">c</button>
          </Tip>
        </ChromeTips>
      </TooltipProvider>,
    );
    const [a, b, c] = ["a", "b", "c"].map((n) => screen.getByRole("button", { name: n }));

    hover(c);
    await wait(120);
    expect(screen.queryByText("Chrome C")).toBeNull();
    await wait(150);
    expect(screen.getByText("Chrome C")).toBeTruthy();
    leave(c);
    await wait(700); // past the group window: the next one waits again

    hover(a);
    await wait(300);
    expect(screen.queryByText("Content A")).toBeNull();
    await wait(300);
    expect(screen.getByText("Content A")).toBeTruthy();

    // a neighbour within the group opens instantly
    leave(a);
    hover(b);
    await wait(30);
    expect(screen.getByText("Content B")).toBeTruthy();
  });
});

describe("submenu safe triangle", () => {
  const rect = (x: number, y: number, w: number, h: number) =>
    ({ x, y, left: x, top: y, width: w, height: h, right: x + w, bottom: y + h, toJSON() {} }) as DOMRect;
  const wait = (ms: number) => act(() => new Promise((r) => setTimeout(r, ms)));

  /** Opens the submenu by hovering its trigger (0,40 200×28); the submenu sits at 200,0 200×300. */
  async function openSub() {
    // a viewport for the positioner (happy-dom's root has no size, which flips the submenu to the top)
    for (const [k, v] of [
      ["clientWidth", 1024],
      ["clientHeight", 768],
    ] as const)
      Object.defineProperty(document.documentElement, k, { value: v, configurable: true });
    render(
      <Menu defaultOpen>
        <MenuTrigger>Open</MenuTrigger>
        <MenuPopup>
          <MenuSub>
            <MenuSubTrigger>More</MenuSubTrigger>
            <MenuSubPopup>
              <MenuItem>First</MenuItem>
              <MenuItem>Last</MenuItem>
            </MenuSubPopup>
          </MenuSub>
          <MenuItem>Below</MenuItem>
        </MenuPopup>
      </Menu>,
    );
    const trigger = await screen.findByRole("menuitem", { name: "More" });
    trigger.getBoundingClientRect = () => rect(0, 40, 200, 28);
    fireEvent.pointerEnter(trigger, { pointerType: "mouse" });
    fireEvent.mouseEnter(trigger, { clientX: 150, clientY: 54 });
    fireEvent.mouseMove(trigger, { clientX: 150, clientY: 54 });
    const last = await screen.findByRole("menuitem", { name: "Last" });
    // the submenu's positioner and popup
    for (const el of [
      last.closest("[data-slot=menu-positioner]"),
      last.closest("[data-slot=menu-sub-content]"),
    ] as HTMLElement[])
      el.getBoundingClientRect = () => rect(200, 0, 200, 300);
    return { trigger, last };
  }

  it("moving diagonally toward an item low in the submenu keeps it open", async () => {
    const { trigger, last } = await openSub();
    // leave the trigger heading down-right, over the parent menu's next row, toward "Last"
    fireEvent.mouseLeave(trigger, { clientX: 190, clientY: 60 });
    for (const [x, y] of [
      [193, 90],
      [196, 140],
      [199, 200],
    ])
      fireEvent.mouseMove(document, { clientX: x, clientY: y });
    // still moving inside the triangle (each move within 40 ms of the last): the submenu stays
    await wait(20);
    expect(screen.queryByRole("menuitem", { name: "Last" })).toBeTruthy();
    expect(last.isConnected).toBe(true);
  });

  it("moving away from the submenu closes it", async () => {
    const { trigger } = await openSub();
    fireEvent.mouseLeave(trigger, { clientX: 190, clientY: 60 });
    fireEvent.mouseMove(document, { clientX: 60, clientY: 120 });
    await waitFor(() => expect(screen.queryByRole("menuitem", { name: "Last" })).toBeNull());
  });
});

describe("action registry", () => {
  it("binds keys from the same list the palette, menus and tooltips show", () => {
    const key = (k: string, mods: Partial<KeyboardEvent> = {}) =>
      ({ key: k, metaKey: false, ctrlKey: false, altKey: false, ...mods }) as KeyboardEvent;
    expect(actionForKey(key("k", { ctrlKey: true }), false)?.id).toBe("palette");
    expect(actionForKey(key("?"), false)?.id).toBe("shortcuts");
    expect(actionForKey(key("["), false)?.id).toBe("sidebar");
    expect(actionForKey(key("h"), true)?.id).toBe("go:/");
    expect(actionForKey(key("h"), false)).toBeUndefined();
    // list keys (j/k) are shown but handled by the focused table
    expect(actionForKey(key("j"), false)).toBeUndefined();
    // Mod+Enter (run) is local to the editor that has focus; it still shows its keys
    expect(actionForKey(key("Enter", { ctrlKey: true }), false)).toBeUndefined();
    expect(shortcutText("run")).toMatch(/^(⌘|Ctrl) ↵$/);
    const go = ACTIONS.filter((a) => a.id.startsWith("go:"));
    expect(new Set(go.map((a) => a.keys.join(" "))).size).toBe(go.length);
  });
});
