// One line icon and label per insight kind (lists, the builder's kind switcher, dashboard tiles).
import {
  Activity,
  BadgeDollarSign,
  CalendarClock,
  ChartLine,
  ChartNoAxesColumn,
  Funnel,
  Grid3x3,
  type LucideIcon,
  Magnet,
  RefreshCcw,
  Sigma,
  Terminal,
  Waypoints,
} from "lucide-react";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

const ICON: Record<string, LucideIcon> = {
  trends: ChartLine,
  funnel: Funnel,
  funnel_correlation: Sigma,
  retention: Grid3x3,
  paths: Waypoints,
  stickiness: Magnet,
  lifecycle: RefreshCcw,
  sql: Terminal,
  time_heatmap: CalendarClock,
  otel_metric: Activity,
  ad_spend: BadgeDollarSign,
};

export const kindIcon = (kind: string): LucideIcon => ICON[kind] ?? ChartNoAxesColumn;
export const kindLabel = (kind: string) => (ICON[kind] ? t(`kind.${kind}` as MessageKey) : kind);

/** The kind as an icon and its name, muted (a table cell, a tile's meta line). */
export function KindLabel({ kind, className }: { kind: string; className?: string }) {
  const Icon = kindIcon(kind);
  return (
    <span
      className={cn("inline-flex min-w-0 items-center gap-1.5 text-muted-foreground", className)}
    >
      <Icon aria-hidden className="size-3.5 shrink-0" />
      <span className="truncate">{kindLabel(kind)}</span>
    </span>
  );
}
