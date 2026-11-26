// KPI tiles (DESIGN.md "Overview pages"): label, value, delta vs the previous period and a sparkline. In a
// <KpiStrip> the tiles share hairlines; a tile with `onSelect` is a toggle button that drives the page's one chart.
import { ArrowDownRight, ArrowRight, ArrowUpRight } from "lucide-react";
import type { ReactNode } from "react";
import { Sparkline } from "@/components/charts/sparkline";
import { Skeleton } from "@/components/ui/skeleton";
import { formatNumber, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

/** Relative change from `previous` to `value`; null when there is nothing to compare with. */
export function deltaOf(value: number | null | undefined, previous: number | null | undefined) {
  if (value == null || previous == null) return null;
  if (previous === 0) return value === 0 ? 0 : null;
  return (value - previous) / Math.abs(previous);
}

const pct = new Intl.NumberFormat("en", { style: "percent", maximumFractionDigits: 1 });
const compact = new Intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 });

/** A number abbreviated past 10 000 (the exact value goes in the tile's title). */
export const formatKpi = (n: number) =>
  Math.abs(n) >= 10_000 ? compact.format(n) : formatNumber(n);

export function Delta({
  delta,
  higherIsBetter = true,
}: {
  delta: number | null;
  higherIsBetter?: boolean;
}) {
  if (delta === null)
    return <span className="text-meta text-muted-foreground">{t("kpi.no_previous")}</span>;
  const flat = Math.abs(delta) < 0.0005;
  const good = flat ? null : delta > 0 === higherIsBetter;
  const Icon = flat ? ArrowRight : delta > 0 ? ArrowUpRight : ArrowDownRight;
  return (
    <span
      className={cn(
        "inline-flex items-center gap-0.5 font-medium text-meta tabular-nums",
        good === null
          ? "text-muted-foreground"
          : good
            ? "text-success-foreground"
            : "text-destructive-foreground",
      )}
    >
      <Icon aria-hidden className="size-3.5" />
      {/* the sign is spelled out: never color alone */}
      {flat ? "0%" : `${delta > 0 ? "+" : "−"}${pct.format(Math.abs(delta))}`}
      <span className="sr-only">{t("kpi.vs_previous")}</span>
    </span>
  );
}

export function KpiCard({
  label,
  value,
  previous,
  series,
  format = formatKpi,
  exact = formatNumber,
  higherIsBetter = true,
  loading,
  error,
  selected,
  onSelect,
  footer,
  compare = true,
  delta = true,
}: {
  /** false: a count with no period to compare (settings summaries); the delta line is left out */
  delta?: boolean;
  label: string;
  value: number | null | undefined;
  previous?: number | null;
  series?: (number | null)[];
  format?: (n: number) => string;
  /** the unabbreviated value, shown on hover */
  exact?: (n: number) => string;
  higherIsBetter?: boolean;
  loading?: boolean;
  /** the query failed: say so instead of a delta that reads like "no data" */
  error?: boolean;
  selected?: boolean;
  onSelect?: () => void;
  footer?: ReactNode;
  /** false: a value without a previous period to compare with (no delta line) */
  compare?: boolean;
}) {
  const body = (
    <>
      <span className="truncate text-meta text-muted-foreground">{label}</span>
      {loading ? (
        <Skeleton className="h-8 w-24" />
      ) : (
        <span
          className="truncate text-kpi tabular-nums"
          title={value == null ? undefined : exact(value)}
          data-numeric
        >
          {value == null ? "–" : format(value)}
        </span>
      )}
      {(delta || loading || error || (series && series.length > 1)) && (
        <span className="flex min-h-6 items-center justify-between gap-2">
          {loading ? (
            <Skeleton className="h-3 w-16" />
          ) : error ? (
            <span className="text-destructive-foreground text-meta">{t("kpi.error")}</span>
          ) : delta && compare && previous !== undefined ? (
            <Delta delta={deltaOf(value, previous)} higherIsBetter={higherIsBetter} />
          ) : (
            // no comparison on this page: a "No previous period" on every tile is noise
            <span />
          )}
          {!loading && series && series.length > 1 && (
            <Sparkline values={series} label={t("kpi.trend", { label })} width={88} height={24} />
          )}
        </span>
      )}
      {footer}
    </>
  );
  const cls = cn(
    "relative flex min-w-0 flex-col gap-1 bg-card p-4 text-start outline-none",
    "after:absolute after:inset-x-0 after:top-0 after:h-0.5 after:bg-transparent",
    selected && "after:bg-brand",
  );
  if (!onSelect) return <div className={cls}>{body}</div>;
  return (
    <button
      type="button"
      aria-pressed={!!selected}
      onClick={onSelect}
      className={cn(
        cls,
        "cursor-pointer hover:bg-muted focus-visible:z-10 focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset",
      )}
    >
      {body}
    </button>
  );
}

/** KPI tiles side by side, sharing hairline borders (no card in card). */
export function KpiStrip({
  children,
  label,
  className,
}: {
  children: ReactNode;
  label: string;
  /** a fixed column count instead of auto-fit (e.g. 2 × 2 → 4 for four tiles, no orphan) */
  className?: string;
}) {
  return (
    // biome-ignore lint/a11y/useSemanticElements: a group of toggle tiles, not a fieldset of form controls
    <div
      role="group"
      aria-label={label}
      className={
        className
          ? cn("grid gap-px overflow-hidden rounded-xl border bg-border", className)
          : // flex-wrap, not an auto-fit grid: tiles of a short last row grow to fill it instead of leaving a gap
            "flex flex-wrap gap-px overflow-hidden rounded-xl border bg-border *:min-w-0 *:flex-[1_1_13rem]"
      }
    >
      {children}
    </div>
  );
}
