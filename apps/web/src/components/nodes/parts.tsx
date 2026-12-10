// Shared parts of the Nodes pages (26 §26, #557): the state badge, value formats by unit, live charts of one node
// (each with "Create alert"), and the metric tables of the node tabs (processes, containers, runtimes, checks, GPUs).
import { Link } from "@tanstack/react-router";
import { BellPlus } from "lucide-react";
import { type ReactNode, useMemo } from "react";
import { fmtCompact, fmtDuration, fmtNumber, fmtRatio } from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { pointColumns } from "@/components/dashboards/obs-tile";
import { type Column, DataGrid, Truncate } from "@/components/data-grid";
import { Panel } from "@/components/page";
import { ChartSkeleton, EmptyState } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { fmtBytes } from "@/lib/ai-obs";
import { type MessageKey, t } from "@/lib/i18n";
import type { LiveSeries } from "@/lib/live";
import { type ChartSpec, STATE_TONE, unitKind } from "@/lib/nodes";
import { cn } from "@/lib/utils";

export function NodeState({ state, reason }: { state?: string | null; reason?: string | null }) {
  if (!state) return <span className="text-muted-foreground">—</span>;
  return (
    <StatusBadge
      status={state}
      tone={STATE_TONE[state] ?? "neutral"}
      label={t(`nodes.state_${state}` as MessageKey)}
      title={reason ?? undefined}
    />
  );
}

export function formatUnit(unit: ChartSpec["unit"]): (n: number) => string {
  switch (unit) {
    case "ratio":
      return (n) => fmtRatio(n);
    case "bytes":
      return (n) => fmtBytes(n);
    case "bytes_s":
      return (n) => `${fmtBytes(n)}/s`;
    case "celsius":
      return (n) => `${fmtNumber(Math.round(n * 10) / 10)} °C`;
    case "seconds":
      return (n) => fmtDuration(n);
    default:
      return (n) => fmtCompact(n);
  }
}

/** The legend name of a live series: its label for the chart, else every label but the monitor. */
function seriesName(s: LiveSeries, spec: ChartSpec): string {
  if (spec.label && s.labels[spec.label]) return s.labels[spec.label];
  const rest = Object.entries(s.labels).filter(([k]) => k !== "monitor");
  return rest.length ? rest.map(([, v]) => v).join(" · ") : spec.title;
}

const MAX_SERIES = 8;

/** One live chart of a node in a panel: title, "Create alert", the plot (or its skeleton / empty line). */
export function LiveChart({
  spec,
  series,
  alert,
  height = 180,
}: {
  spec: ChartSpec;
  /** undefined while the stream backfills */
  series: LiveSeries[] | undefined;
  /** the alerts page with this metric filled in */
  alert?: string;
  height?: number;
}) {
  const fmt = formatUnit(spec.unit);
  const cols = useMemo(() => {
    if (!series?.length) return null;
    const top = [...series]
      .sort((a, b) => (b.points.at(-1)?.[1] ?? 0) - (a.points.at(-1)?.[1] ?? 0))
      .slice(0, MAX_SERIES)
      .sort((a, b) => seriesName(a, spec).localeCompare(seriesName(b, spec)));
    return pointColumns(
      top.map((s) => ({ label: seriesName(s, spec), points: s.points })),
      (p) => (p[1] == null ? null : spec.invert ? Math.max(0, 1 - p[1]) : p[1]),
    );
  }, [series, spec]);
  return (
    <Panel className="flex min-w-0 flex-col gap-2 p-4">
      <div className="flex min-h-7 items-center justify-between gap-2">
        <h3 className="min-w-0 truncate text-section">{spec.title}</h3>
        {alert && <AlertButton href={alert} />}
      </div>
      {series === undefined ? (
        <ChartSkeleton height={height} />
      ) : !cols ? (
        <div className="flex items-center justify-center" style={{ height }}>
          <EmptyState variant="no-results" title={t("nodes.no_points")} />
        </div>
      ) : (
        <TimeSeries
          cols={cols}
          label={spec.title}
          mode={spec.mode ?? "line"}
          height={height}
          format={fmt}
          legend={cols.labels.length > 1}
          yMin={spec.unit === "ratio" ? 0 : undefined}
          yMax={spec.unit === "ratio" && spec.mode === "stacked" ? 1 : undefined}
        />
      )}
    </Panel>
  );
}

export function AlertButton({ href }: { href: string }) {
  return (
    <Button
      variant="ghost"
      size="icon-sm"
      aria-label={t("nodes.create_alert")}
      render={<Link to={href as "/"} />}
    >
      <BellPlus aria-hidden />
    </Button>
  );
}

export interface TableRow {
  monitor_id?: string;
  monitor?: string | null;
  key?: Record<string, string | null>;
  labels?: Record<string, unknown>;
  ts?: string;
  metrics?: Record<string, number | null>;
}

export interface MetricColumn {
  metric: string;
  label: string;
  unit?: string;
  /** shown from lg up only, so the table fits at tablet width */
  wide?: boolean;
}

/**
 * A shaped table of a node tab: the key labels first (a readable name), then one numeric column per metric
 * (known ones in the given order, any others the agent sent after them), then extra columns.
 */
export function MetricTable({
  id,
  label,
  rows,
  keys,
  metrics,
  units,
  loading,
  empty,
  extra = [],
  onOpen,
}: {
  id: string;
  label: string;
  rows: TableRow[] | undefined;
  keys: { key: string; label: string; mono?: boolean; wide?: boolean }[];
  metrics: MetricColumn[];
  /** catalog units by metric name */
  units?: Map<string, string>;
  loading?: boolean;
  empty: ReactNode;
  extra?: Column<TableRow>[];
  onOpen?: (r: TableRow) => void;
}) {
  const known = new Set(metrics.map((m) => m.metric));
  const others = [...new Set((rows ?? []).flatMap((r) => Object.keys(r.metrics ?? {})))]
    .filter((m) => !known.has(m))
    .sort();
  const shown: MetricColumn[] = [
    ...metrics.filter((m) => (rows ?? []).some((r) => r.metrics?.[m.metric] != null)),
    ...others.map((m): MetricColumn => ({ metric: m, label: m })),
  ];
  const columns: Column<TableRow>[] = [
    ...keys.map(
      (k, i): Column<TableRow> => ({
        id: `k:${k.key}`,
        header: k.label,
        // mono keys (paths, URLs, images) are the long ones: cap them so the metrics stay in view
        className: cn(k.mono && "max-w-64", k.wide && "max-lg:hidden") || undefined,
        title: (r) => r.key?.[k.key] ?? String(r.labels?.[k.key] ?? ""),
        cell: (r) => {
          const v = r.key?.[k.key] ?? (r.labels?.[k.key] as string | undefined) ?? null;
          return v == null || v === "" ? (
            <span className="text-muted-foreground">—</span>
          ) : (
            <Truncate title={v}>
              {k.mono ? <span className="font-mono text-mono">{v}</span> : v}
            </Truncate>
          );
        },
        hideable: i > 0,
      }),
    ),
    ...shown.map(
      (m): Column<TableRow> => ({
        id: `m:${m.metric}`,
        header: m.label,
        label: m.label,
        numeric: true,
        className: m.wide ? "max-lg:hidden" : undefined,
        defaultHidden: !known.has(m.metric) && shown.length > 6,
        title: () => m.metric,
        cell: (r) => {
          const v = r.metrics?.[m.metric];
          return v == null ? (
            <span className="text-muted-foreground">—</span>
          ) : (
            formatUnit(unitKind(units?.get(m.metric) ?? m.unit, m.metric))(v)
          );
        },
      }),
    ),
    ...extra,
  ];
  return (
    <DataGrid
      id={id}
      label={label}
      columns={columns}
      rows={rows}
      loading={loading}
      rowKey={(r) => `${r.monitor_id ?? ""}/${JSON.stringify(r.key ?? r.labels ?? {})}`}
      empty={empty}
      onOpen={onOpen}
    />
  );
}
