// The page contract (DESIGN.md "Layout"): every route renders <Page> with one <PageHeader> (title, description,
// actions, tabs, breadcrumb) and then <Section>s. Widths: reading pages 1200, forms and settings 640, data pages
// (tables, charts, editors) the full width. Padding 24 (16 below `lg`).
import { Link } from "@tanstack/react-router";
import { ChevronRight } from "lucide-react";
import { type ComponentProps, type ReactNode, useId } from "react";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

const WIDTH = {
  full: "",
  reading: "max-w-[1200px]",
  form: "max-w-[640px]",
} as const;

export function Page({
  children,
  width = "full",
  className,
}: {
  children: ReactNode;
  width?: keyof typeof WIDTH;
  className?: string;
}) {
  return (
    <div className={cn("flex w-full min-w-0 flex-col gap-6 p-4 lg:p-6", WIDTH[width], className)}>
      {children}
    </div>
  );
}

export interface Crumb {
  label: ReactNode;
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
  description,
  actions,
  tabs,
  breadcrumb,
  meta,
  children,
  className,
}: {
  title: ReactNode;
  description?: ReactNode;
  /** at most one primary action (DESIGN.md checklist 1); the rest secondary or ghost */
  actions?: ReactNode;
  tabs?: PageTab[];
  breadcrumb?: Crumb[];
  /** a line of facts under the description (status, owner, times) */
  meta?: ReactNode;
  children?: ReactNode;
  className?: string;
}) {
  return (
    <header className={cn("flex min-w-0 flex-col gap-3", tabs && "border-b", className)}>
      {breadcrumb && breadcrumb.length > 0 && <Breadcrumb items={breadcrumb} />}
      <div className="flex min-w-0 flex-wrap items-start justify-between gap-x-4 gap-y-3">
        {/* basis: below ~20rem beside the actions the title block wraps the actions under it instead of squeezing */}
        <div className="flex min-w-0 flex-[1_1_20rem] flex-col gap-1">
          <h1 className="min-w-0 break-words text-title">{title}</h1>
          {description && (
            <p className="max-w-prose text-body text-muted-foreground">{description}</p>
          )}
          {meta && (
            <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-meta text-muted-foreground">
              {meta}
            </div>
          )}
          {children}
        </div>
        {actions && <div className="flex shrink-0 flex-wrap items-center gap-2">{actions}</div>}
      </div>
      {tabs && <PageTabs tabs={tabs} />}
    </header>
  );
}

/** Link tabs under a page title: the URL is the selected tab, so they survive reloads and share links. */
export function PageTabs({ tabs, className }: { tabs: PageTab[]; className?: string }) {
  return (
    <nav className={cn("-mb-px flex min-w-0 gap-4 overflow-x-auto", className)}>
      {tabs.map((tab) => (
        <Link
          key={tab.href}
          to={tab.href as "/"}
          activeOptions={{ exact: !!tab.exact, includeSearch: false }}
          className={cn(
            "flex h-9 shrink-0 items-center gap-1.5 border-transparent border-b-2 font-medium text-body text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring",
            "data-[status=active]:border-brand data-[status=active]:text-foreground",
          )}
        >
          {tab.label}
          {tab.count !== undefined && (
            <span className="rounded-sm bg-muted px-1 text-micro text-muted-foreground tabular-nums">
              {tab.count}
            </span>
          )}
        </Link>
      ))}
    </nav>
  );
}

export function Breadcrumb({ items, className }: { items: Crumb[]; className?: string }) {
  return (
    <nav aria-label={t("shell.breadcrumb")} className={cn("min-w-0", className)}>
      <ol className="flex min-w-0 items-center gap-1 text-meta text-muted-foreground">
        {items.map((c, i) => {
          const last = i === items.length - 1;
          return (
            // biome-ignore lint/suspicious/noArrayIndexKey: crumbs are positional
            <li key={i} className={cn("flex min-w-0 items-center gap-1", last && "shrink")}>
              {c.href && !last ? (
                <Link
                  to={c.href as "/"}
                  search={c.search as never}
                  className="max-w-48 truncate rounded-sm outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                >
                  {c.label}
                </Link>
              ) : (
                <span
                  className={cn("truncate", last && "text-foreground")}
                  aria-current={last ? "page" : undefined}
                >
                  {c.label}
                </span>
              )}
              {!last && <ChevronRight aria-hidden className="size-3.5 shrink-0 opacity-60" />}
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
  return (
    <div
      className={cn("flex min-w-0 flex-wrap items-end justify-between gap-x-4 gap-y-2", className)}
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
}: {
  title?: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
  bordered?: boolean;
  children: ReactNode;
  className?: string;
}) {
  const id = useId();
  return (
    <section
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
    <div className={cn("grid min-w-0 gap-6 lg:grid-cols-[minmax(0,1fr)_320px]", className)}>
      <div className="flex min-w-0 flex-col gap-8">{children}</div>
      <aside className="flex min-w-0 flex-col gap-6">{aside}</aside>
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
        <div key={i} className="contents">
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
    <div className={cn("min-w-0 rounded-xl border bg-card", className)} {...props}>
      {children}
    </div>
  );
}
