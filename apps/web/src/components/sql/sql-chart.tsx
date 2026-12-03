// A SQL result as a chart (15 §4) on the shared chart components (DESIGN.md "Charts"): a time x line/area is the
// uPlot <TimeSeries>; bars, categorical lines, pie/donut, scatter, treemap and gauge are ECharts (<EChart>, lazy);
// bar list, number and heatmap are HTML (<BarList>, <KpiCard>, <HeatGrid>), the weekday × hour heatmap the SVG
// <TimeHeatmap>. The same component draws the SQL page, dashboard SQL tiles and frozen report runs; <ChartControls>
// edits its `viz`.
import {
  CalendarClock,
  ChartArea,
  ChartBar,
  ChartColumn,
  ChartLine,
  ChartPie,
  ChartScatter,
  Donut,
  Gauge,
  Grid3x3,
  Hash,
  LayoutGrid,
  Plus,
  RotateCcw,
  SlidersHorizontal,
  X,
} from "lucide-react";
import { type ReactNode, useCallback, useMemo } from "react";
import { BarList } from "@/components/charts/bar-list";
import { DataTable } from "@/components/charts/chart-frame";
import { EChart } from "@/components/charts/echart";
import {
  fmtBucket,
  fmtCompact,
  fmtNumber,
  safeTimeZone,
  valueFormat,
} from "@/components/charts/format";
import { calendarWeeks, HeatGrid, weekdayHour, weekdayNames } from "@/components/charts/heat-grid";
import {
  cartesianOption,
  type GaugeBand,
  type GaugeTone,
  gaugeOption,
  pieOption,
  scatterOption,
  type TreeNode,
  treemapOption,
} from "@/components/charts/options";
import { TimeHeatmap as TimeHeatmapChart } from "@/components/charts/time-heatmap";
import { TimeSeries } from "@/components/charts/time-series";
import { Choice } from "@/components/data/parts";
import { KpiCard } from "@/components/kpi";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Picker } from "@/components/ui/picker";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Switch } from "@/components/ui/switch";
import { Tip } from "@/components/ui/tooltip";
import { locale, type MessageKey, t } from "@/lib/i18n";
import { peakFacts } from "@/lib/insights/time-heatmap";
import type { TimeHeatmapResult } from "@/lib/insights/types";
import {
  type AxisFormat,
  cellNumber,
  cellText,
  chartData,
  colIndex,
  epochMs,
  guessInterval,
  isNumericType,
  isTimeType,
  NONE_LABEL,
  normalizeViz,
  retarget,
  SINGLE_MEASURE,
  type SqlResult,
  VIZ_TYPES,
  type Viz,
  type VizType,
} from "@/lib/sql";
import { cn } from "@/lib/utils";

/** Points drawn per scatter (15 §4: server-sampled ≤ 20k). */
const MAX_POINTS = 20_000;

/** The accessible name of a chart: "Chart of n by event". */
export function vizLabel(v: Viz): string {
  const y = v.y?.length ? v.y.join(", ") : t("sqlc.count");
  return v.x && v.type !== "number" && v.type !== "gauge"
    ? t("sql.chart_label", { y, x: v.x })
    : t("sqlc.label_y", { y });
}

export function SqlChart({
  result,
  viz: raw,
  label,
  height = 300,
  timeZone: tzIn,
}: {
  result: SqlResult;
  viz: Viz;
  label: string;
  height?: number;
  timeZone?: string;
}) {
  const viz = useMemo(() => {
    const v = normalizeViz(raw);
    // one measure for the single-measure types; a number compares two columns and ignores the split
    if (SINGLE_MEASURE.has(v.type)) return { ...v, y: v.y?.slice(0, 1) };
    if (v.type === "number") return { ...v, split: undefined, y: v.y?.slice(0, 2) };
    return v;
  }, [raw]);
  const fmt = useMemo(() => valueFormat(viz.format, viz.currency), [viz.format, viz.currency]);
  const data = useMemo(() => chartData(result, viz, t("chart.other")), [result, viz]);
  const tz = data.dateOnly ? "UTC" : safeTimeZone(tzIn);
  const interval = data.time ? guessInterval(data.xs) : undefined;
  // pie and donut label their slices, so their legend is opt-in
  const legend = viz.legend ?? !LEGEND_OFF.has(viz.type);
  const xLabels = useMemo(
    () => (data.time ? data.xs.map((x) => fmtBucket(x, interval, tz)) : data.labels),
    [data, interval, tz],
  );
  const table = useCallback(
    () => (
      <DataTable
        caption={label}
        columns={[viz.x ?? "", ...data.names]}
        rows={xLabels.map((l, i) => [
          l,
          ...data.ys.map((s) => (s[i] == null ? null : fmt(s[i] as number))),
        ])}
      />
    ),
    [label, viz.x, data, xLabels, fmt],
  );

  const option = useCallback(
    (th: Parameters<typeof cartesianOption>[1]) => {
      switch (viz.type) {
        case "pie":
        case "donut":
          return pieOption(
            {
              slices: data.labels.map((name, i) => ({ name, value: data.ys[0]?.[i] ?? 0 })),
              donut: viz.type === "donut",
              legend,
              format: fmt,
            },
            th,
          );
        case "treemap":
          return treemapOption({ nodes: treeNodes(data, !!viz.split), format: fmt, label }, th);
        case "gauge":
          return gaugeOption(
            {
              value: headline(data).value,
              name: gaugeName(viz.y?.[0] ?? "", viz.target, fmt),
              min: viz.min,
              max: viz.max,
              target: viz.target,
              bands: viz.bands,
              format: fmt,
            },
            th,
          );
        case "scatter":
          return scatterOption(scatterSpec(result, viz, fmt), th);
        default:
          return cartesianOption(
            {
              kind: viz.type === "bar" ? "bar" : viz.type === "area" ? "area" : "line",
              categories: xLabels,
              series: data.names.map((name, k) => ({ name, values: data.ys[k] })),
              stacked: viz.stacked,
              horizontal: viz.type === "bar" && viz.horizontal,
              log: viz.log,
              legend,
              format: fmt,
            },
            th,
          );
      }
    },
    [viz, data, xLabels, fmt, legend, label, result],
  );

  if (viz.type === "time_heatmap")
    return <TimeHeatmap result={result} viz={viz} label={label} timeZone={tz} />;
  if (viz.type === "scatter")
    return (
      <EChart
        option={option}
        label={label}
        height={height}
        fallback={() => <ScatterTable result={result} viz={viz} label={label} />}
      />
    );
  if (data.labels.length === 0 || data.ys.length === 0)
    return <p className="py-8 text-center text-muted-foreground text-sm">{t("sql.no_rows")}</p>;
  if (data.ys.every((s) => s.every((v) => v == null)))
    return <p className="py-8 text-center text-muted-foreground text-sm">{t("sqlc.no_values")}</p>;

  switch (viz.type) {
    case "number": {
      const h = headline(data);
      return (
        <figure aria-label={label} className="m-0 max-w-sm">
          <KpiCard
            label={viz.y?.[0] ?? label}
            value={h.value}
            previous={h.previous}
            delta={h.previous !== undefined}
            series={h.series}
            format={fmt}
            exact={viz.format && viz.format !== "number" ? fmt : fmtNumber}
          />
        </figure>
      );
    }
    case "bar_list":
      return (
        <div className="max-h-[28rem] overflow-auto">
          <BarList
            label={label}
            format={fmt}
            rows={data.labels.map((l, i) => ({ label: l, value: data.ys[0]?.[i] ?? null }))}
          />
        </div>
      );
    case "heatmap":
      // one date column and one value, no rows: a calendar (weekday × week)
      if (!viz.split && data.time && data.ys.length === 1) {
        const cal = calendarWeeks(data.xs, data.ys[0], tz);
        const day = new Intl.DateTimeFormat(locale, {
          month: "short",
          day: "numeric",
          timeZone: "UTC",
        });
        const every = Math.max(1, Math.ceil(cal.weeks.length / 12));
        return (
          <HeatGrid
            rows={weekdayNames(locale)}
            cols={cal.weeks.map((w) => day.format(new Date(w * 1000)))}
            values={cal.values}
            columnTicks={(c) => c % every === 0}
            label={label}
            format={fmt}
          />
        );
      }
      return (
        <HeatGrid
          rows={data.names}
          cols={data.labels}
          values={data.ys}
          label={label}
          format={fmt}
        />
      );
    case "line":
    case "area":
      if (data.time)
        return (
          <TimeSeries
            cols={{ xs: data.xs, ys: data.ys, labels: data.names }}
            mode={viz.type === "line" ? "line" : viz.stacked ? "stacked" : "area"}
            height={height}
            label={label}
            timeZone={tz}
            interval={interval}
            format={fmt}
            log={viz.log}
            legend={legend}
          />
        );
      break;
  }
  return <EChart option={option} label={label} height={height} fallback={table} />;
}

/** The value a number/gauge shows: the latest bucket (a time x, with the one before as the comparison and the
 * series as a sparkline), else the first value with the second measure as the comparison. */
function headline(data: ReturnType<typeof chartData>): {
  value: number | null;
  previous?: number | null;
  series?: (number | null)[];
} {
  const s = data.ys[0] ?? [];
  if (data.time) {
    const idx = s.flatMap((v, i) => (v == null ? [] : [i]));
    const last = idx.at(-1);
    const prev = idx.at(-2);
    return {
      value: last == null ? null : s[last],
      previous: prev == null ? undefined : s[prev],
      series: s.length > 1 ? s : undefined,
    };
  }
  return {
    value: s[0] ?? null,
    previous: data.ys.length > 1 ? (data.ys[1][0] ?? null) : undefined,
  };
}

function treeNodes(data: ReturnType<typeof chartData>, split: boolean): TreeNode[] {
  return data.labels.map((name, i) => {
    const children = split
      ? data.names
          .map((n, k) => ({ name: n, value: data.ys[k][i] ?? 0 }))
          .filter((c) => c.value > 0)
      : undefined;
    return {
      name,
      value: children ? children.reduce((a, c) => a + c.value, 0) : (data.ys[0]?.[i] ?? 0),
      ...(children ? { children } : {}),
    };
  });
}

/** Scatter points from the raw rows: x/y numeric, an optional size column and colour groups. */
export function scatterSpec(result: SqlResult, viz: Viz, fmt: (n: number) => string) {
  const xi = colIndex(result, viz.x);
  const yi = colIndex(result, viz.y?.[0]);
  const zi = colIndex(result, viz.size);
  const gi = colIndex(result, viz.split);
  const groups = new Map<string, [number, number, number?][]>();
  let lo = Number.POSITIVE_INFINITY;
  let hi = Number.NEGATIVE_INFINITY;
  let n = 0;
  for (const r of result.rows) {
    if (n >= MAX_POINTS) break;
    const x = cellNumber(r[xi]);
    const y = cellNumber(r[yi]);
    if (x == null || y == null) continue;
    const z = zi >= 0 ? (cellNumber(r[zi]) ?? undefined) : undefined;
    if (z != null) {
      lo = Math.min(lo, z);
      hi = Math.max(hi, z);
    }
    const g = gi >= 0 ? cellText(r[gi]) || NONE_LABEL : (viz.y?.[0] ?? "");
    const pts = groups.get(g) ?? [];
    pts.push(z == null ? [x, y] : [x, y, z]);
    groups.set(g, pts);
    n++;
  }
  return {
    groups: [...groups].map(([name, points]) => ({ name, points })),
    xName: viz.x ?? "",
    yName: viz.y?.[0] ?? "",
    sizeRange: zi >= 0 && hi >= lo ? ([lo, hi] as [number, number]) : undefined,
    log: viz.log,
    legend: viz.legend ?? true,
    format: fmt,
    formatX: fmtCompact,
  };
}

function ScatterTable({ result, viz, label }: { result: SqlResult; viz: Viz; label: string }) {
  const spec = scatterSpec(result, viz, fmtNumber);
  const many = spec.groups.length > 1;
  return (
    <DataTable
      caption={label}
      columns={[
        ...(many ? [viz.split ?? ""] : []),
        spec.xName,
        spec.yName,
        ...(viz.size ? [viz.size] : []),
      ]}
      numeric={(i) => i >= (many ? 1 : 0)}
      rows={spec.groups
        .flatMap((g) =>
          g.points.map((p) => [...(many ? [g.name] : []), ...p.map((v) => fmtNumber(v))]),
        )
        .slice(0, 500)}
    />
  );
}

function TimeHeatmap({
  result,
  viz,
  label,
  timeZone,
}: {
  result: SqlResult;
  viz: Viz;
  label: string;
  timeZone?: string;
}) {
  const heat = useMemo((): TimeHeatmapResult | null => {
    // a saved SQL insight run with `row`/`col`/`value` comes shaped by the server (`insights.run`, 15 §3.8)
    const server = (result as { time_heatmap?: TimeHeatmapResult & { error?: string } })
      .time_heatmap;
    if (server && !server.error && Array.isArray(server.segments)) return server;
    const xi = colIndex(result, viz.x);
    const yi = colIndex(result, viz.y?.[0]);
    const times: number[] = [];
    const vals: (number | null)[] = [];
    if (xi >= 0)
      for (const r of result.rows) {
        const ms = epochMs(cellText(r[xi]));
        if (Number.isNaN(ms)) continue;
        times.push(ms / 1000);
        vals.push(yi >= 0 ? (cellNumber(r[yi]) ?? 0) : null);
      }
    if (times.length === 0) return null;
    return weekdayHourResult(weekdayHour(times, vals, timeZone), timeZone);
  }, [result, viz.x, viz.y, timeZone]);
  if (!heat)
    return <p className="py-8 text-center text-muted-foreground text-sm">{t("sql.no_rows")}</p>;
  // SQL values are not necessarily events: tooltips show the number alone
  return <TimeHeatmapChart result={heat} label={label} math="value" />;
}

/** A browser-bucketed weekday × hour grid (Monday first) in the time heatmap's result shape. */
function weekdayHourResult(grid: number[][], timeZone?: string): TimeHeatmapResult {
  const cells: [number, number, number][] = [];
  grid.forEach((row, d) => {
    row.forEach((v, h) => {
      if (v) cells.push([d + 1, h, v]);
    });
  });
  const sum = (xs: number[]) => xs.reduce((a, v) => a + v, 0);
  const days = [1, 2, 3, 4, 5, 6, 7];
  const hours = Array.from({ length: 24 }, (_, h) => h);
  return {
    kind: "time_heatmap",
    axes: "weekday_hour",
    rows: days,
    cols: hours,
    timezone: timeZone,
    segments: [
      {
        key: "all",
        label: null,
        cells,
        row_totals: days.map((d) => [d, sum(grid[d - 1])] as [number, number]),
        col_totals: hours.map((h) => [h, sum(grid.map((r) => r[h]))] as [number, number]),
        total: sum(grid.map(sum)),
        summary: peakFacts(grid, days),
      },
    ],
    meta: { timezone: timeZone, timezone_source: "zone" },
  };
}

const TYPE_ICON: Record<(typeof VIZ_TYPES)[number], ReactNode> = {
  line: <ChartLine />,
  area: <ChartArea />,
  bar: <ChartColumn />,
  bar_list: <ChartBar />,
  pie: <ChartPie />,
  donut: <Donut />,
  scatter: <ChartScatter />,
  number: <Hash />,
  gauge: <Gauge />,
  heatmap: <Grid3x3 />,
  time_heatmap: <CalendarClock />,
  treemap: <LayoutGrid />,
};
const NONE = "__none";
const CATEGORICAL = new Set<VizType>([
  "bar",
  "bar_list",
  "pie",
  "donut",
  "treemap",
  "heatmap",
  "line",
  "area",
]);
const LOGABLE = new Set<VizType>(["line", "area", "bar", "scatter"]);
const LEGEND = new Set<VizType>(["line", "area", "bar", "scatter", "pie", "donut"]);
const LEGEND_OFF = new Set<VizType>(["pie", "donut"]);
const SPLIT_LABEL: Partial<Record<VizType, MessageKey>> = {
  line: "sqlc.split",
  area: "sqlc.split",
  bar: "sqlc.split",
  heatmap: "sqlc.split_rows",
  scatter: "sqlc.split_color",
  treemap: "sqlc.split_group",
};
const X_LABEL: Partial<Record<VizType, MessageKey>> = {
  pie: "sqlc.x_labels",
  donut: "sqlc.x_labels",
  bar_list: "sqlc.x_labels",
  treemap: "sqlc.x_labels",
  heatmap: "sqlc.x_columns",
  time_heatmap: "sqlc.x_time",
};

/** One labelled control of the controls row: every control is 28px high under a 16px label, so the row aligns. */
function Ctl({
  label,
  className,
  children,
}: {
  label: string;
  className?: string;
  children: ReactNode;
}) {
  return (
    <Field className={cn("w-40", className)}>
      <FieldLabel>{label}</FieldLabel>
      {children}
    </Field>
  );
}

function Pick({
  label,
  value,
  options,
  onChange,
  className,
}: {
  label: string;
  value: string;
  options: { value: string; label: string; icon?: ReactNode }[];
  onChange: (v: string) => void;
  className?: string;
}) {
  return (
    <Ctl label={label} className={className}>
      <Choice
        label={label}
        value={value}
        options={options}
        onChange={onChange}
        size="sm"
        className="w-full"
      />
    </Ctl>
  );
}

function Segments<T extends string>({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: T;
  options: { value: T; label: string }[];
  onChange: (v: T) => void;
}) {
  return (
    <Ctl label={label} className="w-auto">
      <SegmentedControl aria-label={label}>
        {options.map((o) => (
          <SegmentedControlItem
            key={o.value}
            aria-pressed={value === o.value}
            data-pressed={value === o.value ? "" : undefined}
            onClick={() => onChange(o.value)}
          >
            {o.label}
          </SegmentedControlItem>
        ))}
      </SegmentedControl>
    </Ctl>
  );
}

/** The chart controls row: type, x, measures, break-down, the bar/area layout, and an Options popover (format,
 * sort, top N, log scale, legend, gauge range). Every change goes through `onChange` with the whole viz. */
export function ChartControls({
  result,
  viz: raw,
  onChange,
  onReset,
  actions,
}: {
  result: SqlResult;
  viz: Viz;
  onChange: (v: Viz) => void;
  /** shown as "Use the default chart" when the viz was picked by hand */
  onReset?: () => void;
  /** buttons at the end of the row (save, add to dashboard) */
  actions?: ReactNode;
}) {
  const v = normalizeViz(raw);
  const cols = result.columns;
  const numeric = cols.filter((c) => isNumericType(c.type)).map((c) => c.name);
  const times = cols.filter((c) => isTimeType(c.type)).map((c) => c.name);
  const others = cols.filter((c) => !isNumericType(c.type)).map((c) => c.name);
  const set = (patch: Partial<Viz>) => onChange({ ...v, ...patch });
  const opt = (n: string) => ({ value: n, label: n });
  const none = { value: NONE, label: t("sqlc.none") };

  const types = VIZ_TYPES.filter(
    (ty) =>
      (ty !== "time_heatmap" || times.length > 0) && (ty !== "scatter" || numeric.length >= 2),
  ).map((ty) => ({ value: ty, label: t(`sqlc.t_${ty}`), icon: TYPE_ICON[ty] }));
  const xOptions = (
    v.type === "time_heatmap" ? times : v.type === "scatter" ? numeric : cols.map((c) => c.name)
  ).map(opt);
  const yOptions = numeric.filter((n) => n !== v.x).map(opt);
  const splitOptions = others.filter((n) => n !== v.x).map(opt);
  const splitKey = SPLIT_LABEL[v.type];
  const multi = !SINGLE_MEASURE.has(v.type);
  const yLabel = v.type === "time_heatmap" || !multi ? t("sqlc.y_value") : t("sqlc.y");

  return (
    <div className="flex flex-wrap items-end gap-3">
      <Pick
        label={t("sqlc.type")}
        className="w-44"
        value={v.type}
        options={types}
        onChange={(ty) => onChange(retarget(v, ty as VizType, cols))}
      />
      {v.type !== "number" && v.type !== "gauge" && (
        <Pick
          label={t(X_LABEL[v.type] ?? "sqlc.x")}
          value={v.x ?? ""}
          options={xOptions}
          onChange={(x) => set({ x })}
        />
      )}
      <Ctl label={yLabel} className="w-48">
        {multi ? (
          <Picker
            multiple
            size="sm"
            label={yLabel}
            placeholder={yLabel}
            options={yOptions}
            value={v.y ?? []}
            onChange={(y) => set({ y })}
          />
        ) : (
          <Picker
            size="sm"
            label={yLabel}
            placeholder={v.type === "time_heatmap" ? t("sqlc.count") : yLabel}
            options={
              v.type === "time_heatmap"
                ? [{ value: NONE, label: t("sqlc.count") }, ...yOptions]
                : yOptions
            }
            value={v.y?.[0] ?? (v.type === "time_heatmap" ? NONE : null)}
            onChange={(y) => set({ y: y && y !== NONE ? [y] : [] })}
          />
        )}
      </Ctl>
      {splitKey && (
        <Pick
          label={t(splitKey)}
          value={v.split ?? NONE}
          options={[none, ...splitOptions]}
          onChange={(s) => set({ split: s === NONE ? undefined : s })}
        />
      )}
      {v.type === "scatter" && (
        <Pick
          label={t("sqlc.size")}
          value={v.size ?? NONE}
          options={[none, ...numeric.filter((n) => n !== v.x && n !== v.y?.[0]).map(opt)]}
          onChange={(s) => set({ size: s === NONE ? undefined : s })}
        />
      )}
      {v.type === "bar" && (
        <Segments
          label={t("sqlc.orientation")}
          value={v.horizontal ? "h" : "v"}
          options={[
            { value: "v", label: t("sqlc.vertical") },
            { value: "h", label: t("sqlc.horizontal") },
          ]}
          onChange={(o) => set({ horizontal: o === "h" || undefined })}
        />
      )}
      {(v.type === "bar" || v.type === "area") && (
        <Segments
          label={t("sqlc.layout")}
          value={v.stacked ? "s" : "g"}
          options={[
            { value: "g", label: t(v.type === "bar" ? "sqlc.grouped" : "sqlc.overlap") },
            { value: "s", label: t("sqlc.stacked") },
          ]}
          onChange={(o) => set({ stacked: o === "s" || undefined })}
        />
      )}
      {/* Options and reset wrap together, never the reset alone */}
      <div className="flex items-end gap-1">
        <ChartOptions v={v} set={set} />
        {onReset && (
          <Tip label={t("sql.chart_reset")}>
            <Button
              variant="ghost"
              size="icon-sm"
              aria-label={t("sql.chart_reset")}
              onClick={onReset}
            >
              <RotateCcw aria-hidden />
            </Button>
          </Tip>
        )}
      </div>
      {actions && <div className="ms-auto flex flex-wrap items-end gap-2">{actions}</div>}
    </div>
  );
}

/** A typed number, or undefined for empty or non-numeric text. */
const num = (s: string) => (s.trim() === "" || !Number.isFinite(Number(s)) ? undefined : Number(s));

/** The gauge caption: the measure, and its target when set ("revenue · Target 10k"). */
export const gaugeName = (name: string, target: number | undefined, fmt: (n: number) => string) =>
  target == null ? name : `${name} · ${t("share.target", { value: fmt(target) })}`;

const TONES: GaugeTone[] = ["good", "warn", "bad"];

/** The gauge's range, target and coloured bands, as cells of a two-column options grid (the SQL chart options and
 * the insight chart options share them). */
export function GaugeFields({
  v,
  set,
}: {
  v: Pick<Viz, "min" | "max" | "target" | "bands">;
  set: (patch: Partial<Pick<Viz, "min" | "max" | "target" | "bands">>) => void;
}) {
  const bands = v.bands ?? [];
  const setBands = (next: GaugeBand[]) => set({ bands: next.length ? next : undefined });
  const field = (key: "min" | "max" | "target", label: string, placeholder?: string) => (
    <Ctl label={label} className="w-full">
      <Input
        size="sm"
        type="number"
        placeholder={placeholder}
        value={v[key] ?? ""}
        onChange={(e) => set({ [key]: num(e.target.value) })}
      />
    </Ctl>
  );
  return (
    <>
      {field("min", t("sqlc.min"), "0")}
      {field("max", t("sqlc.max"))}
      {field("target", t("sqlc.target"))}
      <span aria-hidden />
      <fieldset className="col-span-2 flex flex-col gap-2">
        <legend className="mb-2 font-medium text-muted-foreground text-sm/4">
          {t("sqlc.bands")}
        </legend>
        {bands.map((b, i) => (
          // bands are positional: the row index is their identity
          // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
          <div key={i} className="flex items-center gap-2">
            <Input
              size="sm"
              type="number"
              aria-label={`${t("sqlc.band_to")} ${i + 1}`}
              placeholder={t("sqlc.band_to")}
              value={Number.isFinite(b.to) ? b.to : ""}
              onChange={(e) =>
                setBands(
                  bands.map((x, k) =>
                    k === i ? { ...x, to: num(e.target.value) ?? Number.NaN } : x,
                  ),
                )
              }
            />
            <Choice
              label={`${t("sqlc.band_tone")} ${i + 1}`}
              size="sm"
              className="w-32 min-w-0"
              value={b.tone}
              options={TONES.map((tone) => ({ value: tone, label: t(`sqlc.tone_${tone}`) }))}
              onChange={(tone) =>
                setBands(bands.map((x, k) => (k === i ? { ...x, tone: tone as GaugeTone } : x)))
              }
            />
            <Button
              variant="ghost"
              size="icon-sm"
              aria-label={t("sqlc.remove_band", { n: i + 1 })}
              onClick={() => setBands(bands.filter((_, k) => k !== i))}
            >
              <X aria-hidden />
            </Button>
          </div>
        ))}
        <Button
          variant="ghost"
          size="sm"
          className="self-start"
          // a new band starts empty (NaN until typed; gaugeOption skips it)
          onClick={() => setBands([...bands, { to: Number.NaN, tone: TONES[bands.length % 3] }])}
        >
          <Plus aria-hidden />
          {t("sqlc.add_band")}
        </Button>
      </fieldset>
    </>
  );
}

function ChartOptions({ v, set }: { v: Viz; set: (patch: Partial<Viz>) => void }) {
  const formats: AxisFormat[] = ["number", "percent", "currency", "bytes", "duration"];
  const categorical = CATEGORICAL.has(v.type);
  const toggle = (label: string, checked: boolean, on: (c: boolean) => void) => (
    <Label className="col-span-2 flex items-center justify-between gap-3 font-normal">
      <span>{label}</span>
      <Switch checked={checked} onCheckedChange={on} />
    </Label>
  );
  return (
    <Popover>
      <PopoverTrigger render={<Button variant="outline" size="sm" />}>
        <SlidersHorizontal aria-hidden />
        {t("sqlc.options")}
      </PopoverTrigger>
      <PopoverPopup align="end" className="w-80">
        <div className="grid grid-cols-2 gap-3">
          <Pick
            label={t("sqlc.format")}
            className="w-full"
            value={v.format ?? "number"}
            options={formats.map((f) => ({ value: f, label: t(`sqlc.f_${f}`) }))}
            onChange={(f) => set({ format: f === "number" ? undefined : (f as AxisFormat) })}
          />
          {v.format === "currency" && (
            <Ctl label={t("sqlc.currency")} className="w-full">
              <Input
                size="sm"
                maxLength={3}
                placeholder="USD"
                value={v.currency ?? ""}
                onChange={(e) => set({ currency: e.target.value.toUpperCase() || undefined })}
              />
            </Ctl>
          )}
          {categorical && (
            <Pick
              label={t("sqlc.sort")}
              className="w-full"
              value={v.sort ?? NONE}
              options={[
                { value: NONE, label: t("sqlc.s_none") },
                { value: "desc", label: t("sqlc.s_desc") },
                { value: "asc", label: t("sqlc.s_asc") },
                { value: "label", label: t("sqlc.s_label") },
              ]}
              onChange={(s) => set({ sort: s === NONE ? undefined : (s as Viz["sort"]) })}
            />
          )}
          {categorical && (
            <Ctl label={t("sqlc.limit")} className="w-full">
              <Input
                size="sm"
                type="number"
                min={1}
                placeholder={t("sqlc.limit_all")}
                value={v.limit ?? ""}
                onChange={(e) => {
                  const n = num(e.target.value);
                  set({ limit: n && n >= 1 ? Math.floor(n) : undefined });
                }}
              />
            </Ctl>
          )}
          {v.type === "gauge" && <GaugeFields v={v} set={set} />}
          {LOGABLE.has(v.type) &&
            toggle(t("sqlc.log"), !!v.log, (c) => set({ log: c || undefined }))}
          {LEGEND.has(v.type) &&
            toggle(t("sqlc.legend"), v.legend ?? !LEGEND_OFF.has(v.type), (c) =>
              set({ legend: c }),
            )}
        </div>
      </PopoverPopup>
    </Popover>
  );
}
