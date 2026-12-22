// KPI cards (DESIGN.md "KPI card"): label (optional 16px icon), value 24/500 tabular, a delta pill vs the previous
// period and a full-width 32px sparkline with a fading area. Cards sit on the surface tone with a border and radius
// 12, no shadow; hover fills 3% ink. A card with `onSelect` is a toggle button that drives the page's one chart.
import { ArrowDownRight, ArrowRight, ArrowUpRight, ChartLine } from "lucide-react";
import { type ReactNode, useContext } from "react";
import { Sparkline } from "@/components/charts/sparkline";
import {
  type ActionList,
  ActionMenu,
  CardActions,
  ContextMenu,
  copyAction,
} from "@/components/ui/action-menu";
import { NumberRoll } from "@/components/ui/number-roll";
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
        "inline-flex h-5 items-center gap-1 rounded-md px-1.5 font-medium text-meta tabular-nums",
        good === null
          ? "bg-muted text-muted-foreground"
          : good
            ? "bg-success/10 text-success-foreground dark:bg-success/16"
            : "bg-destructive/10 text-destructive-foreground dark:bg-destructive/16",
      )}
    >
      <Icon aria-hidden className="size-3 shrink-0" />
      {/* the sign is spelled out: never color alone */}
      <NumberRoll>
        {flat ? "0%" : `${delta > 0 ? "+" : "−"}${pct.format(Math.abs(delta))}`}
      </NumberRoll>
      <span className="sr-only">{t("kpi.vs_previous")}</span>
    </span>
  );
}

export function KpiCard(props: {
  /** false: a count with no period to compare (settings summaries); the delta line is left out */
  delta?: boolean;
  label: string;
  /** a 16px Lucide icon before the label */
  icon?: ReactNode;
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
  /** the card's menu (right click and "…"), before the built-in "Show in chart" and "Copy value" */
  actions?: ActionList;
  /** false: a value without a previous period to compare with (no delta line) */
  compare?: boolean;
}) {
  const {
    label,
    icon,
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
    actions,
    compare = true,
    delta = true,
  } = props;
  const body = (
    <>
      <span className="flex min-w-0 items-center gap-2 font-medium text-meta text-muted-foreground [&_svg]:size-4 [&_svg]:shrink-0">
        {icon}
        <span className="truncate">{label}</span>
      </span>
      {loading ? (
        <Skeleton className="h-8 w-24" />
      ) : (
        <span
          className="truncate text-kpi tabular-nums"
          title={value == null ? undefined : exact(value)}
          data-numeric
        >
          <NumberRoll>{value == null ? "–" : format(value)}</NumberRoll>
        </span>
      )}
      {(delta || error) && (
        <span className="flex min-h-5 items-center gap-2">
          {loading ? (
            <Skeleton className="h-3 w-16" />
          ) : error ? (
            <span className="text-destructive-foreground text-meta">{t("kpi.error")}</span>
          ) : delta && compare && previous !== undefined ? (
            <Delta delta={deltaOf(value, previous)} higherIsBetter={higherIsBetter} />
          ) : null}
        </span>
      )}
      {/* a card made for a trend keeps its place while it loads and when there is none */}
      {"series" in props && (
        <span className="mt-2 block h-8">
          {loading ? (
            <Skeleton className="size-full" />
          ) : (
            series &&
            series.length > 1 && (
              <Sparkline values={series} label={t("kpi.trend", { label })} height={32} fill fluid />
            )
          )}
        </span>
      )}
      {footer}
    </>
  );
  const cls = cn(
    // instant hover: a 3% ink fill
    "relative flex min-w-0 flex-1 flex-col gap-1 rounded-3xl border bg-card p-4 text-start outline-none",
    // in a stat tile the panel is the frame
    "in-data-stat:rounded-none in-data-stat:border-0",
    selected && "border-brand",
  );
  const menu: ActionList = [
    !!onSelect && {
      id: "select",
      label: t("kpi.show_in_chart"),
      icon: <ChartLine aria-hidden />,
      disabled: selected && t("kpi.in_chart"),
      onSelect,
    },
    ...(actions ?? []),
    "separator",
    value != null && !loading && copyAction("copy-value", t("json.copy_value"), exact(value)),
  ];
  const tile = useContext(CardActions);
  const card = !onSelect ? (
    <div className={cls}>{body}</div>
  ) : (
    <button
      type="button"
      aria-pressed={!!selected}
      onClick={onSelect}
      className={cn(
        cls,
        "cursor-pointer hover:bg-[color-mix(in_oklch,var(--card),var(--foreground)_3%)] focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background",
      )}
    >
      {body}
    </button>
  );
  return (
    <ContextMenu
      actions={[...menu, "separator", ...tile]}
      aria-busy={loading || undefined}
      className="group/kpi relative flex min-w-0 flex-1"
    >
      {card}
      <ActionMenu
        // a tile has its own "…" in this corner
        actions={tile.length ? [] : menu}
        size="icon-xs"
        label={t("kpi.actions", { label })}
        className="absolute end-2 top-2.5 bg-card opacity-0 focus-visible:opacity-100 group-hover/kpi:opacity-100 data-popup-open:opacity-100 pointer-coarse:opacity-100"
      />
    </ContextMenu>
  );
}

/** KPI cards side by side: 4 per row from 1024, 2 from 640, 1 below; one height. */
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
      className={cn("grid grid-cols-[repeat(auto-fit,minmax(13rem,1fr))] gap-3", className)}
    >
      {children}
    </div>
  );
}
