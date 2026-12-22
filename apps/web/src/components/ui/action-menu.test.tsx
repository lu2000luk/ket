import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { pointActions } from "@/components/charts/point-menu";
import { type Column, DataGrid } from "@/components/data-grid";
import { watchInputMode } from "@/lib/input-mode";
import { type ActionList, ActionMenu, actionGroups, ContextMenu } from "./action-menu";

afterEach(() => vi.useRealTimers());

const names = () => screen.getAllByRole("menuitem").map((i) => i.textContent);
// a mouse's right click (button 2); the Menu key sends button 0
const rightClick = (el: Element, init = {}) => fireEvent.contextMenu(el, { button: 2, ...init });

const list = (over: Partial<Record<"onDelete" | "onEdit", () => unknown>> = {}): ActionList => [
  {
    id: "delete",
    label: "Delete",
    destructive: true,
    confirm: { title: "Delete it?", description: "It is gone.", typed: "it" },
    onSelect: over.onDelete,
  },
  { id: "edit", label: "Edit", onSelect: over.onEdit },
  "separator",
  false,
  "separator",
  { id: "sync", label: "Sync", disabled: "It is paused", onSelect: over.onEdit },
];

describe("actionGroups", () => {
  it("drops empty groups and puts destructive actions last", () => {
    expect(actionGroups(list()).map((g) => g.items.map((i) => i.id))).toEqual([
      ["edit"],
      ["sync"],
      ["delete"],
    ]);
    expect(actionGroups([false, "separator", { heading: "x" }])).toEqual([]);
  });
});

describe("<ActionMenu> and <ContextMenu>", () => {
  it("show the same list, say why an item is disabled and run the chosen one", async () => {
    const onEdit = vi.fn();
    const actions = list({ onEdit });
    const user = userEvent.setup();
    render(
      <ContextMenu actions={actions} data-testid="card">
        <ActionMenu actions={actions} />
      </ContextMenu>,
    );
    await user.click(screen.getByRole("button", { name: "More actions" }));
    const dots = names();
    expect(dots).toEqual(["Edit", "SyncIt is paused", "Delete"]);
    await user.click(screen.getByRole("menuitem", { name: "Edit" }));
    expect(onEdit).toHaveBeenCalledTimes(1);
    await waitFor(() => expect(screen.queryByRole("menu")).toBeNull());

    rightClick(screen.getByTestId("card"));
    await screen.findByRole("menu");
    expect(names()).toEqual(dots);
    expect(
      screen.getByRole("menuitem", { name: /It is paused/ }).getAttribute("aria-disabled"),
    ).toBe("true");
  });

  it("asks before a destructive action, with the text to type", async () => {
    const onDelete = vi.fn();
    const user = userEvent.setup();
    render(<ActionMenu actions={list({ onDelete })} />);
    await user.click(screen.getByRole("button", { name: "More actions" }));
    await user.click(screen.getByRole("menuitem", { name: "Delete" }));
    const dialog = await screen.findByRole("alertdialog", { name: "Delete it?" });
    const confirm = within(dialog).getByRole("button", { name: "Delete" });
    expect((confirm as HTMLButtonElement).disabled).toBe(true);
    expect(onDelete).not.toHaveBeenCalled();
    await user.type(within(dialog).getByRole("textbox"), "it");
    await user.click(confirm);
    expect(onDelete).toHaveBeenCalledTimes(1);
  });

  it("leaves the browser's menu to text fields, Shift and targets without actions", () => {
    render(
      <ContextMenu
        actions={({ target }) => (target.dataset.id ? [{ id: "a", label: target.dataset.id }] : [])}
      >
        <input aria-label="q" data-id="field" />
        <span data-id="One">one</span>
        <span>none</span>
      </ContextMenu>,
    );
    // fireEvent returns false when the page prevented the browser's menu
    expect(rightClick(screen.getByRole("textbox"))).toBe(true);
    expect(rightClick(screen.getByText("none"))).toBe(true);
    expect(rightClick(screen.getByText("one"), { shiftKey: true })).toBe(true);
    expect(screen.queryByRole("menu")).toBeNull();
    expect(rightClick(screen.getByText("one"))).toBe(false);
    expect(names()).toEqual(["One"]);
  });

  it("leaves a long press on a text field or a target without actions to the browser", () => {
    vi.useFakeTimers();
    render(
      <ContextMenu
        actions={({ target }) => (target.dataset.id ? [{ id: "a", label: target.dataset.id }] : [])}
      >
        <input aria-label="q" data-id="field" />
        <span data-id="One">one</span>
        <span>none</span>
      </ContextMenu>,
    );
    const press = (el: Element) => {
      fireEvent.touchStart(el, { touches: [{ clientX: 5, clientY: 5 }] });
      act(() => vi.advanceTimersByTime(600));
      fireEvent.touchEnd(el);
    };
    press(screen.getByRole("textbox"));
    press(screen.getByText("none"));
    expect(screen.queryByRole("menu")).toBeNull();
    press(screen.getByText("one"));
    expect(names()).toEqual(["One"]);
  });

  it("asks before a checked item runs and shows its shortcut and why it is disabled", async () => {
    const onSelect = vi.fn();
    const user = userEvent.setup();
    render(
      <ActionMenu
        actions={[
          { id: "a", label: "A", shortcut: "C", checked: true, disabled: "Locked" },
          { id: "b", label: "B", checked: false, confirm: { title: "Sure?", description: "" }, onSelect },
        ]}
      />,
    );
    await user.click(screen.getByRole("button", { name: "More actions" }));
    const items = screen.getAllByRole("menuitemcheckbox");
    expect(items.map((i) => i.textContent)).toEqual(["ALockedC", "B"]);
    await user.click(items[1] as Element);
    await screen.findByRole("alertdialog", { name: "Sure?" });
    expect(onSelect).not.toHaveBeenCalled();
  });

  it("draws nothing without actions", () => {
    const { container } = render(<ActionMenu actions={[false, "separator"]} />);
    expect(container.innerHTML).toBe("");
  });
});

describe("<DataGrid> rows", () => {
  interface R {
    id: string;
    name: string;
  }
  const rows: R[] = [
    { id: "usr_abc123", name: "Ada" },
    { id: "usr_def456", name: "Bob" },
  ];
  const columns: Column<R>[] = [{ id: "name", header: "Name", cell: (r) => r.name }];

  it("give the page's actions between Open and Copy ID, on right click and in the …", async () => {
    const onOpen = vi.fn();
    const edit = vi.fn();
    const user = userEvent.setup();
    render(
      <DataGrid
        label="People"
        columns={columns}
        rows={rows}
        rowKey={(r) => r.id}
        onOpen={onOpen}
        rowActions={(r) => [{ id: "edit", label: "Edit", onSelect: () => edit(r.name) }]}
      />,
    );
    rightClick(screen.getByText("Bob"));
    await screen.findByRole("menu");
    expect(names()).toEqual(["Open↵", "Edit", "Copy ID"]);
    await user.click(screen.getByRole("menuitem", { name: "Edit" }));
    expect(edit).toHaveBeenCalledWith("Bob");
    expect(onOpen).not.toHaveBeenCalled();
    await waitFor(() => expect(screen.queryByRole("menu")).toBeNull());

    await user.click(screen.getByRole("button", { name: "More actions Ada" }));
    expect(names()).toEqual(["Open↵", "Edit", "Copy ID"]);
    await user.click(screen.getByRole("menuitem", { name: "Open" }));
    expect(onOpen).toHaveBeenCalledWith(rows[0]);
  });

  it("offer no Open, click or Enter on a row that does not open", async () => {
    const onOpen = vi.fn();
    const user = userEvent.setup();
    render(
      <DataGrid
        label="People"
        columns={columns}
        rows={rows}
        rowKey={(r) => r.id}
        onOpen={onOpen}
        canOpen={(r) => r.name !== "Bob"}
      />,
    );
    const bob = screen.getByText("Bob").closest("tr") as HTMLElement;
    expect(bob.className).not.toContain("cursor-pointer");
    await user.click(bob);
    fireEvent.keyDown(bob, { key: "Enter" });
    expect(onOpen).not.toHaveBeenCalled();
    rightClick(screen.getByText("Bob"));
    await screen.findByRole("menu");
    expect(names()).toEqual(["Copy ID"]);
  });
});

it("the document knows whether a key or the pointer acted last", () => {
  const stop = watchInputMode();
  const mode = () => document.documentElement.dataset.input;
  fireEvent.keyDown(document.body, { key: "Enter" });
  expect(mode()).toBe("key");
  fireEvent.pointerDown(document.body);
  expect(mode()).toBe("pointer");
  stop();
  fireEvent.keyDown(document.body, { key: "Enter" });
  expect(mode()).toBe("pointer");
});

it("a chart point's menu: its time, what a click does, then its values", () => {
  const ids = (values: { label: string; text: string }[], onSelect?: () => void) =>
    pointActions({ title: "Jan 2", values, onSelect })
      .flatMap((a) => (a && typeof a === "object" && "id" in a ? [a.label] : []));
  expect(ids([{ label: "a", text: "1" }])).toEqual(["Copy value", "Copy label"]);
  expect(
    ids(
      [
        { label: "a", text: "1" },
        { label: "b", text: "2" },
      ],
      () => {},
    ),
  ).toEqual(["Save as cohort", "Copy values", "Copy label"]);
});
