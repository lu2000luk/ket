// The house table (DESIGN.md "Tables"): sticky header, 36 px rows with a density toggle (28 px compact), hover
// highlight, keyboard row focus (j/k or arrows, Enter opens, Home/End), a readable first column, numbers
// right-aligned with tabular figures and the unit in the header, truncation with a tooltip (never numbers),
// column visibility, and loading (shaped, after 200 ms) and empty rows. Column choices and density persist per
// grid in `ket:grid:<id>` (08 §2.8 allowed keys).
// `paging` (a list Op's infinite query, owner item 3f): rows load as the end scrolls into view, long lists render
// only the rows in view (`@tanstack/react-virtual`, measured row heights, spacer rows), loading rows sit at the end,
// and a status line says "Showing N of M" (the Op's `total`), "N loaded, more available" or "End of list". Classic
// pages (Previous / Next, `pageSize` rows) are a per-grid choice saved with the other choices.
// Row menu (DESIGN.md "Context menus"): right click, long press or the Menu key on a row, and its trailing "…", show
// one list: Open, the page's `rowActions`, then the row's link and ID.
import { useVirtualizer } from "@tanstack/react-virtual";
import {
  ArrowRight,
  BookOpen,
  ChevronLeft,
  ChevronRight,
  Columns3,
  Ellipsis,
  GalleryVerticalEnd,
  Rows3,
  Rows4,
} from "lucide-react";
import {
  Fragment,
  type KeyboardEvent,
  type ReactNode,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { useDelayed } from "@/components/states";
import {
  ActionItems,
  type ActionList,
  type At,
  actionGroups,
  ContextMenu,
  copyAction,
  linkActions,
  type MenuAction,
  useActionRunner,
} from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuCheckboxItem,
  MenuCreateHandle,
  MenuGroup,
  MenuGroupLabel,
  MenuPopup,
  MenuTrigger,
} from "@/components/ui/menu";
import { Skeleton } from "@/components/ui/skeleton";
import { ChromeTips } from "@/components/ui/tooltip";
import { formatNumber, t } from "@/lib/i18n";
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
type PagingMode = "scroll" | "pages";
interface Saved {
  hidden?: string[];
  density?: Density;
  paging?: PagingMode;
}

/**
 * A paged list for `DataGrid paging`: a list Op's infinite query (`useOpPages`, or `useInfiniteQuery` over
 * `limit`/`after` or an offset) passes as it is. The first page's `total`, when the Op counts its rows, gives
 * "Showing N of M"; `total` overrides it.
 */
export interface GridPaging {
  hasNextPage?: boolean;
  isFetchingNextPage?: boolean;
  /** a failed next page stops the auto-loading; "Load more" retries it */
  isFetchNextPageError?: boolean;
  fetchNextPage: () => unknown;
  data?: { pages: readonly unknown[] };
  total?: number | null;
}

/** The row count over every page, when the list knows it. */
export function pagingTotal(p: GridPaging | undefined): number | null {
  if (!p) return null;
  if (typeof p.total === "number") return p.total;
  const first = p.data?.pages[0] as { total?: unknown } | undefined;
  return typeof first?.total === "number" ? first.total : null;
}

/** The status line under a paged grid in scroll mode, or null when there is nothing worth saying. */
export function pagingStatus(
  loaded: number,
  total: number | null,
  more: boolean,
  pages: number,
): string | null {
  if (more)
    return total !== null
      ? t("grid.showing", { n: formatNumber(loaded), total: formatNumber(total) })
      : t("grid.loaded_more", { n: formatNumber(loaded) });
  // one complete page needs no footnote; after scrolling through several the end is confirmed
  if (pages <= 1) return null;
  return loaded === 1 ? t("grid.end_one") : t("grid.end", { n: formatNumber(loaded) });
}

// below this a plain table is cheaper than measuring, and keeps every row in the DOM for find-in-page
const VIRTUAL_MIN = 150;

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
  const { hidden, density, paging } = v as Record<string, unknown>;
  return {
    ...(Array.isArray(hidden) && hidden.every((h) => typeof h === "string") ? { hidden } : {}),
    ...(density === "compact" || density === "comfortable" ? { density } : {}),
    ...(paging === "scroll" || paging === "pages" ? { paging } : {}),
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

/** A Ket ID ("dsh_01J…"), as opposed to a row key made of a name or an index. */
const KET_ID = /^[a-z]{2,8}_[0-9A-Za-z]{6,}$/;

// cells scrolled under a pinned one fade out instead of being cut
const PINNED =
  "sticky before:pointer-events-none before:absolute before:inset-y-0 before:-start-3 before:w-3 before:bg-inherit before:mask-l-from-0% rtl:before:mask-l-from-100% rtl:before:mask-r-from-0%";
const MENU_CELL = cn(PINNED, "end-0 w-10 min-w-10 max-w-10 px-1 text-end last:pe-2");

export function DataGrid<T>({
  id,
  label,
  columns,
  rows,
  rowKey,
  onOpen,
  canOpen,
  rowActions,
  rowActionsLabel,
  rowId,
  loading,
  empty,
  toolbar,
  footer,
  maxHeight,
  controls = true,
  lines = 1,
  group,
  className,
  paging,
  pageSize = 50,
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
  /** false for a row that does not open: no Open in its menu, no pointer cursor, no Enter (default: every row) */
  canOpen?: (row: T) => boolean;
  /** the page's own actions on a row, most used first; the grid adds Open, the row's link and its ID around them */
  rowActions?: (row: T) => ActionList;
  /** the accessible name of a row's "…" (default: "More actions" and the first cell) */
  rowActionsLabel?: (row: T) => string;
  /** the ID to copy from the row's menu (default: `rowKey` when it is a Ket ID) */
  rowId?: (row: T) => string | undefined;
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
  /** a paged list (see `GridPaging`): infinite scroll or classic pages, loading rows, the count line */
  paging?: GridPaging;
  /** rows per page in classic pagination */
  pageSize?: number;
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
  const all = rows ?? [];
  const mode: PagingMode | null = paging ? (saved.paging ?? "scroll") : null;
  const total = pagingTotal(paging);
  const more = !!paging?.hasNextPage;
  const fetching = !!paging?.isFetchingNextPage;
  const failed = !!paging?.isFetchNextPageError;
  const fetchNext = paging?.fetchNextPage;
  const pageCount = paging?.data?.pages.length ?? 0;

  // classic pages: a window of `pageSize` rows over the loaded ones, fetching on when it runs past them
  const [page, setPage] = useState(0);
  const firstPage = paging?.data?.pages[0];
  // a new first page (another filter or search) starts over at page 1; an equal refetch keeps its identity
  // biome-ignore lint/correctness/useExhaustiveDependencies: reset on a new first page only
  useEffect(() => setPage(0), [firstPage]);
  const start = mode === "pages" ? page * pageSize : 0;
  const list = mode === "pages" ? all.slice(start, start + pageSize) : all;
  const pageShort = mode === "pages" && all.length < start + pageSize;
  useEffect(() => {
    if (pageShort && more && !fetching && !failed) fetchNext?.();
  }, [pageShort, more, fetching, failed, fetchNext]);

  const [focus, setFocus] = useState(-1);
  const body = useRef<HTMLTableSectionElement>(null);
  const scroller = useRef<HTMLDivElement>(null);
  const sentinel = useRef<HTMLDivElement>(null);
  const skeleton = useDelayed(!!loading && rows === undefined);

  // long lists render only the rows in view; the grid scrolls inside `maxHeight` or with the page (`#main`)
  const rowPx = lines === 2 ? 48 : density === "compact" ? 28 : 36;
  const windowed = mode !== "pages" && !group && list.length > VIRTUAL_MIN;
  const scrollParent = () =>
    maxHeight
      ? scroller.current
      : ((scroller.current?.closest("#main") as HTMLElement | null) ??
        (document.scrollingElement as HTMLElement | null));
  const [margin, setMargin] = useState(0);
  // the rows' offset inside the scrolling box, so the window knows which rows are in view
  useLayoutEffect(() => {
    if (!windowed) return;
    const el = scrollParent();
    const b = body.current;
    if (!el || !b) return;
    const m = b.getBoundingClientRect().top - el.getBoundingClientRect().top + el.scrollTop;
    if (Math.abs(m - margin) > 1) setMargin(m);
  });
  const v = useVirtualizer({
    count: windowed ? list.length : 0,
    getScrollElement: scrollParent,
    estimateSize: () => rowPx,
    // real heights (borders, a wrapping cell); an unlaid-out row (0 high, as in tests) keeps the estimate
    measureElement: (el) => Math.round(el.getBoundingClientRect().height) || rowPx,
    overscan: 12,
    // a first window before the scroll box is measured (and where it never is, as in tests)
    initialRect: { width: 0, height: 800 },
    scrollMargin: margin,
    getItemKey: (i) => (list[i] === undefined ? i : rowKey(list[i] as T)),
  });
  // an unmeasured (hidden, zero-height) scroll box has no window yet: show the first rows meanwhile
  const measured = windowed ? v.getVirtualItems() : [];
  const items = measured.length > 0 ? measured : null;
  const indexes = items
    ? items.map((it) => it.index)
    : list.slice(0, windowed ? 50 : list.length).map((_, i) => i);
  // the roving tab stop: the focused row when it is rendered, else the first rendered row
  const tabStop = indexes.includes(focus) ? focus : (indexes[0] ?? 0);
  const padTop = items?.[0] ? items[0].start - margin : 0;
  const lastItem = items?.[items.length - 1];
  const padBottom = lastItem ? v.getTotalSize() - (lastItem.end - margin) : 0;

  // infinite scroll: the next page loads as the end of the grid nears the viewport
  // biome-ignore lint/correctness/useExhaustiveDependencies: re-observe after each page (a short page may leave the end in view)
  useEffect(() => {
    const el = sentinel.current;
    if (
      mode !== "scroll" ||
      !more ||
      fetching ||
      failed ||
      !el ||
      typeof IntersectionObserver === "undefined"
    )
      return;
    const io = new IntersectionObserver(
      (entries) => {
        if (entries.some((e) => e.isIntersecting)) fetchNext?.();
      },
      { root: maxHeight ? scroller.current : null, rootMargin: "0px 0px 480px 0px" },
    );
    io.observe(el);
    return () => io.disconnect();
  }, [mode, more, fetching, failed, fetchNext, maxHeight, all.length]);

  // a refetch that shortens the list must not leave the focus past the end
  useEffect(() => {
    if (focus >= list.length) setFocus(list.length - 1);
  }, [list.length, focus]);

  const focusRow = (i: number) => {
    setFocus(i);
    const el = () => body.current?.querySelector<HTMLTableRowElement>(`tr[data-index="${i}"]`);
    const row = el();
    if (row) return row.focus();
    // a windowed row out of view: bring it in, then focus it
    v.scrollToIndex(i);
    requestAnimationFrame(() => el()?.focus());
  };

  const uid = useId();
  const idOf = rowId ?? ((row: T) => (KET_ID.test(rowKey(row)) ? rowKey(row) : undefined));
  const opens = (row: T) => !!onOpen && (canOpen?.(row) ?? true);
  const hasMenu = !!rowActions || !!onOpen || (list.length > 0 && !!idOf(list[0]));
  const cols = shown.length + (hasMenu ? 1 : 0);
  const [run, confirm] = useActionRunner();
  const [menus] = useState(() => MenuCreateHandle<string>());
  // the row whose menu is open keeps its hover fill under it
  const [menuRow, setMenuRow] = useState<string | null>(null);
  /** A row's whole menu. `from` is what was clicked: a link in it wins over the row's own. */
  const actionsOf = (row: T, from?: Element | null): ActionList => {
    // a page's own "open" (often "Edit") is what Enter and a click on the row do
    const own = (rowActions?.(row) ?? []).map((a) =>
      opens(row) && a && typeof a === "object" && "id" in a && a.id === "open"
        ? { shortcut: "↵", ...a }
        : a,
    );
    const ids = new Set(own.map((a) => (a && typeof a === "object" && "id" in a ? a.id : null)));
    const el = body.current?.querySelector(`tr[data-index="${list.indexOf(row)}"]`);
    const href = (from?.closest("a[href]") ?? el?.querySelector("a[href]"))?.getAttribute("href");
    const [newTab, copyLink] = href ? linkActions(href) : [];
    const rid = idOf(row);
    const open: MenuAction | false = opens(row) && {
      id: "open",
      label: t("menu.open"),
      icon: <ArrowRight aria-hidden />,
      shortcut: "↵",
      onSelect: () => onOpen?.(row),
    };
    const builtIn = (...items: (MenuAction | false | undefined)[]) =>
      items.filter((a) => a && !ids.has(a.id));
    return [
      ...builtIn(open, newTab),
      "separator",
      ...own,
      "separator",
      ...builtIn(copyLink, !!rid && copyAction("copy-id", t("menu.copy_id"), rid)),
    ];
  };
  const actionsAt = ({ target }: At): ActionList => {
    const i = target.closest("tr[data-row]")?.getAttribute("data-index");
    const row = i == null ? undefined : list[Number(i)];
    return row === undefined ? [] : actionsOf(row, target);
  };

  const onKey = (e: KeyboardEvent<HTMLTableSectionElement>) => {
    // keys typed into a link, button or input inside a row are theirs
    if (!(e.target instanceof HTMLTableRowElement)) return;
    if (e.key === "Enter" && onOpen && focus >= 0 && list[focus]) {
      e.preventDefault();
      if (opens(list[focus])) onOpen(list[focus]);
      return;
    }
    const n = nextRow(e.key, focus, list.length);
    if (n === null) return;
    e.preventDefault();
    focusRow(n);
  };

  const hideable = columns.filter((c, i) => i > 0 && c.hideable !== false);
  const loadingRows = (n: number) =>
    Array.from({ length: n }, (_, i) => (
      <tr
        // biome-ignore lint/suspicious/noArrayIndexKey: placeholder rows
        key={`loading-${i}`}
        aria-hidden
        data-slot="grid-loading"
        className="border-b last:border-0"
      >
        {shown.map((c, j) => (
          <td key={c.id} className={cn("px-3", lines === 2 ? "h-12" : "h-(--row-h)", c.className)}>
            <Skeleton
              className={cn(
                "h-3.5",
                c.numeric ? "ms-auto w-12" : j === 0 ? "w-3/5" : "w-2/5",
                // a fast answer never flashes bars; the rows hold their place from the start
                rows === undefined && !skeleton && "invisible",
              )}
            />
          </td>
        ))}
        {hasMenu && <td className={MENU_CELL} />}
      </tr>
    ));
  const spacer = (h: number, key: string) =>
    h > 0 && (
      <tr key={key} aria-hidden data-slot="grid-spacer" style={{ height: h }}>
        <td colSpan={cols} className="p-0" />
      </tr>
    );

  const status =
    mode === "scroll"
      ? failed
        ? t("grid.load_failed")
        : pagingStatus(all.length, total, more, pageCount)
      : null;
  const lastPage =
    total !== null ? start + pageSize >= total : !more && start + pageSize >= all.length;
  const rangeFrom = all.length === 0 ? 0 : start + 1;
  const rangeTo = Math.min(start + pageSize, total ?? all.length);

  return (
    <div
      data-slot="data-grid"
      aria-busy={(rows === undefined && !!loading) || undefined}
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
                {paging && (
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={mode === "pages" ? t("grid.infinite_scroll") : t("grid.show_pages")}
                    title={mode === "pages" ? t("grid.infinite_scroll") : t("grid.show_pages")}
                    onClick={() => update({ paging: mode === "pages" ? "scroll" : "pages" })}
                  >
                    {mode === "pages" ? (
                      <GalleryVerticalEnd aria-hidden />
                    ) : (
                      <BookOpen aria-hidden />
                    )}
                  </Button>
                )}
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
        ref={scroller}
        data-slot="grid-scroll"
        className="min-w-0 overflow-auto rounded-xl border bg-card"
        style={maxHeight ? { maxHeight } : undefined}
      >
        <table
          aria-label={label}
          aria-rowcount={
            total !== null ? total + 1 : windowed || mode === "pages" ? all.length + 1 : undefined
          }
          className="w-full border-collapse text-body"
        >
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
                    c.sticky && (hasMenu ? "end-10 z-20" : "end-0 z-20"),
                    c.className,
                  )}
                >
                  {c.header}
                  {c.unit && <span className="ms-1 font-normal opacity-80">({c.unit})</span>}
                </th>
              ))}
              {hasMenu && <td className={cn("top-0 z-20 h-8 border-b bg-muted p-0", MENU_CELL)} />}
            </tr>
          </thead>
          <ContextMenu
            actions={hasMenu ? actionsAt : []}
            onOpenChange={(a) => {
              const tr = a?.target.closest<HTMLTableRowElement>("tr[data-row]");
              // focus comes back to the row when the menu closes, not to the top of the page
              if (tr && !tr.contains(document.activeElement)) tr.focus({ preventScroll: true });
              setMenuRow(tr?.dataset.key ?? null);
            }}
            render={<tbody ref={body} onKeyDown={onKey} />}
          >
            {rows === undefined && loading ? (
              loadingRows(6)
            ) : rows === undefined ? null : list.length === 0 && !(pageShort && more) ? (
              // rows undefined without loading is a caller bug (a failed query): no "empty" claim
              <tr>
                <td colSpan={cols} className="p-0">
                  {empty ?? (
                    <p className="px-3 py-8 text-center text-muted-foreground">{t("grid.empty")}</p>
                  )}
                </td>
              </tr>
            ) : (
              <>
                {spacer(padTop, "pad-top")}
                {indexes.map((i) => {
                  const row = list[i] as T;
                  const own = rowActions ? actionGroups(rowActions(row)).length > 0 : false;
                  return (
                    <Fragment key={rowKey(row)}>
                      {group && (i === 0 || group(list[i - 1] as T) !== group(row)) && (
                        <tr data-slot="grid-group" className="border-b">
                          <th
                            scope="colgroup"
                            colSpan={cols}
                            className="h-8 bg-muted/50 px-3 text-start font-medium text-meta text-muted-foreground first:ps-4"
                          >
                            {group(row)}
                          </th>
                        </tr>
                      )}
                      <tr
                        data-row
                        data-index={i}
                        data-key={rowKey(row)}
                        aria-rowindex={paging || windowed ? start + i + 2 : undefined}
                        data-focused={i === focus || undefined}
                        data-menu={menuRow === rowKey(row) || undefined}
                        ref={items ? v.measureElement : undefined}
                        tabIndex={i === tabStop ? 0 : -1}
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
                          if (opens(row)) onOpen?.(row);
                        }}
                        className={cn(
                          // instant hover (no transition); the focus ring is inset
                          "group/row border-b outline-none last:border-0 hover:bg-muted focus-visible:bg-muted data-menu:bg-muted focus-visible:outline-2 focus-visible:outline-ring focus-visible:-outline-offset-2",
                          opens(row) && "cursor-pointer",
                        )}
                      >
                        {shown.map((c, j) => {
                          const title = c.title?.(row);
                          return (
                            <td
                              key={c.id}
                              id={j === 0 && hasMenu ? `${uid}-${i}` : undefined}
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
                                c.sticky && [
                                  PINNED,
                                  "bg-card [tr:hover>&]:bg-muted [tr:focus-visible>&]:bg-muted",
                                  hasMenu ? "end-10" : "end-0",
                                ],
                                c.className,
                              )}
                            >
                              {c.cell(row)}
                            </td>
                          );
                        })}
                        {hasMenu && (
                          <td
                            className={cn(
                              // painted like the header's: text ends at one edge, and hover covers nothing more
                              "bg-card group-hover/row:bg-muted group-focus-visible/row:bg-muted group-data-menu/row:bg-muted",
                              MENU_CELL,
                            )}
                          >
                            {(own || opens(row) || !!idOf(row)) && (
                              <MenuTrigger
                                handle={menus}
                                payload={rowKey(row)}
                                id={`${uid}-${i}-menu`}
                                aria-label={rowActionsLabel?.(row) ?? t("page.more_actions")}
                                aria-labelledby={
                                  rowActionsLabel ? undefined : `${uid}-${i}-menu ${uid}-${i}`
                                }
                                render={
                                  <Button
                                    size="icon-xs"
                                    variant="ghost"
                                    tooltip={false}
                                    className={cn(
                                      // rows without actions of their own keep theirs quiet
                                      !own &&
                                        "opacity-0 focus-visible:opacity-100 group-hover/row:opacity-100 data-popup-open:opacity-100 pointer-coarse:opacity-100",
                                    )}
                                  />
                                }
                              >
                                <Ellipsis aria-hidden />
                              </MenuTrigger>
                            )}
                          </td>
                        )}
                      </tr>
                    </Fragment>
                  );
                })}
                {spacer(padBottom, "pad-bottom")}
                {mode === "scroll" && fetching && loadingRows(3)}
                {mode === "pages" &&
                  pageShort &&
                  more &&
                  !failed &&
                  loadingRows(Math.min(6, start + pageSize - all.length))}
              </>
            )}
          </ContextMenu>
        </table>
        {mode === "scroll" && more && <div ref={sentinel} aria-hidden className="h-px" />}
      </div>
      {/* one menu for every row's "…": the trigger's payload says whose */}
      <Menu handle={menus}>
        {({ payload }) => {
          const row = list.find((r) => rowKey(r) === payload);
          return (
            <MenuPopup align="end">
              {row !== undefined && <ActionItems actions={actionsOf(row)} run={run} />}
            </MenuPopup>
          );
        }}
      </Menu>
      {confirm}
      {mode === "scroll" && (status || more) && (
        <div
          data-slot="grid-status"
          className="flex min-h-7 items-center justify-between gap-3 ps-1 text-meta text-muted-foreground"
        >
          <span aria-live="polite" className="tabular-nums">
            {status}
          </span>
          {more && (
            // infinite scroll needs a pointer or a scroll; this is the keyboard's way to the next page
            <Button size="xs" variant="ghost" loading={fetching} onClick={() => fetchNext?.()}>
              {failed ? t("state.retry") : t("grid.load_more")}
            </Button>
          )}
        </div>
      )}
      {mode === "pages" && (all.length > 0 || more) && (
        <div
          data-slot="grid-pager"
          className="flex min-h-7 items-center justify-end gap-1 text-meta text-muted-foreground"
        >
          {failed && (
            <Button size="xs" variant="ghost" className="me-auto" onClick={() => fetchNext?.()}>
              {t("state.retry")}
            </Button>
          )}
          <span aria-live="polite" className="me-2 tabular-nums">
            {failed
              ? t("grid.load_failed")
              : total === null && more
                ? t("grid.range_more", {
                    from: formatNumber(rangeFrom),
                    to: formatNumber(rangeTo),
                    loaded: formatNumber(all.length),
                  })
                : t("grid.range", {
                    from: formatNumber(rangeFrom),
                    to: formatNumber(rangeTo),
                    total: formatNumber(total ?? all.length),
                  })}
          </span>
          <Button
            size="icon-xs"
            variant="ghost"
            aria-label={t("grid.prev_page")}
            title={t("grid.prev_page")}
            disabled={page === 0}
            onClick={() => setPage((p) => Math.max(0, p - 1))}
          >
            <ChevronLeft aria-hidden />
          </Button>
          <Button
            size="icon-xs"
            variant="ghost"
            aria-label={t("grid.next_page")}
            title={t("grid.next_page")}
            disabled={lastPage || pageShort}
            onClick={() => setPage((p) => p + 1)}
          >
            <ChevronRight aria-hidden />
          </Button>
        </div>
      )}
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
