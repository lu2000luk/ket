// Reordering a short list by drag handle or keyboard (the widget studio's sentiment options and kinds): drag a handle
// onto another item, or focus the handle and press the arrow keys (Up/Down in a column, Left/Right in a row). Focus
// follows the moved item and a live region says where it went.
import { type DragEvent, type KeyboardEvent, useState } from "react";
import { t } from "@/lib/i18n";

export function moveItem<T>(items: T[], from: number, to: number): T[] {
  if (to < 0 || to >= items.length || from === to) return items;
  const next = [...items];
  const [x] = next.splice(from, 1);
  next.splice(to, 0, x);
  return next;
}

export function useReorder<T>(
  items: T[],
  onChange: (next: T[]) => void,
  axis: "y" | "x" = "y",
) {
  const [drag, setDrag] = useState<number | null>(null);
  const [over, setOver] = useState<number | null>(null);
  const [said, setSaid] = useState("");
  const move = (from: number, to: number, root?: Element | null) => {
    const next = moveItem(items, from, to);
    if (next === items) return;
    onChange(next);
    setSaid(t("widgets.moved", { n: to + 1, total: items.length }));
    if (root)
      requestAnimationFrame(() =>
        root.querySelectorAll<HTMLElement>("[data-reorder-handle]")[to]?.focus(),
      );
  };
  const end = () => {
    setDrag(null);
    setOver(null);
  };
  return {
    /** props of each item's root (a drop target) */
    item: (i: number) => ({
      "data-reorder-item": "",
      "data-dragging": drag === i ? "" : undefined,
      "data-over": over === i && drag !== null && drag !== i ? "" : undefined,
      onDragOver: (e: DragEvent) => {
        if (drag === null) return;
        e.preventDefault();
        setOver(i);
      },
      onDrop: (e: DragEvent) => {
        e.preventDefault();
        if (drag !== null) move(drag, i);
        end();
      },
    }),
    /** props of an item's handle (draggable, focusable, arrow keys move) */
    handle: (i: number) => ({
      "data-reorder-handle": "",
      draggable: true,
      "aria-keyshortcuts": axis === "y" ? "ArrowUp ArrowDown" : "ArrowLeft ArrowRight",
      onDragStart: (e: DragEvent<HTMLElement>) => {
        setDrag(i);
        e.dataTransfer.effectAllowed = "move";
        e.dataTransfer.setData("text/plain", String(i));
        const row = e.currentTarget.closest("[data-reorder-item]");
        if (row) e.dataTransfer.setDragImage(row, 12, 12);
      },
      onDragEnd: end,
      onKeyDown: (e: KeyboardEvent<HTMLElement>) => {
        const by =
          e.key === (axis === "y" ? "ArrowUp" : "ArrowLeft")
            ? -1
            : e.key === (axis === "y" ? "ArrowDown" : "ArrowRight")
              ? 1
              : 0;
        if (!by) return;
        e.preventDefault();
        move(i, i + by, e.currentTarget.closest("[data-reorder]"));
      },
    }),
    /** a polite live region announcing the last keyboard move */
    status: (
      <span role="status" className="sr-only">
        {said}
      </span>
    ),
  };
}
