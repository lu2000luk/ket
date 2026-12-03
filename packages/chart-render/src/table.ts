// The table shaper (15 §6.1, §6.3): an insight or SQL result as typed columns and raw rows. The dashboard's "View as
// table" formats it for the screen; CSV, XLSX and the PDF table write it as is (times as epoch seconds, ratios as
// 0..1, durations as seconds), so every export shows the values the chart shows.
import { toColumns } from "./data.ts";
import { type Formats, formats } from "./format.ts";
import {
  cellNumber,
  cellText,
  chartData,
  epochMs,
  isNumericType,
  isTimeType,
  type SqlResult,
  type Viz,
  vizReady,
} from "./sql.ts";
import type {
  CorrelationResult,
  FunnelResult,
  FunnelSteps,
  HeatmapKey,
  InsightResult,
  LifecycleResult,
  PathsResult,
  RetentionResult,
  StickinessResult,
  TimeHeatmapResult,
  TrendsResult,
} from "./types.ts";

/** time: epoch seconds; ratio: 0..1; pct: 0..100; duration: seconds */
export type ColumnType = "time" | "number" | "ratio" | "pct" | "duration" | "text";
export interface Column {
  name: string;
  type: ColumnType;
  /** time columns: the bucket size, for formatting */
  interval?: string | null;
}
export type Cell = string | number | boolean | null;
export interface Table {
  columns: Column[];
  rows: Cell[][];
}

/** Column and value labels by the dashboard's message keys; the dashboard passes its `t`, exports English. */
export type Label = (key: string, vars?: Record<string, string | number>) => string;

const EN: Record<string, string> = {
  "chart.bucket": "Time",
  "chart.other": "Other",
  "chart.segment": "Segment",
  "chart.row": "Row",
  "chart.column": "Column",
  "chart.value": "Value",
  "chart.series": "Series",
  "correlation.converted": "Converted",
  "correlation.direction": "Correlation",
  "correlation.dropped": "Dropped off",
  "correlation.failure": "Converts less",
  "correlation.feature": "Event or property",
  "correlation.neutral": "Neutral",
  "correlation.odds": "Odds ratio",
  "correlation.p_value": "p-value",
  "correlation.success": "Converts more",
  "funnel.breakdown": "Breakdown",
  "funnel.conversion": "Conversion",
  "funnel.dropped": "Dropped off",
  "funnel.from": "From",
  "funnel.from_previous": "From previous step",
  "funnel.median_time": "Median time",
  "funnel.step": "Step",
  "funnel.to": "To",
  "funnel.users": "Users",
  "insights.none_value": "(none)",
  "insights.previous": "{label} (previous)",
  "interval.minute": "Minute",
  "interval.hour": "Hour",
  "interval.day": "Day",
  "interval.week": "Week",
  "interval.month": "Month",
  "lifecycle.dormant": "Dormant",
  "lifecycle.incomplete": "in progress",
  "lifecycle.new": "New",
  "lifecycle.resurrecting": "Resurrecting",
  "lifecycle.returning": "Returning",
  "paths.count": "Count",
  "paths.level": "Step",
  "paths.source": "From",
  "paths.target": "To",
  "retention.average": "Average",
  "retention.cohort": "Cohort",
  "retention.period_col": "Period",
  "retention.size": "Users",
  "stickiness.active_in": "Active in",
  "stickiness.windows": "{n} × {interval}",
};

/** English labels (exports, the server render). */
export const english: Label = (key, vars) => {
  const s = EN[key] ?? key;
  return vars ? s.replace(/\{(\w+)\}/g, (m, k: string) => (k in vars ? String(vars[k]) : m)) : s;
};

export interface ShapeOptions {
  label?: Label;
  /** names weekdays and dates in time heatmap tables */
  locale?: string;
}

const named = (s: { label: string; breakdown: string | null }, l: Label) =>
  s.breakdown == null
    ? s.label
    : `${s.label} · ${s.breakdown === "" ? l("insights.none_value") : s.breakdown}`;

/** Trends (and formulas): one row per bucket, one column per series. */
export function trendsTable(r: TrendsResult, l: Label = english): Table {
  const shown = r.formula?.length ? r.formula : r.series;
  const cols = toColumns(shown.map((s) => ({ label: named(s, l), data: s.data })));
  return {
    columns: [
      { name: l("chart.bucket"), type: "time", interval: r.interval },
      ...cols.labels.map((name) => ({ name, type: "number" as const })),
    ],
    rows: cols.xs.map((x, i) => [x, ...cols.ys.map((ys) => ys[i])]),
  };
}

/** Funnel steps per breakdown. */
export function stepsTable(results: FunnelSteps[], l: Label = english): Table {
  return {
    columns: [
      { name: l("funnel.step"), type: "text" },
      { name: l("funnel.breakdown"), type: "text" },
      { name: l("funnel.users"), type: "number" },
      { name: l("funnel.conversion"), type: "ratio" },
      { name: l("funnel.from_previous"), type: "ratio" },
      { name: l("funnel.dropped"), type: "number" },
      { name: l("funnel.median_time"), type: "duration" },
    ],
    rows: results.flatMap((res) =>
      res.steps.map((s) => [
        `${s.step + 1}. ${s.label}`,
        res.breakdown ?? "",
        s.count,
        s.conversion_rate,
        s.step_conversion_rate,
        s.drop_off,
        s.median_time_to_convert,
      ]),
    ),
  };
}

/** A funnel: time to convert bins, conversion over time, or the steps. */
export function funnelTable(r: FunnelResult, l: Label = english): Table {
  if (r.time_to_convert)
    return {
      columns: [
        { name: l("funnel.from"), type: "duration" },
        { name: l("funnel.to"), type: "duration" },
        { name: l("funnel.users"), type: "number" },
      ],
      rows: r.time_to_convert.bins.map((b) => [b.from, b.to, b.users]),
    };
  if (r.trends) {
    const cols = toColumns(
      r.trends.map((tr) => ({
        label: tr.breakdown ?? l("funnel.conversion"),
        data: tr.data.map((d) => ({ ts: d.ts, value: d.conversion_rate })),
      })),
    );
    return {
      columns: [
        { name: l("chart.bucket"), type: "time" },
        ...cols.labels.map((name) => ({ name, type: "ratio" as const })),
      ],
      rows: cols.xs.map((x, i) => [x, ...cols.ys.map((ys) => ys[i])]),
    };
  }
  return stepsTable(r.results ?? [], l);
}

function retentionGroups(r: RetentionResult) {
  return r.breakdowns ?? [{ breakdown: null, cohorts: r.cohorts, average: r.average }];
}

/** The retention curve: one row per period, the weighted average % per breakdown. */
export function retentionCurveTable(r: RetentionResult, l: Label = english): Table {
  const curve = toColumns(
    retentionGroups(r).map((g) => ({
      label: g.breakdown ?? l("retention.average"),
      data: g.average.data.map((a) => ({ ts: a.period, value: a.weighted_pct })),
    })),
  );
  return {
    columns: [
      { name: l("retention.period_col"), type: "number" },
      ...curve.labels.map((name) => ({ name, type: "pct" as const })),
    ],
    rows: curve.xs.map((x, i) => [x, ...curve.ys.map((ys) => ys[i])]),
  };
}

/** The retention grid: one row per cohort (and breakdown), its size and the % retained per period. */
export function retentionTable(r: RetentionResult, l: Label = english): Table {
  const groups = retentionGroups(r);
  const split = groups.some((g) => g.breakdown != null);
  const periods = Array.from({ length: r.periods + 1 }, (_, i) => i);
  return {
    columns: [
      { name: l("retention.cohort"), type: "time", interval: r.interval },
      ...(split ? [{ name: l("funnel.breakdown"), type: "text" as const }] : []),
      { name: l("retention.size"), type: "number" },
      ...periods.map((p) => ({ name: `${l("retention.period_col")} ${p}`, type: "pct" as const })),
    ],
    rows: groups.flatMap((g) =>
      g.cohorts.map((co) => [
        co.ts,
        ...(split ? [g.breakdown ?? ""] : []),
        co.size,
        ...periods.map((p) => co.data.find((c) => c.period === p)?.pct ?? null),
      ]),
    ),
  };
}

export function stickinessTable(r: StickinessResult, l: Label = english): Table {
  const series = [
    ...r.series.map((s) => ({ name: named(s, l), data: s.data })),
    ...(r.compare ?? []).map((s) => ({
      name: l("insights.previous", { label: named(s, l) }),
      data: s.data,
    })),
  ];
  const interval = l(`interval.${r.interval}`);
  return {
    columns: [
      { name: l("stickiness.active_in"), type: "text" },
      ...series.map((s) => ({ name: s.name, type: "number" as const })),
    ],
    rows: Array.from({ length: r.intervals }, (_, i) => [
      l("stickiness.windows", { n: i + 1, interval }),
      ...series.map((s) => s.data[i]?.users ?? null),
    ]),
  };
}

const STATES = ["new", "returning", "resurrecting", "dormant"] as const;

/** Lifecycle: one row per (series,) bucket with the four states. */
export function lifecycleTable(
  r: LifecycleResult,
  l: Label = english,
  only?: LifecycleResult["series"][number],
): Table {
  const list = only ? [only] : r.series;
  const many = list.length > 1;
  return {
    columns: [
      ...(many ? [{ name: l("chart.series"), type: "text" as const }] : []),
      { name: l("chart.bucket"), type: "time", interval: r.interval },
      ...STATES.map((st) => ({ name: l(`lifecycle.${st}`), type: "number" as const })),
      { name: l("lifecycle.incomplete"), type: "text" },
    ],
    rows: list.flatMap((s) =>
      s.data.map((d) => [
        ...(many ? [named(s, l)] : []),
        d.ts,
        ...STATES.map((st) => d[st]),
        d.incomplete ? l("lifecycle.incomplete") : "",
      ]),
    ),
  };
}

export function pathsTable(r: PathsResult, l: Label = english): Table {
  return {
    columns: [
      { name: l("paths.level"), type: "number" },
      { name: l("paths.source"), type: "text" },
      { name: l("paths.target"), type: "text" },
      { name: l("paths.count"), type: "number" },
    ],
    rows: r.edges.map((e) => [e.level, e.source.name, e.target.name, e.count]),
  };
}

export function correlationTable(r: CorrelationResult, l: Label = english): Table {
  return {
    columns: [
      { name: l("correlation.feature"), type: "text" },
      { name: l("funnel.breakdown"), type: "text" },
      { name: l("correlation.direction"), type: "text" },
      { name: l("correlation.odds"), type: "number" },
      { name: l("correlation.converted"), type: "number" },
      { name: l("correlation.dropped"), type: "number" },
      { name: l("correlation.p_value"), type: "number" },
    ],
    rows: r.results.map((row) => [
      row.event ??
        `${row.scope}.${row.prop} = ${row.value === "" ? l("insights.none_value") : row.value}`,
      row.breakdown ?? "",
      l(`correlation.${row.correlation}`),
      row.odds_ratio,
      row.converted,
      row.dropped,
      row.p_value,
    ]),
  };
}

/** A time heatmap axis key as text: weekdays by name, hours as `HH:00`, dates and free text as they are. */
export function heatKeyLabel(
  r: Pick<TimeHeatmapResult, "axes">,
  axis: "row" | "col",
  key: HeatmapKey,
  locale?: string,
): string {
  if (typeof key === "string") return key;
  const weekday = axis === "row" ? r.axes === "weekday_hour" || r.axes === "calendar" : false;
  if (weekday) {
    // 2024-01-01 is a Monday (ISO weekday 1)
    return new Intl.DateTimeFormat(locale, { weekday: "short", timeZone: "UTC" }).format(
      new Date(Date.UTC(2024, 0, key)),
    );
  }
  if (axis === "col" && r.axes !== "calendar") return `${String(key).padStart(2, "0")}:00`;
  return String(key);
}

/** A time heatmap long: one row per (segment,) row key and column key, zeros included. */
export function timeHeatmapTable(r: TimeHeatmapResult, o: ShapeOptions = {}): Table {
  const l = o.label ?? english;
  const many = r.segments.length > 1;
  return {
    columns: [
      ...(many ? [{ name: l("chart.segment"), type: "text" as const }] : []),
      { name: l("chart.row"), type: "text" },
      { name: l("chart.column"), type: "text" },
      { name: l("chart.value"), type: "number" },
    ],
    rows: r.segments.flatMap((seg) => {
      const at = new Map(seg.cells.map(([row, col, v]) => [`${row}\u0000${col}`, v]));
      return r.rows.flatMap((row) =>
        r.cols.map((col) => [
          ...(many ? [seg.label ?? seg.key] : []),
          heatKeyLabel(r, "row", row, o.locale),
          heatKeyLabel(r, "col", col, o.locale),
          at.get(`${row}\u0000${col}`) ?? 0,
        ]),
      );
    }),
  };
}

/** Any insight result as one table (the export table of every kind; retention gives its cohort grid). */
export function table(r: InsightResult, o: ShapeOptions = {}): Table {
  const l = o.label ?? english;
  switch (r.kind) {
    case "trends":
      return trendsTable(r, l);
    case "funnel":
      return funnelTable(r, l);
    case "retention":
      return retentionTable(r, l);
    case "stickiness":
      return stickinessTable(r, l);
    case "lifecycle":
      return lifecycleTable(r, l);
    case "paths":
      return pathsTable(r, l);
    case "funnel_correlation":
      return correlationTable(r, l);
    case "time_heatmap":
      return timeHeatmapTable(r, o);
    default:
      return { columns: [], rows: [] };
  }
}

/** A SQL result as a table: with a chart viz, the series it draws (x and one column per series, as on screen);
 * without, every column typed from its database type (times as epoch seconds). */
export function sqlTable(r: SqlResult, viz?: Viz | null, other = "Other"): Table {
  if (viz && vizReady(viz) && viz.type !== "time_heatmap" && viz.type !== "scatter") {
    const d = chartData(r, viz, other);
    return {
      columns: [
        { name: viz.x ?? "", type: d.time ? "time" : "text" },
        ...d.names.map((name) => ({ name, type: "number" as const })),
      ],
      rows: d.labels.map((label, i) => [
        d.time ? d.xs[i] : label,
        ...d.ys.map((s) => s[i] ?? null),
      ]),
    };
  }
  const types = r.columns.map(
    (c): ColumnType => (isNumericType(c.type) ? "number" : isTimeType(c.type) ? "time" : "text"),
  );
  return {
    columns: r.columns.map((c, i) => ({ name: c.name, type: types[i] })),
    rows: r.rows.map((row) =>
      row.map((v, i) => {
        if (v === null || v === undefined) return null;
        if (types[i] === "number") return cellNumber(v) ?? cellText(v);
        if (types[i] === "time") {
          const ms = epochMs(cellText(v));
          return Number.isNaN(ms) ? cellText(v) : ms / 1000;
        }
        return typeof v === "boolean" ? v : cellText(v);
      }),
    ),
  };
}

/** `t` long (15 §6.1 `shape: long`): the first `keys` columns kept, every other column becomes a row with its name
 * and value. */
export function toLong(t: Table, keys = 1, l: Label = english): Table {
  const rest = t.columns.slice(keys);
  return {
    columns: [
      ...t.columns.slice(0, keys),
      { name: l("chart.series"), type: "text" },
      { name: l("chart.value"), type: rest[0]?.type ?? "number" },
    ],
    rows: t.rows.flatMap((row) =>
      rest.map((c, k) => [...row.slice(0, keys), c.name, row[keys + k] ?? null]),
    ),
  };
}

/** A cell as display text in `f` (the dashboard's table view, PDF tables); `–` for null. */
export function formatCell(c: Column, v: Cell, f: Formats = formats(), timeZone?: string): string {
  if (v === null) return "–";
  if (typeof v !== "number") return String(v);
  switch (c.type) {
    case "time":
      return f.bucket(v, c.interval, timeZone);
    case "ratio":
      return f.ratio(v);
    case "pct":
      return f.pct(v);
    case "duration":
      return f.duration(v);
    case "number":
      return f.number(v);
    default:
      return String(v);
  }
}
