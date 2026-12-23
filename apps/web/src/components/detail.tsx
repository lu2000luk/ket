// Entity pages (DESIGN.md "Lists → detail"): a main column plus a 320 px sidebar of facts (Sentry-like), the facts
// list itself, sidebar sections split by hairlines (no card in card), a relative time with the absolute one on
// hover, and the sticky bar a list shows while rows are selected.
import { Link } from "@tanstack/react-router";
import { X } from "lucide-react";
import { type ReactNode, useId } from "react";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { SlidingIndicator } from "@/components/ui/segmented-control";
import { formatAgo, formatDateTime, formatNumber, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export function DetailLayout({
  children,
  aside,
  asideLabel,
  className,
}: {
  children: ReactNode;
  aside: ReactNode;
  asideLabel: string;
  className?: string;
}) {
  return (
    <div
      className={cn(
        "grid min-w-0 grid-cols-1 items-start gap-8 lg:grid-cols-[minmax(0,1fr)_320px]",
        className,
      )}
    >
      <div className="flex min-w-0 flex-col gap-8">{children}</div>
      {/* below lg the facts/triage come first, so the controls are not under the whole event */}
      <aside
        aria-label={asideLabel}
        className="order-first flex min-w-0 flex-col gap-6 lg:order-none lg:border-s lg:ps-6"
      >
        {aside}
      </aside>
    </div>
  );
}

/** One group of the facts sidebar: a small heading, optional actions, hairline above the next group. */
export function AsideSection({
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
    <section
      aria-labelledby={id}
      className={cn(
        "flex min-w-0 flex-col gap-3 border-t pt-6 first:border-t-0 first:pt-0",
        className,
      )}
    >
      <div className="flex min-h-6 items-center justify-between gap-2">
        <h2 id={id} className="font-medium text-meta text-muted-foreground">
          {title}
        </h2>
        {actions && <div className="flex items-center gap-1">{actions}</div>}
      </div>
      {children}
    </section>
  );
}

export type Fact = [label: string, value: ReactNode];

/** Label / value pairs; empty values are left out (a fact the entity does not have is not a row of dashes). */
export function Facts({
  rows,
  label,
  className,
}: {
  rows: Fact[];
  label: string;
  className?: string;
}) {
  const shown = rows.filter(([, v]) => v != null && v !== "" && v !== false);
  if (shown.length === 0) return null;
  return (
    <dl
      aria-label={label}
      className={cn(
        "grid grid-cols-[minmax(6rem,auto)_minmax(0,1fr)] gap-x-4 gap-y-2 text-body",
        className,
      )}
    >
      {shown.map(([k, v]) => (
        <div key={k} className="contents" data-copy-row>
          <dt className="pt-px text-meta text-muted-foreground">{k}</dt>
          <dd className="min-w-0 [overflow-wrap:anywhere]">{v}</dd>
        </div>
      ))}
    </dl>
  );
}

/** A relative time ("5 min ago") with the absolute local time on hover. */
export function Ago({ iso, className }: { iso: string | null | undefined; className?: string }) {
  if (!iso) return <span className="text-muted-foreground">—</span>;
  return (
    <time dateTime={iso} title={formatDateTime(iso)} className={cn("tabular-nums", className)}>
      {formatAgo(iso)}
    </time>
  );
}

/**
 * A mono id or key that truncates with its full value on hover, plus a copy button (`copy`: false for values nobody
 * pastes, or the full value when the text is shortened).
 */
export function Mono({
  children,
  className,
  copy = true,
}: {
  children: string;
  className?: string;
  copy?: boolean | string;
}) {
  if (copy !== false)
    return (
      <CopyValue
        value={typeof copy === "string" ? copy : children}
        className={className}
        textClassName="font-mono text-mono"
      >
        {children}
      </CopyValue>
    );
  return (
    <span title={children} className={cn("block min-w-0 truncate font-mono text-mono", className)}>
      {children}
    </span>
  );
}

/**
 * The bar above a list while rows are selected: the count, the bulk actions and a way out. Sticky inside the page
 * scroller so it stays reachable on long lists; a floating layer, so it carries the float shadow.
 */
export function SelectionBar({
  label,
  count,
  children,
  onClear,
  clearLabel,
}: {
  label: string;
  count: number;
  children: ReactNode;
  onClear: () => void;
  clearLabel: string;
}) {
  return (
    <section
      aria-label={label}
      className="sticky top-2 z-20 flex min-h-11 flex-wrap items-center gap-2 rounded-xl border bg-popover px-3 py-1.5 shadow-float"
    >
      <span className="pe-2 font-medium text-body tabular-nums" aria-live="polite">
        {t("detail.selected", { n: formatNumber(count) })}
      </span>
      <span aria-hidden className="h-4 w-px bg-border" />
      {children}
      <Button size="sm" variant="ghost" className="ms-auto" onClick={onClear}>
        <X aria-hidden />
        {clearLabel}
      </Button>
    </section>
  );
}

export interface SearchTab {
  label: ReactNode;
  /** the full search of the tab's link (the current filters plus this tab's value) */
  search: Record<string, unknown>;
  active: boolean;
}

/**
 * Underlined tabs whose state is a search param (a status, an archived switch): links, so a tab is shareable and
 * Back undoes it, styled like <PageTabs>.
 */
export function SearchTabs({ label, tabs }: { label: string; tabs: SearchTab[] }) {
  return (
    <nav
      aria-label={label}
      className="fade-edges relative z-0 flex min-w-0 shrink-0 gap-5 overflow-x-auto border-b [scrollbar-width:none]"
    >
      {tabs.map((tab, i) => (
        <Link
          // biome-ignore lint/suspicious/noArrayIndexKey: tabs are positional
          key={i}
          to="."
          search={tab.search as never}
          // exact: the tab without a param would also be current while another tab is open
          activeOptions={{ exact: true }}
          aria-current={tab.active ? "page" : undefined}
          className="flex h-9 shrink-0 items-center font-medium text-body text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset aria-[current=page]:text-foreground"
        >
          {tab.label}
        </Link>
      ))}
      <SlidingIndicator className="top-auto bottom-0 z-10 h-0.5 translate-y-0 bg-foreground" />
    </nav>
  );
}
