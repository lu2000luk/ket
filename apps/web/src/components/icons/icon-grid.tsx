// The icon picker's grid (owner item 3n): sections of 32px cells, virtualized by row, with a filter input that keeps
// focus (the combobox pattern: arrows move the active cell, Enter picks, Esc closes the popover) and an optional
// category bar at the bottom that jumps to a section and marks the one in view.
import { useVirtualizer } from "@tanstack/react-virtual";
import { type LucideIcon, Search } from "lucide-react";
import { type ReactNode, useEffect, useId, useMemo, useRef, useState } from "react";
import { Input } from "@/components/ui/input";
import { Tip } from "@/components/ui/tooltip";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { gridRows, moveIn, type Section } from "./picker-model";

export const COLS = 12;
const CELL = 32;
const HEAD = 28;

export interface GridSection<C> extends Section<C> {
  /** the category bar's icon (sections without one are not in the bar) */
  icon?: LucideIcon;
}

export function IconGrid<C>({
  sections,
  query,
  onQuery,
  cellKey,
  cellLabel,
  renderCell,
  onPick,
  tools,
  label,
  bar = true,
}: {
  sections: GridSection<C>[];
  query: string;
  onQuery: (q: string) => void;
  cellKey: (c: C) => string;
  cellLabel: (c: C) => string;
  renderCell: (c: C) => ReactNode;
  onPick: (c: C) => void;
  /** buttons right of the filter (random, skin tone, color) */
  tools?: ReactNode;
  label: string;
  /** show the category bar (hidden while filtering) */
  bar?: boolean;
}) {
  const id = useId();
  const scroller = useRef<HTMLDivElement>(null);
  const rows = useMemo(() => gridRows(sections, COLS), [sections]);
  const flat = useMemo(() => sections.flatMap((s) => s.cells), [sections]);
  const [active, setActive] = useState(-1);
  // a new filter or data set starts over at the top, the first match active while filtering
  // biome-ignore lint/correctness/useExhaustiveDependencies: reset on a new cell list only
  useEffect(() => {
    setActive(query.trim() && flat.length > 0 ? 0 : -1);
    scroller.current?.scrollTo({ top: 0 });
  }, [flat]);

  const v = useVirtualizer({
    count: rows.length,
    getScrollElement: () => scroller.current,
    estimateSize: (i) => (rows[i].kind === "head" ? HEAD : CELL),
    overscan: 6,
    // happy-dom (tests) measures nothing: render a first screen anyway
    initialRect: { width: COLS * CELL, height: 288 },
  });

  const rowOf = (cell: number) =>
    rows.findIndex((r) => r.kind === "cells" && cell >= r.start && cell < r.start + r.cells.length);
  const go = (cell: number) => {
    setActive(cell);
    if (cell >= 0) v.scrollToIndex(rowOf(cell), { align: "auto" });
  };
  const onKey = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === "Enter") {
      if (active >= 0 && flat[active]) {
        e.preventDefault();
        onPick(flat[active]);
      }
      return;
    }
    // Left/Right move the caret until a cell is active
    if ((e.key === "ArrowLeft" || e.key === "ArrowRight") && active < 0) return;
    if ((e.key === "Home" || e.key === "End") && active < 0) return;
    const next = moveIn(rows, active, e.key, flat.length);
    if (next === -1 && e.key !== "ArrowUp") return;
    e.preventDefault();
    go(next);
  };

  const measured = v.getVirtualItems();
  // an unmeasured scroll box (as in tests) has no window yet: show the first rows meanwhile
  const items =
    measured.length > 0 ? measured : firstRows(rows.length, (i) => v.options.estimateSize(i));
  const first = items.find((i) => (i.end ?? 0) > (v.scrollOffset ?? 0) + 1) ?? items[0];
  const inView = first ? rows[first.index]?.section : 0;
  const barSections = sections
    .map((s, i) => ({ s, i }))
    .filter(({ s }) => s.icon && s.cells.length > 0);
  const activeId = active >= 0 ? `${id}-c${active}` : undefined;

  return (
    <div className="flex min-h-0 flex-col">
      <div className="flex items-center gap-1.5 px-2 pb-2">
        <div className="relative min-w-0 flex-1">
          <Search
            aria-hidden
            className="-translate-y-1/2 pointer-events-none absolute start-2.5 top-1/2 z-10 size-4 text-muted-foreground"
          />
          <Input
            nativeInput
            autoFocus
            role="combobox"
            aria-expanded
            aria-controls={`${id}-grid`}
            aria-activedescendant={activeId}
            aria-autocomplete="list"
            aria-label={label}
            placeholder={t("icons.filter")}
            value={query}
            onChange={(e) => onQuery(e.target.value)}
            onKeyDown={onKey}
            className="[&_input]:ps-8"
          />
        </div>
        {tools}
      </div>
      <div
        ref={scroller}
        className="h-72 overflow-y-auto overscroll-contain px-2 [scrollbar-gutter:stable]"
      >
        {flat.length === 0 ? (
          <p className="px-1 py-6 text-center text-muted-foreground text-sm">
            {t("icons.no_results")}
          </p>
        ) : (
          <div
            id={`${id}-grid`}
            role="listbox"
            aria-label={label}
            className="relative w-full"
            style={{ height: v.getTotalSize() }}
          >
            {items.map((it) => {
              const row = rows[it.index];
              return (
                <div
                  key={it.key}
                  className="absolute inset-x-0 top-0"
                  style={{ transform: `translateY(${it.start}px)`, height: it.size }}
                >
                  {row.kind === "head" ? (
                    <div
                      role="presentation"
                      className="flex h-7 items-end px-1 pb-1 font-medium text-muted-foreground text-xs"
                    >
                      {row.label}
                    </div>
                  ) : (
                    <div role="presentation" className="grid grid-cols-12">
                      {row.cells.map((c, j) => {
                        const n = row.start + j;
                        return (
                          // biome-ignore lint/a11y/useKeyWithClickEvents: keys go through the filter input (combobox pattern)
                          <div
                            key={cellKey(c)}
                            id={`${id}-c${n}`}
                            role="option"
                            aria-selected={n === active}
                            aria-label={cellLabel(c)}
                            tabIndex={-1}
                            onPointerMove={() => n !== active && setActive(n)}
                            // keep the filter focused: a click picks without moving focus
                            onMouseDown={(e) => e.preventDefault()}
                            onClick={() => onPick(c)}
                            className={cn(
                              "flex size-8 cursor-default items-center justify-center rounded-md",
                              n === active && "bg-accent",
                            )}
                          >
                            {renderCell(c)}
                          </div>
                        );
                      })}
                    </div>
                  )}
                </div>
              );
            })}
          </div>
        )}
      </div>
      {bar && barSections.length > 1 && (
        <div
          role="toolbar"
          aria-label={t("icons.picker")}
          className="flex items-center justify-between gap-0.5 border-t px-2 py-1.5"
        >
          {barSections.map(({ s, i }) => {
            const Icon = s.icon as LucideIcon;
            return (
              <Tip key={s.id} label={s.label}>
                <button
                  type="button"
                  aria-label={s.label}
                  aria-pressed={inView === i}
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() =>
                    v.scrollToIndex(
                      rows.findIndex((r) => r.section === i),
                      { align: "start" },
                    )
                  }
                  className="flex size-7 items-center justify-center rounded-md text-muted-foreground outline-none hover:bg-accent hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring aria-pressed:bg-accent aria-pressed:text-foreground"
                >
                  <Icon aria-hidden className="size-4" />
                </button>
              </Tip>
            );
          })}
        </div>
      )}
    </div>
  );
}

function firstRows(count: number, size: (i: number) => number, n = 12) {
  let start = 0;
  return Array.from({ length: Math.min(count, n) }, (_, index) => {
    const it = { key: index, index, start, size: size(index), end: start + size(index), lane: 0 };
    start = it.end;
    return it;
  });
}
