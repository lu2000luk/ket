// The house table (DESIGN.md "Tables"): sticky header, 36 px rows with a density toggle (28 px compact), hover
// highlight, keyboard row focus (j/k or arrows, Enter opens, Home/End), a readable first column, numbers
// right-aligned with tabular figures and the unit in the header, truncation with a tooltip (never numbers),
// column visibility, and loading (shaped, after 200 ms) and empty rows. Column choices and density persist per
// grid in `ket:grid:<id>` (08 §2.8 allowed keys).
import { Columns3, Rows3, Rows4 } from "lucide-react";
import { Fragment, type KeyboardEvent, type ReactNode, useEffect, useRef, useState } from "react";
import { useDelayed } from "@/components/states";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuCheckboxItem,
  MenuGroup,
  MenuGroupLabel,
  MenuPopup,
  MenuTrigger,
} from "@/components/ui/menu";
import { Skeleton } from "@/components/ui/skeleton";
import { ChromeTips } from "@/components/ui/tooltip";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export interface Column<T> {
  id: string;
  header: ReactNode;
  /** the name in the column menu when `header` is not plain text */
  label?: string;
  cell: (row: T) => ReactNode;
  /** right-aligned, tabular figures, never truncated */
  numeric?: boolean;
  /** shown in the header after the name, e.g. "ms" */
  unit?: string;
  /** a hover title for a truncated cell */
  title?: (row: T) => string | undefined;
  /** default true; the first column is never hideable */
  hideable?: boolean;
  defaultHidden?: boolean;
  /** width or min-width classes for the column cells */
  className?: string;
  /** pinned to the end edge while the grid scrolls sideways (row actions stay reachable on narrow screens) */
  sticky?: boolean;
}

type Density = "comfortable" | "compact";
interface Saved {
  hidden?: string[];
  density?: Density;
}

/** The saved choices for a grid; anything malformed in storage (another version, a hand edit) is dropped. */
export function load(id: string | undefined): Saved {
  if (!id) return {};
  let v: unknown;
  try {
    v = JSON.parse(localStorage.getItem(`ket:grid:${id}`) ?? "{}");
  } catch {
    return {};
  }
  if (typeof v !== "object" || v === null) return {};
  const { hidden, density } = v as Record<string, unknown>;
  return {
    ...(Array.isArray(hidden) && hidden.every((h) => typeof h === "string") ? { hidden } : {}),
    ...(density === "compact" || density === "comfortable" ? { density } : {}),
  };
}

function save(id: string | undefined, v: Saved) {
  if (!id) return;
  try {
    localStorage.setItem(`ket:grid:${id}`, JSON.stringify(v));
  } catch {
    // storage blocked: the choice lasts for this page only
  }
}

/** Next focused row index for a key, or null when the key is not a row-navigation key. */
export function nextRow(key: string, current: number, count: number): number | null {
  if (count === 0) return null;
  switch (key) {
    case "j":
    case "ArrowDown":
      return Math.min(count - 1, current + 1);
    case "k":
    case "ArrowUp":
      return Math.max(0, current - 1);
    case "Home":
      return 0;
    case "End":
      return count - 1;
    default:
      return null;
  }
}

export function DataGrid<T>({
  id,
  label,
  columns,
  rows,
  rowKey,
  onOpen,
  loading,
  empty,
  toolbar,
  footer,
  maxHeight,
  controls = true,
  lines = 1,
  group,
  className,
}: {
  /** persists column visibility and density in `ket:grid:<id>` */
  id?: string;
  /** the accessible name of the table */
  label: string;
  columns: Column<T>[];
  rows: T[] | undefined;
  rowKey: (row: T) => string;
  /** row click / Enter: open the row (drawer or detail page) */
  onOpen?: (row: T) => void;
  loading?: boolean;
  /** shown in place of rows when there are none (an EmptyState) */
  empty?: ReactNode;
  /** filters and actions, left of the density and column controls */
  toolbar?: ReactNode;
  /** under the table (load more, totals) */
  footer?: ReactNode;
  /** a CSS height for the scroll area (the header sticks inside it) */
  maxHeight?: string;
  /** false hides the density and column controls (small widgets); with no toolbar the row goes too */
  controls?: boolean;
  /** 2 for rows with a secondary line (48 high, see `TwoLine`); never 3 */
  lines?: 1 | 2;
  /** a group label per row: a header row goes before each run of rows with a new label (sort rows by it) */
  group?: (row: T) => string;
  className?: string;
}) {
  const [saved, setSaved] = useState<Saved>(() => load(id));
  const hidden = new Set(saved.hidden ?? columns.filter((c) => c.defaultHidden).map((c) => c.id));
  const density: Density = saved.density ?? "comfortable";
  const update = (v: Saved) => {
    const next = { ...saved, ...v };
    setSaved(next);
    save(id, next);
  };
  const shown = columns.filter((c, i) => i === 0 || !hidden.has(c.id));
  const list = rows ?? [];
  const [focus, setFocus] = useState(-1);
  const body = useRef<HTMLTableSectionElement>(null);
  const skeleton = useDelayed(!!loading && rows === undefined);

  // a refetch that shortens the list must not leave the focus past the end
  useEffect(() => {
    if (focus >= list.length) setFocus(list.length - 1);
  }, [list.length, focus]);

  const focusRow = (i: number) => {
    setFocus(i);
    body.current?.querySelectorAll<HTMLTableRowElement>("tr[data-row]")[i]?.focus();
  };

  const onKey = (e: KeyboardEvent<HTMLTableSectionElement>) => {
    // keys typed into a link, button or input inside a row are theirs
    if (!(e.target instanceof HTMLTableRowElement)) return;
    if (e.key === "Enter" && onOpen && focus >= 0 && list[focus]) {
      e.preventDefault();
      onOpen(list[focus]);
      return;
    }
    const n = nextRow(e.key, focus, list.length);
    if (n === null) return;
    e.preventDefault();
    focusRow(n);
  };

  const hideable = columns.filter((c, i) => i > 0 && c.hideable !== false);

  return (
    <div
      data-slot="data-grid"
      className={cn(
        "flex min-w-0 flex-col gap-2",
        density === "compact" && "density-compact",
        className,
      )}
    >
      {(controls || toolbar) && (
        <ChromeTips>
          <div className="flex min-w-0 flex-wrap items-center gap-2">
            <div className="flex min-w-0 flex-1 flex-wrap items-center gap-2">{toolbar}</div>
            {controls && (
              <>
                <Button
                  size="icon-sm"
                  variant="ghost"
                  aria-label={density === "compact" ? t("grid.comfortable") : t("grid.compact")}
                  title={density === "compact" ? t("grid.comfortable") : t("grid.compact")}
                  onClick={() =>
                    update({ density: density === "compact" ? "comfortable" : "compact" })
                  }
                >
                  {density === "compact" ? <Rows3 aria-hidden /> : <Rows4 aria-hidden />}
                </Button>
                {hideable.length > 0 && (
                  <Menu>
                    <MenuTrigger
                      render={
                        <Button
                          size="icon-sm"
                          variant="ghost"
                          aria-label={t("grid.columns")}
                          title={t("grid.columns")}
                        />
                      }
                    >
                      <Columns3 aria-hidden />
                    </MenuTrigger>
                    <MenuPopup align="end">
                      <MenuGroup>
                        <MenuGroupLabel>{t("grid.columns")}</MenuGroupLabel>
                        {hideable.map((c) => (
                          <MenuCheckboxItem
                            key={c.id}
                            checked={!hidden.has(c.id)}
                            onCheckedChange={(on) => {
                              const h = new Set(hidden);
                              on ? h.delete(c.id) : h.add(c.id);
                              update({ hidden: [...h] });
                            }}
                          >
                            {c.label ?? (typeof c.header === "string" ? c.header : c.id)}
                          </MenuCheckboxItem>
                        ))}
                      </MenuGroup>
                    </MenuPopup>
                  </Menu>
                )}
              </>
            )}
          </div>
        </ChromeTips>
      )}
      <div
        data-slot="grid-scroll"
        className="min-w-0 overflow-auto rounded-xl border bg-card"
        style={maxHeight ? { maxHeight } : undefined}
      >
        <table aria-label={label} className="w-full border-collapse text-body">
          <thead>
            <tr>
              {shown.map((c) => (
                <th
                  key={c.id}
                  scope="col"
                  className={cn(
                    "sticky top-0 z-10 h-8 whitespace-nowrap border-b bg-muted px-3 font-medium text-meta text-muted-foreground first:ps-4 last:pe-4",
                    c.numeric ? "text-end" : "text-start",
                    c === shown[0] && "min-w-48",
                    c.sticky && "end-0 z-20",
                    c.className,
                  )}
                >
                  {c.header}
                  {c.unit && <span className="ms-1 font-normal opacity-80">({c.unit})</span>}
                </th>
              ))}
            </tr>
          </thead>
          <tbody ref={body} onKeyDown={onKey}>
            {rows === undefined && loading ? (
              skeleton &&
              Array.from({ length: 6 }, (_, i) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: placeholder rows
                <tr key={i} aria-hidden className="border-b last:border-0">
                  {shown.map((c, j) => (
                    <td key={c.id} className={cn("h-(--row-h) px-3", c.className)}>
                      <Skeleton
                        className={cn(
                          "h-3.5",
                          c.numeric ? "ms-auto w-12" : j === 0 ? "w-3/5" : "w-2/5",
                        )}
                      />
                    </td>
                  ))}
                </tr>
              ))
            ) : rows === undefined ? null : list.length === 0 ? (
              // rows undefined without loading is a caller bug (a failed query): no "empty" claim
              <tr>
                <td colSpan={shown.length} className="p-0">
                  {empty ?? (
                    <p className="px-3 py-8 text-center text-muted-foreground">{t("grid.empty")}</p>
                  )}
                </td>
              </tr>
            ) : (
              list.map((row, i) => (
                <Fragment key={rowKey(row)}>
                  {group && (i === 0 || group(list[i - 1] as T) !== group(row)) && (
                    <tr data-slot="grid-group" className="border-b">
                      <th
                        scope="colgroup"
                        colSpan={shown.length}
                        className="h-8 bg-muted/50 px-3 text-start font-medium text-meta text-muted-foreground first:ps-4"
                      >
                        {group(row)}
                      </th>
                    </tr>
                  )}
                  <tr
                    data-row
                    data-focused={i === focus || undefined}
                    tabIndex={i === Math.max(focus, 0) ? 0 : -1}
                    onFocus={() => setFocus(i)}
                    onClick={(e) => {
                      // clicks on links and buttons inside a row do their own thing, and so do clicks in a
                      // portaled layer opened from the row (a row menu's items bubble here through React)
                      if (!e.currentTarget.contains(e.target as Node)) return;
                      if (
                        (e.target as HTMLElement).closest(
                          "a, button, input, label, [role=checkbox], [role=switch]",
                        )
                      )
                        return;
                      onOpen?.(row);
                    }}
                    className={cn(
                      // instant hover (no transition); the focus ring is inset
                      "border-b outline-none last:border-0 hover:bg-muted focus-visible:bg-muted focus-visible:outline-2 focus-visible:outline-ring focus-visible:-outline-offset-2",
                      onOpen && "cursor-pointer",
                    )}
                  >
                    {shown.map((c, j) => {
                      const title = c.title?.(row);
                      return (
                        <td
                          key={c.id}
                          title={title}
                          data-numeric={c.numeric || undefined}
                          className={cn(
                            "px-3 first:ps-4 last:pe-4",
                            lines === 2 ? "h-12" : "h-(--row-h)",
                            c.numeric
                              ? "whitespace-nowrap text-end tabular-nums"
                              : j === 0
                                ? // the name column takes the free width and truncates inside it
                                  "w-full min-w-48 max-w-0 truncate font-medium"
                                : "max-w-80 truncate",
                            c.sticky &&
                              "sticky end-0 bg-card [tr:hover>&]:bg-muted [tr:focus-visible>&]:bg-muted",
                            c.className,
                          )}
                        >
                          {c.cell(row)}
                        </td>
                      );
                    })}
                  </tr>
                </Fragment>
              ))
            )}
          </tbody>
        </table>
      </div>
      {footer}
    </div>
  );
}

/** A cell value that truncates with the full text on hover (never for numbers). */
export function Truncate({ children, title }: { children: ReactNode; title?: string }) {
  return (
    <span
      className="block min-w-0 truncate"
      title={title ?? (typeof children === "string" ? children : undefined)}
    >
      {children}
    </span>
  );
}

/** A two-line cell (DataGrid `lines={2}`): 13/20 primary, 12/16 muted secondary, each truncated. */
export function TwoLine({ primary, secondary }: { primary: ReactNode; secondary?: ReactNode }) {
  return (
    <span className="flex min-w-0 flex-col gap-0.5">
      <Truncate>{primary}</Truncate>
      {secondary != null && (
        <span className="truncate font-normal text-meta text-muted-foreground">{secondary}</span>
      )}
    </span>
  );
}
