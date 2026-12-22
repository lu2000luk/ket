// Observability tiles (21 §7): trace stats (rate, errors, latency), trace lists, log volume, log streams, metrics and
// web vitals on a dashboard, each answered by `obs.tile` under the dashboard's range and params from Ket's own data, a
// federated source or all of them. A trace row opens the federated trace page. Node tiles (26 §16.2): KRM metrics
// (`signal: "krm"`), node status and top processes; on a live board they take their series from the stream.
import { Link, useParams } from "@tanstack/react-router";
import { type FormEvent, useMemo, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { DataTable } from "@/components/charts/chart-frame";
import type { Columns } from "@/components/charts/data";
import { fmtCompact, fmtNumber, fmtPct, fmtRatio } from "@/components/charts/format";
import { TimeSeries, type TimeSeriesMode } from "@/components/charts/time-series";
import { Choice } from "@/components/data/parts";
import { rangeBounds } from "@/components/filter-bar";
import { SourceChip, sourceLabel } from "@/components/otel/sources";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpQuery } from "@/lib/api";
import type { Tile } from "@/lib/dashboards";
import { formatAgo, type MessageKey, t } from "@/lib/i18n";
import type { LiveSeries } from "@/lib/live";
import {
  type FedLog,
  type FedTrace,
  fedLogRow,
  fmtDuration,
  type ObsSource,
  type ObsSourceStatus,
  severityTone,
} from "@/lib/otel";
import { useRemembered } from "@/lib/sidebar";
import { cn } from "@/lib/utils";
import { seriesLabel } from "./external-tile";
import { useLiveTile } from "./live";
import type { TileContext } from "./tile";

export const OBS_TILE_TYPES = [
  "trace_stats",
  "trace_list",
  "log_volume",
  "log_stream",
  "metric",
  "web_vitals",
  "node_status",
  "top_processes",
] as const;
export type ObsTileType = (typeof OBS_TILE_TYPES)[number];
export const isObsTile = (tile: Pick<Tile, "type">) =>
  (OBS_TILE_TYPES as readonly string[]).includes(tile.type);

/** A tile's config as `obs.tile` takes it (`Ket.Insights.ObsTiles`). */
export interface ObsConfig {
  /** metric tiles: `krm` reads node metrics, OTel otherwise */
  signal?: "krm";
  /** node tiles: monitor ids or names, `a|b`, `${monitor}` */
  monitor?: string;
  state?: string;
  label?: string;
  source?: string;
  service?: string;
  span_name?: string;
  status?: "error";
  min_duration_ms?: number;
  max_duration_ms?: number;
  breakdown?: string;
  order?: "latest" | "slowest";
  limit?: number;
  traceql?: string;
  min_severity?: number;
  contains?: string;
  name?: string;
  matchers?: [string, string, string][];
  aggregation?: string;
  by?: string[] | string;
  promql?: string;
  page?: string;
  device?: string;
  country?: string;
}

type Group = { key: string; source: string; sampled: boolean; points: number[][] };
interface Series {
  labels: Record<string, string>;
  points: [number, number | null][];
}
export interface Vital {
  name: "lcp" | "inp" | "cls" | "fcp" | "ttfb";
  p75: number | null;
  count: number;
  good: number;
  poor: number;
  rating: "good" | "needs_improvement" | "poor" | null;
}
interface Totals {
  count: number;
  errors: number;
  p50: number | null;
  p95: number | null;
  p99: number | null;
  sampled: boolean;
}
export interface NodeRow {
  id: string;
  name: string;
  state: "pending" | "online" | "degraded" | "offline" | "disabled";
  state_reason: string | null;
  last_seen_at: string | null;
  hostname: string | null;
  os: string | null;
  arch: string | null;
  agent_version: string | null;
  update_available: boolean;
  labels: Record<string, string>;
  self: boolean;
}
export interface ProcessRow {
  monitor: string;
  pid: string;
  name: string;
  cpu: number | null;
  memory: number | null;
}
export interface ObsTileOut {
  type: ObsTileType;
  result: {
    groups?: Group[];
    totals?: Totals;
    breakdown?: string;
    series?: Series[];
    traces?: FedTrace[];
    logs?: FedLog[];
    vitals?: Vital[];
    monitors?: NodeRow[];
    processes?: ProcessRow[];
  };
  sources: ObsSourceStatus[];
  partial: boolean;
  step_s: number;
}

/** The `obs.tile` input of a tile under the dashboard's range and params (`now` for tests). */
export function obsTileInput(
  tile: Pick<Tile, "type" | "config">,
  ctx: Pick<TileContext, "envId" | "range" | "variables">,
  now = Date.now(),
) {
  const b = rangeBounds(ctx.range, now);
  const params = ctx.variables.params ?? {};
  return {
    env_id: ctx.envId,
    type: tile.type,
    config: tile.config ?? {},
    from_ms: Date.parse(b.from),
    to_ms: Date.parse(b.to),
    ...(Object.keys(params).length ? { params } : {}),
  };
}

/** Bucket points as chart columns (x in seconds): one series per entry, null where it has no bucket. */
export function pointColumns(
  entries: { label: string; points: (number | null)[][] }[],
  value: (p: (number | null)[]) => number | null,
): Columns {
  const xs = [...new Set(entries.flatMap((e) => e.points.map((p) => p[0] as number)))].sort(
    (a, b) => a - b,
  );
  const at = new Map(xs.map((x, i) => [x, i]));
  const ys = entries.map((e) => {
    const row: (number | null)[] = xs.map(() => null);
    for (const p of e.points) row[at.get(p[0] as number) ?? 0] = value(p);
    return row;
  });
  return { xs: xs.map((x) => x / 1000), ys, labels: entries.map((e) => e.label) };
}

/** A group's legend name: its key, with the source when several sources answered. */
export function groupLabel(g: Group, groups: Group[]): string {
  const several = new Set(groups.map((x) => x.source)).size > 1;
  const key = g.key || (several ? sourceLabel(g.source) : t("obs_tile.all"));
  return several && g.key && g.key !== g.source ? `${key} · ${sourceLabel(g.source)}` : key;
}

export function ObsTileBody({
  tile,
  ctx,
  tick,
  height,
  asTable,
}: {
  tile: Tile;
  ctx: TileContext;
  tick: number;
  height: number;
  asTable?: boolean;
}) {
  // "Refresh" moves the bounds: the tick is part of the input, so each refresh asks for a fresh window. The params
  // are keyed by value: the page builds `ctx.variables` anew on every render, which would re-read the clock each time
  const paramsKey = JSON.stringify(ctx.variables.params ?? {});
  // a live board: streamed tiles draw the stream, node status refetches on a status change, the rest every 10 s
  const live = useLiveTile(tile.id);
  const streams = live?.streams;
  const liveTick = live ? (tile.type === "node_status" ? live.statusSeq : live.tick) : 0;
  const liveWindowS = live?.windowS;
  // biome-ignore lint/correctness/useExhaustiveDependencies: tick re-reads the clock, paramsKey stands for the params
  const input = useMemo(() => {
    const i = obsTileInput(tile, ctx);
    if (!liveWindowS) return i;
    // a live board: every tile shares the streamed tiles' x-range, not the dashboard range
    const to = Date.now();
    return { ...i, from_ms: to - liveWindowS * 1000, to_ms: to };
  }, [tile.type, tile.config, ctx.envId, ctx.range, paramsKey, tick, liveTick, liveWindowS]);
  const run = useOpQuery<ObsTileOut>("obs.tile", input, {
    staleTime: 0,
    refetchOnWindowFocus: false,
    enabled: !streams,
    placeholderData: live ? (prev) => prev : undefined,
  });
  const krm =
    tile.type === "top_processes" || (tile.config as ObsConfig | undefined)?.signal === "krm";
  const names = useMonitorNames(ctx.envId, krm);
  const name = tile.title || t(`obs_tile.kind_${tile.type}` as MessageKey);
  // semantic-convention utilization metrics are 0..1 ratios
  const format = String((tile.config as ObsConfig | undefined)?.name ?? "").endsWith(".utilization")
    ? fmtRatio
    : undefined;
  if (streams) {
    if (streams.length === 0) return <ChartSkeleton height={Math.max(height - 8, 40)} />;
    return tile.type === "top_processes" ? (
      <ProcessesView
        rows={liveProcesses(streams, tile.config as ObsConfig)}
        names={names}
        name={name}
      />
    ) : (
      <SeriesView
        series={withMonitorNames(streams[0], names)}
        name={name}
        height={Math.max(height - 8, 80)}
        mode={(tile.viz?.mode as MetricMode | undefined) ?? "line"}
        asTable={asTable}
        format={format}
      />
    );
  }
  if (run.isError)
    return <QueryError error={run.error} retry={() => void run.refetch()} className="m-4" />;
  if (!run.data) return <ChartSkeleton height={Math.max(height - 8, 40)} />;
  const out = run.data;
  // the plot's own height: the tile body less the sources note below it
  const chartPx = Math.max(height - 8 - (noteShown(out) ? 20 : 0), 80);
  const body = (() => {
    switch (out.type) {
      case "trace_stats":
        return out.result.series ? (
          <SeriesView
            series={out.result.series}
            name={name}
            height={chartPx}
            mode="line"
            asTable={asTable}
          />
        ) : (
          <RedView out={out} name={name} height={chartPx} asTable={asTable} />
        );
      case "trace_list":
        return <TraceRows traces={out.result.traces ?? []} name={name} />;
      case "log_volume":
        return <VolumeView out={out} name={name} height={chartPx} asTable={asTable} />;
      case "log_stream":
        return <LogRows logs={out.result.logs ?? []} name={name} />;
      case "metric":
        return (
          <SeriesView
            series={withMonitorNames(out.result.series ?? [], names)}
            name={name}
            height={chartPx}
            mode={(tile.viz?.mode as MetricMode | undefined) ?? "line"}
            asTable={asTable}
            format={format}
          />
        );
      case "web_vitals":
        return <VitalsView vitals={out.result.vitals ?? []} />;
      case "node_status":
        return <NodeStatusView rows={out.result.monitors ?? []} name={name} />;
      case "top_processes":
        return <ProcessesView rows={out.result.processes ?? []} names={names} name={name} />;
    }
  })();
  return (
    <div className="flex h-full min-h-0 flex-col gap-2">
      <div className="min-h-0 flex-1">{body}</div>
      <SourcesNote out={out} />
    </div>
  );
}

/** One quiet line when a source failed or an aggregate came from a federated sample. */
const failedSources = (out: ObsTileOut) =>
  out.sources.filter((s) => s.status === "error" || s.status === "timeout");
const noteShown = (out: ObsTileOut) =>
  failedSources(out).length > 0 || !!out.result.groups?.some((g) => g.sampled);

// the extra legend row above a plot of more than four series (the tile's height already leaves room for one)
const legendPx = (n: number) => (n > 4 ? 20 : 0);

function SourcesNote({ out }: { out: ObsTileOut }) {
  const failed = failedSources(out);
  const sampled = out.result.groups?.some((g) => g.sampled);
  if (!noteShown(out)) return null;
  return (
    <p className="flex min-w-0 shrink-0 items-center gap-2 text-meta text-muted-foreground">
      {failed.length > 0 && (
        <span className="truncate" title={failed.map((s) => `${s.name}: ${s.error}`).join("\n")}>
          {t("obs_tile.failed", { sources: failed.map((s) => sourceLabel(s.name)).join(", ") })}
        </span>
      )}
      {sampled && <span className="truncate">{t("obs_tile.sampled")}</span>}
    </p>
  );
}

const STATS = ["rate", "errors", "latency"] as const;
type Stat = (typeof STATS)[number];

/** RED: three headline numbers that pick the chart below (rate per second, error %, latency percentiles). */
function RedView({
  out,
  name,
  height,
  asTable,
}: {
  out: ObsTileOut;
  name: string;
  height: number;
  asTable?: boolean;
}) {
  const [stat, setStat] = useState<Stat>("rate");
  const groups = out.result.groups ?? [];
  const totals = out.result.totals;
  const span = Math.max(spanOf(groups, out.step_s), out.step_s);
  if (!totals || totals.count === 0)
    return <EmptyState variant="no-results" title={t("obs_tile.no_traces")} />;
  const step = out.step_s;
  const one = groups.length === 1;
  const cols =
    stat === "latency" && one
      ? pointColumns(
          ["p50", "p95", "p99"].map((p, i) => ({
            label: p,
            points: groups[0].points.map((x) => [x[0], x[3 + i]]),
          })),
          (p) => p[1],
        )
      : pointColumns(
          groups.map((g) => ({ label: groupLabel(g, groups), points: g.points })),
          stat === "rate"
            ? (p) => (p[1] ?? 0) / step
            : stat === "errors"
              ? (p) => (p[1] ? ((p[2] ?? 0) / p[1]) * 100 : null)
              : (p) => p[4],
        );
  const fmt = stat === "rate" ? fmtRate : stat === "errors" ? fmtPct : fmtDuration;
  const headline: Record<Stat, string> = {
    rate: fmtRate(totals.count / span),
    errors: fmtPct((totals.errors / totals.count) * 100),
    latency: totals.p95 == null ? "–" : fmtDuration(totals.p95),
  };
  return (
    <div className="flex h-full min-h-0 flex-col gap-2">
      <fieldset className="m-0 grid min-w-0 shrink-0 grid-cols-3 gap-1 p-0" aria-label={name}>
        {STATS.map((s) => (
          <button
            key={s}
            type="button"
            aria-pressed={stat === s}
            onClick={() => setStat(s)}
            className={cn(
              "flex min-w-0 flex-col items-start rounded-md px-2 py-1 text-start outline-none transition-colors hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring",
              stat === s && "bg-accent",
            )}
          >
            <span className="truncate text-meta text-muted-foreground">
              {t(`obs_tile.stat_${s}` as MessageKey)}
            </span>
            <span className="font-medium text-lg tabular-nums tracking-tight">{headline[s]}</span>
          </button>
        ))}
      </fieldset>
      <div className="min-h-0 flex-1">
        {asTable ? (
          <DataTable
            caption={name}
            columns={[t("ext.time"), ...cols.labels]}
            rows={cols.xs.map((x, i) => [timeText(x * 1000), ...cols.ys.map((y) => y[i])])}
            numeric={(i) => i > 0}
          />
        ) : (
          <TimeSeries
            cols={cols}
            mode={stat === "rate" && groups.length > 1 ? "stacked" : "line"}
            label={`${name}: ${t(`obs_tile.stat_${stat}` as MessageKey)}`}
            height={Math.max(height - 56 - legendPx(cols.labels.length), 60)}
            legend={cols.labels.length > 1}
            format={fmt}
            yMin={0}
          />
        )}
      </div>
    </div>
  );
}

// the range the buckets cover (s): the headline rate is per second over it
function spanOf(groups: Group[], step: number) {
  const xs = groups.flatMap((g) => g.points.map((p) => p[0]));
  if (xs.length === 0) return step;
  return (Math.max(...xs) - Math.min(...xs)) / 1000 + step;
}

const fmtRate = (n: number) => `${n < 10 ? fmtNumber(Math.round(n * 100) / 100) : fmtCompact(n)}/s`;

const timeText = (ms: number) =>
  new Date(ms).toLocaleString(undefined, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });

/** Log counts per bucket, stacked by severity, service or source. */
function VolumeView({
  out,
  name,
  height,
  asTable,
}: {
  out: ObsTileOut;
  name: string;
  height: number;
  asTable?: boolean;
}) {
  const groups = out.result.groups ?? [];
  if (groups.length === 0) return <EmptyState variant="no-results" title={t("obs_tile.no_logs")} />;
  // severities in their natural order, the rest by volume as the server sorted them
  const sorted =
    out.result.breakdown === "severity"
      ? [...groups].sort((a, b) => SEVERITY_ORDER.indexOf(a.key) - SEVERITY_ORDER.indexOf(b.key))
      : groups;
  const cols = pointColumns(
    sorted.map((g) => ({ label: groupLabel(g, groups), points: g.points })),
    (p) => p[1],
  );
  const colorTokens = sorted.map(
    (g) => SEVERITY_TOKEN[severityTone(g.key)] ?? SEVERITY_TOKEN.neutral,
  );
  if (asTable)
    return (
      <DataTable
        caption={name}
        columns={[t("ext.time"), ...cols.labels]}
        rows={cols.xs.map((x, i) => [timeText(x * 1000), ...cols.ys.map((y) => y[i])])}
        numeric={(i) => i > 0}
      />
    );
  return (
    <TimeSeries
      cols={cols}
      mode="stacked"
      label={name}
      height={Math.max(height - legendPx(cols.labels.length), 60)}
      legend={cols.labels.length > 1}
      format={fmtCompact}
      colorTokens={out.result.breakdown === "severity" ? colorTokens : undefined}
    />
  );
}

// a severity breakdown in the status colors the log stream's badges use
const SEVERITY_TOKEN: Record<string, string> = {
  error: "--destructive",
  warning: "--warning",
  info: "--info",
  neutral: "--muted-foreground",
};

const SEVERITY_ORDER = ["fatal", "error", "warn", "info", "debug", "trace", "unspecified"];

export type MetricMode = TimeSeriesMode | "value" | "table";

/** Metric or query-language series: a chart, a single value (the last point of the first series) or a table. */
function SeriesView({
  series,
  name,
  height,
  mode,
  asTable,
  format,
}: {
  series: Series[];
  name: string;
  height: number;
  mode: MetricMode;
  asTable?: boolean;
  format?: (n: number) => string;
}) {
  if (series.length === 0 || series.every((s) => s.points.length === 0))
    return <EmptyState variant="no-results" title={t("ext.no_series")} />;
  const cols = pointColumns(
    series.map((s) => ({ label: seriesLabel(s.labels, name), points: s.points })),
    (p) => p[1],
  );
  if (mode === "value" && !asTable) {
    const last = [...series[0].points].reverse().find((p) => p[1] != null)?.[1] ?? null;
    return (
      <div className="flex h-full flex-col justify-center gap-1">
        <span className="font-medium text-3xl tabular-nums tracking-tight">
          {last == null ? "–" : (format ?? fmtNumber)(last)}
        </span>
        <span className="truncate text-meta text-muted-foreground">{cols.labels[0]}</span>
      </div>
    );
  }
  if (asTable || mode === "table")
    return (
      <DataTable
        caption={name}
        columns={[t("ext.time"), ...cols.labels]}
        rows={cols.xs.map((x, i) => [timeText(x * 1000), ...cols.ys.map((y) => y[i])])}
        numeric={(i) => i > 0}
      />
    );
  return (
    <TimeSeries
      cols={cols}
      mode={mode === "value" ? "line" : mode}
      label={name}
      height={Math.max(height - legendPx(series.length), 60)}
      legend={series.length > 1}
      format={format}
    />
  );
}

function TraceRows({ traces, name }: { traces: FedTrace[]; name: string }) {
  const params = useParams({ strict: false }) as { org: string; project: string; env: string };
  const several = new Set(traces.map((x) => x.source)).size > 1;
  if (traces.length === 0)
    return <EmptyState variant="no-results" title={t("obs_tile.no_traces")} />;
  return (
    <ul className="flex flex-col" aria-label={name}>
      {traces.map((x) => (
        <li key={x.trace_id}>
          <Link
            to="/$org/$project/$env/traces/$traceId"
            params={{ ...params, traceId: x.trace_id }}
            className="flex h-9 min-w-0 items-center gap-3 rounded-md px-2 text-sm outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
          >
            <span
              aria-hidden
              className={cn(
                "size-1.5 shrink-0 rounded-full",
                x.error_count > 0 ? "bg-destructive" : "bg-success",
              )}
            />
            <span className="min-w-0 flex-1 truncate" title={x.root_name ?? x.trace_id}>
              {x.root_name || x.trace_id}
              <span className="ms-2 text-muted-foreground">{x.root_service}</span>
            </span>
            {several && <SourceChip name={x.source} />}
            <time className="hidden shrink-0 text-meta text-muted-foreground tabular-nums sm:block">
              {timeText(x.start_ms)}
            </time>
            <span className="w-16 shrink-0 text-end tabular-nums">
              {fmtDuration(x.duration_ms)}
            </span>
          </Link>
        </li>
      ))}
    </ul>
  );
}

function LogRows({ logs, name }: { logs: FedLog[]; name: string }) {
  const several = new Set(logs.map((x) => x.source)).size > 1;
  if (logs.length === 0) return <EmptyState variant="no-results" title={t("obs_tile.no_logs")} />;
  return (
    <ol className="flex flex-col" aria-label={name}>
      {logs.map((l, i) => {
        const r = fedLogRow(l);
        return (
          // biome-ignore lint/suspicious/noArrayIndexKey: log lines may repeat
          <li key={i} className="flex h-8 min-w-0 items-center gap-3 border-b px-1 last:border-b-0">
            <time className="shrink-0 text-meta text-muted-foreground tabular-nums">
              {new Date(r.ts).toLocaleTimeString(undefined, {
                hour: "2-digit",
                minute: "2-digit",
                second: "2-digit",
              })}
            </time>
            <StatusBadge
              plain
              tone={severityTone(r.severity)}
              label={r.severity}
              className="w-14 text-meta"
            />
            {r.service && (
              <span className="hidden w-24 shrink-0 truncate text-meta text-muted-foreground sm:block">
                {r.service}
              </span>
            )}
            <span className="min-w-0 flex-1 truncate font-mono text-mono" title={r.body}>
              {r.body}
            </span>
            {several && <SourceChip name={l.source} />}
          </li>
        );
      })}
    </ol>
  );
}

const VITAL_TONE: Record<NonNullable<Vital["rating"]>, Tone> = {
  good: "success",
  needs_improvement: "warning",
  poor: "error",
};

/** p75 of each vital: CLS is unitless, the rest are milliseconds. */
export const fmtVital = (v: Pick<Vital, "name" | "p75">) =>
  v.p75 == null ? "–" : v.name === "cls" ? v.p75.toFixed(2) : fmtDuration(v.p75);

function VitalsView({ vitals }: { vitals: Vital[] }) {
  if (vitals.every((v) => v.count === 0))
    return <EmptyState variant="no-results" title={t("obs_tile.no_vitals")} />;
  return (
    <dl className="grid h-full grid-cols-2 gap-2 sm:grid-cols-3 lg:grid-cols-5">
      {vitals.map((v) => {
        const ni = Math.max(v.count - v.good - v.poor, 0);
        return (
          <div key={v.name} className="flex min-w-0 flex-col gap-1.5 rounded-md bg-muted/40 p-3">
            <dt className="flex items-center justify-between gap-2 text-meta text-muted-foreground">
              <span>{t(`obs_tile.vital_${v.name}` as MessageKey)}</span>
              {v.rating && (
                <StatusBadge
                  plain
                  tone={VITAL_TONE[v.rating]}
                  label={t(`obs_tile.rating_${v.rating}` as MessageKey)}
                  className="text-meta"
                />
              )}
            </dt>
            <dd className="font-medium text-2xl tabular-nums tracking-tight">{fmtVital(v)}</dd>
            {v.count > 0 && (
              <dd className="flex flex-col gap-1">
                <div
                  className="flex h-1.5 overflow-hidden rounded-full bg-muted"
                  role="img"
                  aria-label={t("obs_tile.vital_split", {
                    good: Math.round((v.good / v.count) * 100),
                    poor: Math.round((v.poor / v.count) * 100),
                  })}
                >
                  <span className="bg-success" style={{ width: `${(v.good / v.count) * 100}%` }} />
                  <span className="bg-warning" style={{ width: `${(ni / v.count) * 100}%` }} />
                  <span
                    className="bg-destructive"
                    style={{ width: `${(v.poor / v.count) * 100}%` }}
                  />
                </div>
                <span className="text-meta text-muted-foreground tabular-nums">
                  {t("obs_tile.samples", { n: fmtCompact(v.count) })}
                </span>
              </dd>
            )}
          </div>
        );
      })}
    </dl>
  );
}

/** `krm_` id → monitor name, read once per env when a tile shows node series. */
function useMonitorNames(envId: string, enabled: boolean): Map<string, string> {
  const q = useOpQuery<{ values: { value: string; label?: string }[] }>(
    "dashboards.variable_values",
    { env_id: envId, kind: "krm_monitor" },
    { staleTime: 60_000, enabled },
  );
  const values = useRemembered(`monitors:${envId}`, q.data?.values);
  return useMemo(() => new Map(values.map((v) => [v.value, v.label ?? v.value])), [values]);
}

export const withMonitorNames = (series: Series[], names: Map<string, string>): Series[] =>
  names.size === 0
    ? series
    : series.map((s) =>
        s.labels.monitor && names.has(s.labels.monitor)
          ? { ...s, labels: { ...s.labels, monitor: names.get(s.labels.monitor) as string } }
          : s,
      );

/** Top processes from the stream: the newest CPU and memory point of each process, sorted and cut like the tile. */
export function liveProcesses(streams: LiveSeries[][], c: ObsConfig): ProcessRow[] {
  const rows = new Map<string, ProcessRow>();
  const lastOf = (s: LiveSeries) => [...s.points].reverse().find((p) => p[1] != null)?.[1] ?? null;
  (["cpu", "memory"] as const).forEach((k, i) => {
    for (const s of streams[i] ?? []) {
      const v = lastOf(s);
      if (v == null) continue;
      const key = `${s.labels.monitor ?? ""}/${s.labels["process.pid"] ?? ""}`;
      const row = rows.get(key) ?? {
        monitor: s.labels.monitor ?? "",
        pid: s.labels["process.pid"] ?? "",
        name: s.labels["process.name"] ?? "",
        cpu: null,
        memory: null,
      };
      rows.set(key, { ...row, [k]: v });
    }
  });
  const by = c.by === "memory" ? "memory" : "cpu";
  return [...rows.values()]
    .sort((a, b) => (b[by] ?? -1) - (a[by] ?? -1))
    .slice(0, typeof c.limit === "number" ? c.limit : 10);
}
const NODE_TONE: Record<NodeRow["state"], Tone> = {
  online: "success",
  degraded: "warning",
  offline: "error",
  pending: "info",
  disabled: "neutral",
};

function NodeStatusView({ rows, name }: { rows: NodeRow[]; name: string }) {
  if (rows.length === 0) return <EmptyState variant="no-results" title={t("obs_tile.no_nodes")} />;
  const counts = new Map<NodeRow["state"], number>();
  for (const r of rows) counts.set(r.state, (counts.get(r.state) ?? 0) + 1);
  return (
    <div className="flex h-full min-h-0 flex-col gap-2">
      <p className="flex shrink-0 flex-wrap gap-x-4 gap-y-1 text-meta text-muted-foreground">
        {[...counts].map(([state, n]) => (
          <StatusBadge
            key={state}
            plain
            tone={NODE_TONE[state]}
            label={`${t(`obs_tile.node_${state}` as MessageKey)} ${n}`}
            className="text-meta tabular-nums"
          />
        ))}
      </p>
      <ul className="flex min-h-0 flex-1 flex-col overflow-y-auto" aria-label={name}>
        {rows.map((r) => (
          <li
            key={r.id}
            className="flex h-9 min-w-0 items-center gap-3 border-b px-1 text-sm last:border-b-0"
          >
            <StatusBadge
              plain
              tone={NODE_TONE[r.state]}
              label={t(`obs_tile.node_${r.state}` as MessageKey)}
              className="w-20 shrink-0 text-meta"
            />
            <span className="min-w-0 flex-1 truncate" title={r.state_reason ?? r.name}>
              {r.name}
              {r.hostname && r.hostname !== r.name && (
                <span className="ms-2 text-muted-foreground">{r.hostname}</span>
              )}
            </span>
            <span className="hidden shrink-0 text-meta text-muted-foreground sm:block">
              {[r.os, r.arch].filter(Boolean).join(" · ")}
            </span>
            <time
              className="w-28 shrink-0 truncate whitespace-nowrap text-end text-meta text-muted-foreground tabular-nums"
              dateTime={r.last_seen_at ?? undefined}
            >
              {r.last_seen_at ? formatAgo(r.last_seen_at) : "–"}
            </time>
          </li>
        ))}
      </ul>
    </div>
  );
}

const fmtBytes = (n: number) => {
  const units = ["B", "KB", "MB", "GB", "TB"];
  let v = n;
  let i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return `${v < 10 && i > 0 ? v.toFixed(1) : Math.round(v)} ${units[i]}`;
};

function ProcessesView({
  rows,
  names,
  name,
}: {
  rows: ProcessRow[];
  names: Map<string, string>;
  name: string;
}) {
  if (rows.length === 0)
    return <EmptyState variant="no-results" title={t("obs_tile.no_processes")} />;
  const several = new Set(rows.map((r) => r.monitor)).size > 1;
  return (
    <table className="w-full table-fixed text-sm" aria-label={name}>
      <thead className="text-meta text-muted-foreground">
        <tr className="h-8 border-b text-start">
          <th className="text-start font-normal">{t("obs_tile.process")}</th>
          {several && (
            <th className="hidden w-32 text-start font-normal sm:table-cell">
              {t("obs_tile.node")}
            </th>
          )}
          <th className="w-16 text-end font-normal">{t("obs_tile.pid")}</th>
          <th className="w-16 text-end font-normal">{t("obs_tile.cpu")}</th>
          <th className="w-20 text-end font-normal">{t("obs_tile.memory")}</th>
        </tr>
      </thead>
      <tbody>
        {rows.map((r) => (
          <tr key={`${r.monitor}/${r.pid}`} className="h-8 border-b last:border-b-0">
            <td className="truncate font-mono text-mono" title={r.name}>
              {r.name || "–"}
            </td>
            {several && (
              <td className="hidden truncate text-muted-foreground sm:table-cell">
                {names.get(r.monitor) ?? r.monitor}
              </td>
            )}
            <td className="text-end text-muted-foreground tabular-nums">{r.pid}</td>
            <td className="text-end tabular-nums">{r.cpu == null ? "–" : fmtPct(r.cpu * 100)}</td>
            <td className="text-end tabular-nums">{r.memory == null ? "–" : fmtBytes(r.memory)}</td>
          </tr>
        ))}
      </tbody>
    </table>
  );
}

// ---- the add / edit dialog ----

export interface ObsTileValue {
  type: ObsTileType;
  title: string;
  config: ObsConfig;
  mode?: MetricMode;
}

const SEVERITY_MIN = [
  ["", "obs_tile.sev_any"],
  ["5", "obs_tile.sev_debug"],
  ["9", "obs_tile.sev_info"],
  ["13", "obs_tile.sev_warn"],
  ["17", "obs_tile.sev_error"],
  ["21", "obs_tile.sev_fatal"],
] as const;
const BREAKDOWNS: Record<"trace_stats" | "log_volume", string[]> = {
  trace_stats: ["none", "service", "span_name", "source"],
  log_volume: ["severity", "service", "source", "none"],
};
const AGGS = ["sum", "avg", "min", "max", "count"];
const KRM_AGGS = ["avg", "min", "max", "sum", "count", "last", "p95", "rate", "increase"];
// biome-ignore lint/suspicious/noTemplateCurlyInString: the dashboard param syntax users type
const MONITOR_PARAM = "${monitor}";
const NODE_STATES = ["", "online", "degraded", "offline", "pending", "disabled"] as const;
const METRIC_MODES: MetricMode[] = ["line", "area", "bar", "stacked", "value", "table"];

/** The nodes of a node tile: the env's monitors or the dashboard's `${monitor}` param, `a|b` when several. */
function MonitorPicker({
  value,
  names,
  onChange,
}: {
  value: string;
  names: Map<string, string>;
  onChange: (v: string) => void;
}) {
  const picked = value.split("|").filter(Boolean);
  const options = [
    { value: MONITOR_PARAM, label: t("obs_tile.monitor_param") },
    ...[...names].map(([id, name]) => ({ value: id, label: name })),
    // a saved id or name the env no longer lists stays pickable
    ...picked
      .filter((v) => v !== MONITOR_PARAM && !names.has(v))
      .map((v) => ({ value: v, label: v })),
  ];
  return (
    <Picker
      label={t("obs_tile.monitor")}
      className="w-full"
      multiple
      options={options}
      value={picked}
      placeholder={t("dash.param_any")}
      onChange={(vs) => onChange(vs.join("|"))}
    />
  );
}

/** Adds or edits an observability tile: what it shows, where from, its filters or query, its title. */
export function ObsTileDialog({
  open,
  envId,
  initial,
  onClose,
  onSave,
}: {
  open: boolean;
  envId: string;
  initial?: Tile;
  onClose: () => void;
  onSave: (v: ObsTileValue) => Promise<unknown>;
}) {
  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-xl">
        {open && <ObsForm envId={envId} initial={initial} onClose={onClose} onSave={onSave} />}
      </DialogPopup>
    </Dialog>
  );
}

const num = (s: string) => (s.trim() === "" || !Number.isFinite(Number(s)) ? undefined : Number(s));

function ObsForm({
  envId,
  initial,
  onClose,
  onSave,
}: {
  envId: string;
  initial?: Tile;
  onClose: () => void;
  onSave: (v: ObsTileValue) => Promise<unknown>;
}) {
  const init = (initial?.config ?? {}) as ObsConfig;
  const [type, setType] = useState<ObsTileType>(
    initial && isObsTile(initial) ? (initial.type as ObsTileType) : "trace_stats",
  );
  const [source, setSource] = useState(init.source ?? "all");
  const [signal, setSignal] = useState<"otel" | "krm">(init.signal === "krm" ? "krm" : "otel");
  const [query, setQuery] = useState(init.traceql ?? init.promql ?? "");
  const [useQuery, setUseQuery] = useState(!!(init.traceql || init.promql));
  const [f, setF] = useState({
    service: init.service ?? "",
    span_name: init.span_name ?? "",
    errors: init.status === "error",
    min_duration_ms: init.min_duration_ms == null ? "" : String(init.min_duration_ms),
    breakdown: init.breakdown ?? "",
    order: init.order ?? "latest",
    limit: init.limit == null ? "" : String(init.limit),
    min_severity: init.min_severity == null ? "" : String(init.min_severity),
    contains: init.contains ?? "",
    name: init.name ?? "",
    aggregation: init.aggregation ?? (init.signal === "krm" ? "avg" : "sum"),
    by: (Array.isArray(init.by) ? init.by : []).join(", "),
    sort: init.by === "memory" ? "memory" : "cpu",
    monitor: init.monitor ?? "",
    state: init.state ?? "",
    label: init.label ?? "",
    page: init.page ?? "",
    device: init.device ?? "",
    country: init.country ?? "",
  });
  const set = (k: keyof typeof f) => (v: string | boolean) => setF((x) => ({ ...x, [k]: v }));
  const [title, setTitle] = useState(initial?.title ?? "");
  const [mode, setMode] = useState<MetricMode>(
    (initial?.viz?.mode as MetricMode | undefined) ?? "line",
  );
  const [busy, setBusy] = useState(false);
  const sources = useOpQuery<{ sources: ObsSource[] }>(
    "obs.sources",
    { env_id: envId },
    { staleTime: 60_000 },
  );
  const trace = type === "trace_stats" || type === "trace_list";
  const log = type === "log_volume" || type === "log_stream";
  const node = type === "node_status" || type === "top_processes";
  const monitorNames = useMonitorNames(envId, node);
  const krm = type === "metric" && signal === "krm";
  const langOk = trace || (type === "metric" && !krm);
  const lang = langOk && useQuery;
  const breakdowns = type === "trace_stats" || type === "log_volume" ? BREAKDOWNS[type] : null;
  const remote = (sources.data?.sources ?? []).filter((s) => s.type !== "local");

  function config(): ObsConfig {
    const c: ObsConfig = {};
    if (type !== "web_vitals" && !node && !krm && source !== "all") c.source = source;
    if (lang) {
      // the query languages run on Ket's own data only
      c.source = "local";
      if (type === "metric") c.promql = query.trim();
      else c.traceql = query.trim();
      if (type === "trace_list" && f.limit) c.limit = num(f.limit);
      return c;
    }
    const text = (k: keyof ObsConfig, v: string) => {
      if (v.trim()) (c as Record<string, unknown>)[k] = v.trim();
    };
    if (trace) {
      text("service", f.service);
      text("span_name", f.span_name);
      if (f.errors) c.status = "error";
      c.min_duration_ms = num(f.min_duration_ms);
    }
    if (log) {
      text("service", f.service);
      text("contains", f.contains);
      c.min_severity = num(f.min_severity);
    }
    if (breakdowns && f.breakdown) c.breakdown = f.breakdown;
    if (type === "trace_list") c.order = f.order as "latest" | "slowest";
    if ((type === "trace_list" || type === "log_stream") && f.limit) c.limit = num(f.limit);
    if (type === "metric") {
      text("name", f.name);
      if (krm) c.signal = "krm";
      c.aggregation = krm || AGGS.includes(f.aggregation) ? f.aggregation : "sum";
      if (init.matchers?.length) c.matchers = init.matchers;
      const by = f.by
        .split(",")
        .map((x) => x.trim())
        .filter(Boolean);
      if (by.length) c.by = by;
    }
    if (node) text("monitor", f.monitor);
    if (type === "node_status") {
      text("state", f.state);
      text("label", f.label);
    }
    if (type === "top_processes") {
      c.by = f.sort;
      if (f.limit) c.limit = num(f.limit);
    }
    if (type === "web_vitals") {
      text("page", f.page);
      text("device", f.device);
      text("country", f.country);
    }
    return Object.fromEntries(Object.entries(c).filter(([, v]) => v !== undefined)) as ObsConfig;
  }

  async function submit(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    try {
      await onSave({
        type,
        title: title.trim(),
        config: config(),
        ...(type === "metric" ? { mode } : {}),
      });
      onClose();
    } catch {
      // the caller shows the error
    } finally {
      setBusy(false);
    }
  }

  const missingMetric = type === "metric" && !(lang ? query.trim() : f.name.trim());
  const missingQuery = lang && !query.trim();

  return (
    <form onSubmit={(e) => void submit(e)}>
      <DialogHeader>
        <DialogTitle>{initial ? t("obs_tile.edit") : t("obs_tile.add")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        <div className="flex flex-wrap items-end gap-3">
          <Field className="w-48">
            <FieldLabel>{t("obs_tile.kind")}</FieldLabel>
            <Choice
              label={t("obs_tile.kind")}
              value={type}
              className="w-full"
              options={OBS_TILE_TYPES.map((k) => ({
                value: k,
                label: t(`obs_tile.kind_${k}` as MessageKey),
              }))}
              onChange={(v) => setType(v as ObsTileType)}
            />
          </Field>
          {type === "metric" && (
            <Field className="w-40">
              <FieldLabel>{t("obs_tile.signal")}</FieldLabel>
              <Choice
                label={t("obs_tile.signal")}
                value={signal}
                className="w-full"
                options={[
                  { value: "otel", label: t("obs_tile.signal_otel") },
                  { value: "krm", label: t("obs_tile.signal_krm") },
                ]}
                onChange={(v) => {
                  setSignal(v as "otel" | "krm");
                  // each signal's own default aggregation; one the other signal lacks goes back to it
                  setF((x) => ({
                    ...x,
                    aggregation:
                      v === "krm"
                        ? x.aggregation === "sum"
                          ? "avg"
                          : x.aggregation
                        : AGGS.includes(x.aggregation)
                          ? x.aggregation
                          : "sum",
                  }));
                }}
              />
            </Field>
          )}
          {type !== "web_vitals" && !lang && !node && !krm && (
            <Field className="min-w-44 flex-1">
              <FieldLabel>{t("obs_tile.source")}</FieldLabel>
              <Picker
                label={t("obs_tile.source")}
                className="w-full"
                value={source}
                onChange={(v) => setSource(v ?? "all")}
                options={[
                  { value: "all", label: t("obs_tile.source_all") },
                  { value: "local", label: sourceLabel("local") },
                  ...remote.map((s) => ({
                    value: s.name,
                    label: s.name,
                    hint: s.kind === s.name ? undefined : s.kind,
                    icon: kindIcon(s.kind),
                  })),
                ]}
              />
            </Field>
          )}
        </div>

        {langOk && (
          <SegmentedControl size="sm" aria-label={t("obs_tile.query_mode")}>
            {[false, true].map((q) => (
              <SegmentedControlItem
                key={String(q)}
                type="button"
                aria-pressed={useQuery === q}
                data-pressed={useQuery === q ? "" : undefined}
                onClick={() => setUseQuery(q)}
              >
                {q
                  ? type === "metric"
                    ? "PromQL"
                    : "TraceQL"
                  : t(type === "metric" ? "obs_tile.mode_metric" : "obs_tile.mode_filters")}
              </SegmentedControlItem>
            ))}
          </SegmentedControl>
        )}

        {lang ? (
          <Field>
            <FieldLabel>{type === "metric" ? "PromQL" : "TraceQL"}</FieldLabel>
            <Textarea
              required
              rows={4}
              maxLength={16_000}
              spellCheck={false}
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              className="font-mono"
              placeholder={
                type === "metric"
                  ? "sum by (service_name) (rate(http_server_request_duration_seconds_count[5m]))"
                  : type === "trace_stats"
                    ? '{ resource.service.name = "checkout" } | rate() by (name)'
                    : "{ duration > 1s && status = error }"
              }
            />
            <FieldDescription>{t("obs_tile.query_hint")}</FieldDescription>
          </Field>
        ) : (
          <>
            {(trace || log) && (
              <div className="grid grid-cols-2 gap-3">
                <Field>
                  <FieldLabel>{t("obs_tile.service")}</FieldLabel>
                  <Input
                    value={f.service}
                    onChange={(e) => set("service")(e.target.value)}
                    placeholder="checkout"
                  />
                </Field>
                {trace ? (
                  <Field>
                    <FieldLabel>{t("obs_tile.span_name")}</FieldLabel>
                    <Input
                      value={f.span_name}
                      onChange={(e) => set("span_name")(e.target.value)}
                      placeholder="POST /cart"
                    />
                  </Field>
                ) : (
                  <Field>
                    <FieldLabel>{t("obs_tile.min_severity")}</FieldLabel>
                    <Choice
                      label={t("obs_tile.min_severity")}
                      value={f.min_severity}
                      className="w-full"
                      options={SEVERITY_MIN.map(([v, k]) => ({ value: v, label: t(k) }))}
                      onChange={set("min_severity")}
                    />
                  </Field>
                )}
              </div>
            )}
            {trace && (
              <div className="flex flex-wrap items-end gap-3">
                <Field className="w-40">
                  <FieldLabel>{t("obs_tile.min_duration")}</FieldLabel>
                  <Input
                    type="number"
                    min={0}
                    value={f.min_duration_ms}
                    onChange={(e) => set("min_duration_ms")(e.target.value)}
                    placeholder="0"
                  />
                </Field>
                <Field className="flex-row items-center gap-2 pb-1.5">
                  <Switch
                    checked={f.errors}
                    onCheckedChange={(v) => set("errors")(v)}
                    aria-label={t("obs_tile.errors_only")}
                  />
                  <span className="text-sm">{t("obs_tile.errors_only")}</span>
                </Field>
              </div>
            )}
            {log && (
              <Field>
                <FieldLabel>{t("obs_tile.contains")}</FieldLabel>
                <Input value={f.contains} onChange={(e) => set("contains")(e.target.value)} />
              </Field>
            )}
            {type === "metric" && (
              <>
                <Field>
                  <FieldLabel>{t("obs_tile.metric_name")}</FieldLabel>
                  <Input
                    required
                    value={f.name}
                    onChange={(e) => set("name")(e.target.value)}
                    placeholder={krm ? "system.cpu.utilization" : "http.server.request.duration"}
                    className="font-mono"
                  />
                </Field>
                <div className="grid grid-cols-2 gap-3">
                  <Field>
                    <FieldLabel>{t("obs_tile.aggregation")}</FieldLabel>
                    <Choice
                      label={t("obs_tile.aggregation")}
                      value={f.aggregation}
                      className="w-full"
                      options={(krm ? KRM_AGGS : AGGS).map((a) => ({ value: a, label: a }))}
                      onChange={set("aggregation")}
                    />
                  </Field>
                  <Field>
                    <FieldLabel>{t("obs_tile.group_by")}</FieldLabel>
                    <Input
                      value={f.by}
                      onChange={(e) => set("by")(e.target.value)}
                      placeholder={krm ? "monitor, cpu" : "service.name, http.route"}
                    />
                  </Field>
                </div>
              </>
            )}
            {node && (
              <div className="grid grid-cols-2 gap-3">
                <Field>
                  <FieldLabel>{t("obs_tile.monitor")}</FieldLabel>
                  <MonitorPicker value={f.monitor} names={monitorNames} onChange={set("monitor")} />
                </Field>
                {type === "node_status" ? (
                  <Field>
                    <FieldLabel>{t("obs_tile.node_state")}</FieldLabel>
                    <Choice
                      label={t("obs_tile.node_state")}
                      value={f.state}
                      className="w-full"
                      options={NODE_STATES.map((v) => ({
                        value: v,
                        label: t(v ? (`obs_tile.node_${v}` as MessageKey) : "obs_tile.sev_any"),
                      }))}
                      onChange={set("state")}
                    />
                  </Field>
                ) : (
                  <Field>
                    <FieldLabel>{t("obs_tile.sort_by")}</FieldLabel>
                    <Choice
                      label={t("obs_tile.sort_by")}
                      value={f.sort}
                      className="w-full"
                      options={["cpu", "memory"].map((v) => ({
                        value: v,
                        label: t(`obs_tile.${v}` as MessageKey),
                      }))}
                      onChange={set("sort")}
                    />
                  </Field>
                )}
                {type === "node_status" && (
                  <Field className="col-span-2">
                    <FieldLabel>{t("obs_tile.node_label")}</FieldLabel>
                    <Input
                      value={f.label}
                      onChange={(e) => set("label")(e.target.value)}
                      placeholder="role=web"
                      className="font-mono"
                    />
                  </Field>
                )}
              </div>
            )}
            {type === "web_vitals" && (
              <div className="grid grid-cols-3 gap-3">
                <Field>
                  <FieldLabel>{t("obs_tile.page")}</FieldLabel>
                  <Input
                    value={f.page}
                    onChange={(e) => set("page")(e.target.value)}
                    placeholder="/pricing"
                  />
                </Field>
                <Field>
                  <FieldLabel>{t("obs_tile.device")}</FieldLabel>
                  <Input
                    value={f.device}
                    onChange={(e) => set("device")(e.target.value)}
                    placeholder="mobile"
                  />
                </Field>
                <Field>
                  <FieldLabel>{t("obs_tile.country")}</FieldLabel>
                  <Input
                    value={f.country}
                    onChange={(e) => set("country")(e.target.value)}
                    placeholder="DE"
                    maxLength={8}
                  />
                </Field>
              </div>
            )}
          </>
        )}

        {(breakdowns ||
          type === "trace_list" ||
          type === "log_stream" ||
          type === "top_processes" ||
          type === "metric") && (
          <div className="flex flex-wrap items-end gap-3">
            {breakdowns && !lang && (
              <Field className="w-44">
                <FieldLabel>{t("obs_tile.breakdown")}</FieldLabel>
                <Choice
                  label={t("obs_tile.breakdown")}
                  value={f.breakdown || breakdowns[0]}
                  className="w-full"
                  options={breakdowns.map((b) => ({
                    value: b,
                    label: t(`obs_tile.by_${b}` as MessageKey),
                  }))}
                  onChange={set("breakdown")}
                />
              </Field>
            )}
            {type === "trace_list" && !lang && (
              <Field className="w-40">
                <FieldLabel>{t("obs_tile.order")}</FieldLabel>
                <Choice
                  label={t("obs_tile.order")}
                  value={f.order}
                  className="w-full"
                  options={["latest", "slowest"].map((o) => ({
                    value: o,
                    label: t(`obs_tile.order_${o}` as MessageKey),
                  }))}
                  onChange={set("order")}
                />
              </Field>
            )}
            {(type === "trace_list" || type === "log_stream" || type === "top_processes") && (
              <Field className="w-28">
                <FieldLabel>{t("obs_tile.limit")}</FieldLabel>
                <Input
                  type="number"
                  min={1}
                  max={type === "trace_list" ? 100 : type === "top_processes" ? 50 : 500}
                  value={f.limit}
                  onChange={(e) => set("limit")(e.target.value)}
                  placeholder={
                    type === "trace_list" ? "20" : type === "top_processes" ? "10" : "50"
                  }
                />
              </Field>
            )}
            {type === "metric" && (
              <Field className="w-36">
                <FieldLabel>{t("ext.display")}</FieldLabel>
                <Choice
                  label={t("ext.display")}
                  value={mode}
                  className="w-full"
                  options={METRIC_MODES.map((m) => ({
                    value: m,
                    label: t(
                      m === "value" ? "obs_tile.mode_value" : (`ext.mode_${m}` as MessageKey),
                    ),
                  }))}
                  onChange={(v) => setMode(v as MetricMode)}
                />
              </Field>
            )}
          </div>
        )}

        <Field>
          <FieldLabel>
            {t("dash.tile_title")}{" "}
            <span className="font-normal text-muted-foreground">{t("dash.optional")}</span>
          </FieldLabel>
          <Input value={title} onChange={(e) => setTitle(e.target.value)} maxLength={200} />
        </Field>
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        <Button type="submit" loading={busy} disabled={missingMetric || missingQuery}>
          {t("common.save")}
        </Button>
      </DialogFooter>
    </form>
  );
}
