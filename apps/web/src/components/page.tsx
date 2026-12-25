// The page contract (DESIGN.md "Layout"): every route renders <Page> with one <PageHeader> (title, description,
// actions, overflow menu, tabs, breadcrumb) and then <Section>s. Every page uses the full width (never a capped
// container); readable widths live inside: prose `max-w-prose`, forms a field grid. Padding 24 (16 below `lg`). Also the detail-page layout
// (`DetailLayout` + `FactsList`) and the builder layout (`BuilderLayout`).
import { Link, useLocation } from "@tanstack/react-router";
import { ChevronRight, Link2 } from "lucide-react";
import {
  type ComponentProps,
  createContext,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { EntityIcon, type EntityKind, type IconSpec } from "@/components/icons/entity-icon";
import {
  type ActionList,
  ActionMenu,
  actionGroups,
  ContextMenu,
  copyAction,
  linkUnder,
} from "@/components/ui/action-menu";
import { CopyValue } from "@/components/ui/copy-value";
import { NumberRoll } from "@/components/ui/number-roll";
import { SlidingIndicator } from "@/components/ui/segmented-control";
import { Skeleton } from "@/components/ui/skeleton";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

/** Set by the app shell: a page's breadcrumb goes to the top bar, so the path shows once (DESIGN.md "Page header"). */
export const PageCrumbs = createContext<((crumbs: Crumb[] | null) => void) | null>(null);

/**
 * Set by the app shell: the entity icon of the page (`EntityIconButton`), for its pin in the sidebar. The path it was
 * published for keeps one page's icon off the next page's pin during a navigation.
 */
export const PageIcon = createContext<
  ((entry: { path: string; icon: IconSpec | null } | null) => void) | null
>(null);

/**
 * How many first-run empty states (`EmptyState firstRun`) the page shows: while one does, the header's create action
 * (`HideWhenEmpty`) steps aside, so the page offers the same button once (DESIGN.md "States").
 */
const PageEmpty = createContext<{ count: number; add: (d: number) => void } | null>(null);

export function Page({ children, className }: { children: ReactNode; className?: string }) {
  const [count, setCount] = useState(0);
  const add = useCallback((d: number) => setCount((n) => n + d), []);
  const value = useMemo(() => ({ count, add }), [count, add]);
  return (
    <PageEmpty.Provider value={value}>
      <div
        data-slot="page"
        className={cn("shows-in-order flex w-full min-w-0 flex-col gap-6 p-4 lg:p-6", className)}
      >
        {children}
      </div>
    </PageEmpty.Provider>
  );
}

/** Registers a first-run empty state with its page while mounted. */
export function useFirstRunEmpty(on: boolean) {
  const add = useContext(PageEmpty)?.add;
  useEffect(() => {
    if (!on || !add) return;
    add(1);
    return () => add(-1);
  }, [on, add]);
}

/**
 * A header create action that steps aside while the page's list shows its first-run empty state (which has it). It
 * keeps its place: on a phone it is a row of the header, and the page below must not jump up when the list is empty.
 */
export function HideWhenEmpty({ children }: { children: ReactNode }) {
  const empty = (useContext(PageEmpty)?.count ?? 0) > 0;
  return (
    <div className="contents" style={empty ? { visibility: "hidden" } : undefined}>
      {children}
    </div>
  );
}

export interface Crumb {
  label: ReactNode;
  /** an entity's icon in front of the label (owner item 3n); `kind` draws its fallback */
  icon?: IconSpec | null;
  kind?: EntityKind;
  /** a built href; the last crumb (the current page) has none */
  href?: string;
  /** search params carried by the link (a list's filters, so "back" returns to the same view) */
  search?: object;
}

export interface PageTab {
  label: ReactNode;
  href: string;
  /** active only on this exact path (the index tab of a detail page) */
  exact?: boolean;
  count?: number;
}

export function PageHeader({
  title,
  icon,
  description,
  actions,
  overflow,
  tabs,
  breadcrumb,
  meta,
  children,
  className,
  loading = title === undefined,
}: {
  /** undefined: the object is still loading */
  title: ReactNode;
  /** an entity's icon left of the title block (`EntityIconButton`, 40 square) */
  icon?: ReactNode;
  /** live facts only (counts, status, the env/branch/currency shown, an id); never what the page is (DESIGN.md) */
  description?: ReactNode;
  /** at most one primary action (DESIGN.md checklist 1); the rest secondary or ghost; 32 high */
  actions?: ReactNode;
  /** the page's actions beyond the buttons: the trailing "…" and the header's context menu, "Copy link" at the end;
   * destructive and rare actions go here, never as loose red text */
  overflow?: ActionList;
  tabs?: PageTab[];
  /** the parents of this page below the env (e.g. Flags › checkout-v2); shown in the top bar inside the shell */
  breadcrumb?: Crumb[];
  /** a line of facts under the description (status, owner, times) */
  meta?: ReactNode;
  children?: ReactNode;
  className?: string;
  /** the facts of the header are still loading: it keeps their place (and its height of the last visit) */
  loading?: boolean;
}) {
  const setCrumbs = useContext(PageCrumbs);
  const latest = useRef(breadcrumb);
  latest.current = breadcrumb;
  const crumbKey = breadcrumb
    ?.map(
      (c) =>
        `${typeof c.label === "string" ? c.label : ""}|${c.href ?? ""}|${c.icon ? JSON.stringify(c.icon) : ""}`,
    )
    .join("/");
  useEffect(() => {
    if (!setCrumbs || crumbKey === undefined) return;
    setCrumbs(latest.current ?? null);
    return () => setCrumbs(null);
  }, [setCrumbs, crumbKey]);
  const menu: ActionList =
    actionGroups(overflow ?? []).length === 0
      ? []
      : [
          ...(overflow ?? []),
          "separator",
          {
            ...copyAction("copy-link", t("menu.copy_link"), () => window.location.href),
            icon: <Link2 aria-hidden />,
          },
        ];
  return (
    <header
      aria-busy={loading || undefined}
      className={cn("flex min-w-0 flex-col gap-4", className)}
    >
      {!setCrumbs && breadcrumb && breadcrumb.length > 0 && <Breadcrumb items={breadcrumb} />}
      <ContextMenu
        actions={menu}
        className="flex min-w-0 flex-wrap items-start justify-between gap-x-4 gap-y-3"
      >
        {/* basis: below ~20rem beside the actions the title block wraps the actions under it instead of squeezing */}
        <div className="flex min-w-0 flex-[1_1_20rem] items-start gap-3">
          {icon}
          <div className="flex min-w-0 flex-1 flex-col gap-1">
            <h1
              className={cn(
                "min-w-0 break-words text-title",
                icon && !meta && !description && "py-1.5",
              )}
            >
              {title ?? <Skeleton className="h-7 w-48 max-w-full" />}
            </h1>
            {description && (
              <p className="max-w-prose text-body text-muted-foreground">{description}</p>
            )}
            {meta ? (
              <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-meta text-muted-foreground">
                {meta}
              </div>
            ) : (
              loading && !description && <Skeleton className="my-0.5 h-4 w-56 max-w-full" />
            )}
            {children}
          </div>
        </div>
        {(actions || menu.length > 0) && (
          // centered on the title's 28px line box
          <div
            data-slot="page-actions"
            className="-my-0.5 flex min-h-8 shrink-0 flex-wrap items-center gap-2"
          >
            {actions}
            <ActionMenu actions={menu} variant="outline" />
          </div>
        )}
      </ContextMenu>
      {/* at the bottom, also while the header is held taller than what it shows yet */}
      {tabs && <PageTabs tabs={tabs} className="mt-auto" />}
    </header>
  );
}

/**
 * Link tabs under a page title: the URL is the selected tab, so they survive reloads and share links. Underline only
 * (36 row, 13/500, gap 20, neutral 2px indicator), one row that scrolls sideways, never wraps.
 */
export function PageTabs({ tabs, className }: { tabs: PageTab[]; className?: string }) {
  const row = useRef<HTMLElement>(null);
  const path = useLocation({ select: (l) => l.pathname });
  // the open tab is in view, also where the row does not fit
  const width = tabs.map((tab) => `${tab.label}${tab.count ?? ""}`).join();
  // biome-ignore lint/correctness/useExhaustiveDependencies: another path is another open tab, a late count moves it
  useLayoutEffect(() => {
    const at = row.current?.querySelector<HTMLElement>("[data-status=active]");
    if (!row.current || !at) return;
    const { offsetLeft: x, offsetWidth: w } = at;
    const { scrollLeft, clientWidth } = row.current;
    if (x < scrollLeft || x + w > scrollLeft + clientWidth)
      row.current.scrollLeft = x - (clientWidth - w) / 2;
  }, [path, width]);
  return (
    <ContextMenu
      actions={linkUnder}
      className={cn(
        "fade-edges relative z-0 flex min-w-0 shrink-0 gap-5 overflow-x-auto border-b [scrollbar-width:none]",
        className,
      )}
      render={<nav ref={row} />}
    >
      {tabs.map((tab) => (
        <Link
          key={tab.href}
          to={tab.href as "/"}
          activeOptions={{ exact: !!tab.exact, includeSearch: false }}
          className="flex h-9 shrink-0 items-center gap-1.5 font-medium text-body text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset data-[status=active]:text-foreground"
        >
          {tab.label}
          {tab.count !== undefined && (
            <span className="rounded-sm bg-muted px-1 text-micro text-muted-foreground tabular-nums">
              <NumberRoll>{String(tab.count)}</NumberRoll>
            </span>
          )}
        </Link>
      ))}
      <SlidingIndicator className="top-auto bottom-0 z-10 h-0.5 translate-y-0 bg-foreground" />
    </ContextMenu>
  );
}

function CrumbIcon({ crumb }: { crumb: Crumb }) {
  if (!crumb.icon && !crumb.kind) return null;
  return <EntityIcon icon={crumb.icon} kind={crumb.kind} size={14} />;
}

export function Breadcrumb({ items, className }: { items: Crumb[]; className?: string }) {
  return (
    <nav aria-label={t("shell.breadcrumb")} className={cn("min-w-0", className)}>
      <ol className="flex min-w-0 items-center gap-1.5 text-meta text-muted-foreground">
        {items.map((c, i) => {
          const last = i === items.length - 1;
          return (
            // biome-ignore lint/suspicious/noArrayIndexKey: crumbs are positional
            <li key={i} className={cn("flex min-w-0 items-center gap-1.5", last && "shrink")}>
              {c.href && !last ? (
                <Link
                  to={c.href as "/"}
                  search={c.search as never}
                  className="flex min-w-0 max-w-48 items-center gap-1.5 rounded-sm outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                >
                  <CrumbIcon crumb={c} />
                  <span className="min-w-0 truncate">{c.label}</span>
                </Link>
              ) : (
                <span className="flex min-w-0 items-center gap-1.5">
                  <CrumbIcon crumb={c} />
                  <span
                    className={cn("min-w-0 truncate", last && "text-foreground")}
                    aria-current={last ? "page" : undefined}
                  >
                    {c.label}
                  </span>
                </span>
              )}
              {!last && (
                <ChevronRight aria-hidden className="size-3 shrink-0 text-muted-foreground" />
              )}
            </li>
          );
        })}
      </ol>
    </nav>
  );
}

export function SectionHeader({
  title,
  description,
  actions,
  id,
  className,
}: {
  title: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
  id?: string;
  className?: string;
}) {
  // min-h-7: a section with a small action button and one without line up side by side
  return (
    <div
      className={cn(
        "flex min-h-7 min-w-0 flex-wrap items-end justify-between gap-x-4 gap-y-2",
        className,
      )}
    >
      <div className="flex min-w-0 flex-col gap-0.5">
        <h2 id={id} className="min-w-0 break-words text-section">
          {title}
        </h2>
        {description && <p className="text-meta text-muted-foreground">{description}</p>}
      </div>
      {actions && <div className="flex shrink-0 items-center gap-2">{actions}</div>}
    </div>
  );
}

/** A titled group of a page; `bordered` puts the content in one hairline panel (no shadow, never nested). */
export function Section({
  title,
  description,
  actions,
  bordered,
  children,
  className,
  "data-slot": slot,
}: {
  title?: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
  bordered?: boolean;
  children: ReactNode;
  className?: string;
  "data-slot"?: string;
}) {
  const id = useId();
  return (
    <section
      data-slot={slot}
      aria-labelledby={title ? id : undefined}
      className={cn("flex min-w-0 flex-col gap-3", className)}
    >
      {title && <SectionHeader id={id} title={title} description={description} actions={actions} />}
      {/* flex-1: side-by-side sections in a grid row end level */}
      {bordered ? <Panel className="flex-1">{children}</Panel> : children}
    </section>
  );
}

/**
 * An entity's full page (DESIGN.md "Lists → detail", Sentry-like): the main column and a 320 px sidebar of facts,
 * stacked below `lg` with the main content first.
 */
export function DetailLayout({
  children,
  aside,
  className,
}: {
  children: ReactNode;
  aside: ReactNode;
  className?: string;
}) {
  return (
    <div
      className={cn(
        "stacks-in-order grid min-w-0 gap-6 lg:grid-cols-[minmax(0,1fr)_320px]",
        className,
      )}
    >
      <div className="shows-in-order flex min-w-0 flex-col gap-8">{children}</div>
      <aside className="shows-in-order flex min-w-0 flex-col gap-6">{aside}</aside>
    </div>
  );
}

/** Label / value rows (the facts of a detail sidebar or a drawer); values never wrap their labels. */
export function Facts({
  items,
  label,
  className,
}: {
  items: [ReactNode, ReactNode][];
  label?: string;
  className?: string;
}) {
  return (
    <dl
      aria-label={label}
      className={cn(
        "grid grid-cols-[minmax(6rem,auto)_minmax(0,1fr)] gap-x-4 text-body",
        className,
      )}
    >
      {items.map(([k, v], i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: facts are positional
        <div key={i} className="contents" data-copy-row>
          <dt className="truncate py-1.5 text-muted-foreground">{k}</dt>
          <dd className="min-w-0 break-words py-1.5 text-end">{v ?? "—"}</dd>
        </div>
      ))}
    </dl>
  );
}

/** A titled panel of a detail sidebar: the title row (with an optional ghost action) over a hairline, then the body. */
export function SidePanel({
  title,
  actions,
  children,
  className,
}: {
  title: ReactNode;
  actions?: ReactNode;
  children: ReactNode;
  className?: string;
}) {
  const id = useId();
  return (
    <section aria-labelledby={id} className={cn("min-w-0 rounded-xl border bg-card", className)}>
      <div className="flex min-h-10 items-center justify-between gap-2 border-b px-4 py-1.5">
        <h2 id={id} className="min-w-0 truncate text-section">
          {title}
        </h2>
        {actions && <div className="flex shrink-0 items-center gap-1">{actions}</div>}
      </div>
      <div className="px-4 py-3">{children}</div>
    </section>
  );
}

/** The one card surface: a hairline border on the content background, radius 8, no shadow. */
export function Panel({ children, className, ...props }: ComponentProps<"div">) {
  return (
    <div
      data-slot="panel"
      className={cn("min-w-0 rounded-xl border bg-card", className)}
      {...props}
    >
      {children}
    </div>
  );
}

export interface Fact {
  label: ReactNode;
  value: ReactNode;
  /** ids, keys, hashes: 12px mono */
  mono?: boolean;
}

/**
 * Label/value rows of a detail page (DESIGN.md "Facts list"): label 12 muted, value 13 regular, 28 rows, no divider
 * on every row; `title` is a 12/600 group heading.
 */
export function FactsList({
  facts,
  title,
  className,
}: {
  facts: Fact[];
  title?: ReactNode;
  className?: string;
}) {
  return (
    <div className={cn("flex min-w-0 flex-col gap-1", className)}>
      {title && <h3 className="font-semibold text-meta">{title}</h3>}
      <dl className="grid min-w-0 grid-cols-[minmax(6rem,auto)_minmax(0,1fr)] gap-x-4">
        {facts.map((f, i) => (
          <div
            // biome-ignore lint/suspicious/noArrayIndexKey: facts are positional
            key={i}
            className="col-span-2 grid min-h-7 grid-cols-subgrid items-center"
            data-copy-row
          >
            <dt className="truncate text-meta text-muted-foreground">{f.label}</dt>
            <dd
              className={cn(
                "min-w-0 truncate text-end",
                f.mono ? "font-mono text-mono" : "text-body",
              )}
            >
              {f.mono && typeof f.value === "string" && f.value !== "" ? (
                // the copy button goes before the value, so right-aligned values share one edge
                <CopyValue
                  value={f.value}
                  label={typeof f.label === "string" ? f.label : undefined}
                  className="flex-row-reverse"
                />
              ) : (
                f.value
              )}
            </dd>
          </div>
        ))}
      </dl>
    </div>
  );
}

/**
 * A builder (insight, SQL, script test): a 360 config column that scrolls on its own and a sticky result; below
 * 1024 the result goes first. No cards inside cards: nested groups use a gray-200 fill or a hairline divider.
 */
export function BuilderLayout({
  config,
  result,
  className,
}: {
  config: ReactNode;
  result: ReactNode;
  className?: string;
}) {
  return (
    <div
      className={cn(
        "flex min-w-0 flex-col gap-6 lg:grid lg:grid-cols-[360px_minmax(0,1fr)] lg:items-start",
        className,
      )}
    >
      <div className="flex min-w-0 flex-col gap-4 lg:sticky lg:top-6 lg:order-2">{result}</div>
      <div className="flex min-w-0 flex-col gap-3 lg:order-1 lg:max-h-[calc(100dvh-var(--topbar-h)-3rem)] lg:overflow-y-auto">
        {config}
      </div>
    </div>
  );
}

/**
 * A row of an activity list (not a data grid): min 48 high, radius 8, an instant hover fill, a one-line title that
 * truncates, optional secondary line, leading icon and trailing meta (badge, time). Data tables keep the grid rules.
 */
export function ListRow({
  title,
  secondary,
  icon,
  meta,
  actions,
  className,
  ...props
}: Omit<ComponentProps<"div">, "title"> & {
  title: ReactNode;
  secondary?: ReactNode;
  icon?: ReactNode;
  meta?: ReactNode;
  /** the row's actions: its context menu and a "…" that shows on hover and focus */
  actions?: ActionList;
}) {
  return (
    <ContextMenu
      actions={actions ?? linkUnder}
      className={cn(
        "group/list flex min-h-12 min-w-0 items-center gap-3 rounded-xl px-3 py-2 hover:bg-muted [&>svg]:size-4 [&>svg]:shrink-0 [&>svg]:text-muted-foreground",
        className,
      )}
      {...props}
    >
      {icon}
      <div className="flex min-w-0 flex-1 flex-col">
        <span className="truncate text-body">{title}</span>
        {secondary != null && (
          <span className="truncate text-meta text-muted-foreground">{secondary}</span>
        )}
      </div>
      {meta != null && (
        <div className="flex shrink-0 items-center gap-2 text-meta text-muted-foreground">
          {meta}
        </div>
      )}
      {actions && (
        <ActionMenu
          actions={actions}
          size="icon-xs"
          className="opacity-0 focus-visible:opacity-100 group-hover/list:opacity-100 data-popup-open:opacity-100 pointer-coarse:opacity-100"
        />
      )}
    </ContextMenu>
  );
}
