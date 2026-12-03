// One small result per insight kind (and a SQL result), the shapes `Ket.Insights.*` return. runtime/render's
// goldens draw the same fixtures.
import type { SqlResult } from "../src/sql.ts";
import type { InsightResult } from "../src/types.ts";

const meta = {};
const D1 = 1_767_225_600; // 2026-01-01T00:00:00Z
const DAY = 86_400;
const pts = (vals: (number | null)[]) =>
  vals.map((value, i) => ({ bucket: "", ts: D1 + i * DAY, value }));

export const trends: InsightResult = {
  kind: "trends",
  interval: "day",
  timezone: "UTC",
  series: [
    {
      series: 0,
      label: "pageview",
      event: "pageview",
      math: "total",
      breakdown: "Chrome",
      total: 6,
      data: pts([1, 2, 3]),
    },
    {
      series: 0,
      label: "pageview",
      event: "pageview",
      math: "total",
      breakdown: "=cmd",
      total: 3,
      data: pts([1, null, 2]),
    },
  ],
  formula: null,
  compare: [
    {
      series: 0,
      label: "pageview",
      event: "pageview",
      math: "total",
      breakdown: "Chrome",
      total: 2,
      data: pts([0, 1, 1]),
    },
  ],
  meta,
};

const step = (i: number, label: string, count: number, rate: number | null) => ({
  step: i,
  event: label,
  label,
  count,
  conversion_rate: rate,
  step_conversion_rate: rate,
  drop_off: 10 - count,
  avg_time_to_convert: i ? 60 : null,
  median_time_to_convert: i ? 90 : null,
});

export const funnel: InsightResult = {
  kind: "funnel",
  order: "ordered",
  viz: null,
  window: { value: 14, unit: "day" },
  timezone: "UTC",
  results: [{ breakdown: null, steps: [step(0, "signup", 10, 1), step(1, "purchase", 4, 0.4)] }],
  meta,
};

export const funnelTtc: InsightResult = {
  kind: "funnel",
  order: "ordered",
  viz: "time_to_convert",
  window: { value: 14, unit: "day" },
  timezone: "UTC",
  time_to_convert: {
    from_step: 0,
    to_step: 1,
    users: 4,
    average: 70,
    median: 90,
    bins: [
      { from: 0, to: 60, users: 1 },
      { from: 60, to: 120, users: 3 },
    ],
  },
  meta,
};

export const retention: InsightResult = {
  kind: "retention",
  interval: "day",
  timezone: "UTC",
  retention_type: "first_time",
  periods: 2,
  cumulative: false,
  brackets: null,
  start_event: "signup",
  return_event: "pageview",
  cohorts: [0, 1].map((i) => ({
    cohort: "",
    ts: D1 + i * DAY,
    size: 10 - i,
    breakdown: null,
    data: [0, 1, 2].map((p) => ({
      period: p,
      from: 0,
      to: 0,
      users: 10 - p * 3,
      pct: p === 2 && i === 1 ? null : 100 - p * 30,
      incomplete: p === 2 && i === 1,
    })),
  })),
  average: {
    data: [0, 1, 2].map((p) => ({
      period: p,
      users: 1,
      size: 1,
      pct: 100 - p * 30,
      weighted_pct: 100 - p * 30,
    })),
  },
  breakdowns: null,
  meta,
};

export const stickiness: InsightResult = {
  kind: "stickiness",
  interval: "day",
  timezone: "UTC",
  intervals: 3,
  series: [
    {
      series: 0,
      label: "pageview",
      event: "pageview",
      breakdown: null,
      total: 9,
      data: [1, 2, 3].map((n) => ({ intervals: n, users: 4 - n })),
    },
  ],
  compare: null,
  meta,
};

export const lifecycle: InsightResult = {
  kind: "lifecycle",
  interval: "day",
  timezone: "UTC",
  series: [
    {
      series: 0,
      label: "pageview",
      event: "pageview",
      breakdown: null,
      data: [0, 1].map((i) => ({
        bucket: "",
        ts: D1 + i * DAY,
        new: 3,
        returning: 2,
        resurrecting: 1,
        dormant: -2,
        incomplete: i === 1,
      })),
    },
  ],
  compare: null,
  meta,
};

const node = (name: string) => ({ type: "event" as const, name });
export const paths: InsightResult = {
  kind: "paths",
  timezone: "UTC",
  steps: 2,
  nodes: [
    { level: 1, node: node("home"), count: 10, drop_off: 2, continued: 8 },
    { level: 2, node: node("pricing"), count: 8, drop_off: 8, continued: 0 },
  ],
  edges: [{ level: 1, source: node("home"), target: node("pricing"), count: 8 }],
  meta,
};

export const correlation: InsightResult = {
  kind: "funnel_correlation",
  correlation_type: "events",
  converted: 4,
  dropped: 6,
  results: [
    {
      event: "viewed_docs",
      converted: 3,
      dropped: 1,
      odds_ratio: 4.5,
      p_value: 0.01,
      correlation: "success",
      breakdown: null,
    },
    {
      scope: "event",
      prop: "plan",
      value: "",
      converted: 1,
      dropped: 5,
      odds_ratio: 0.2,
      p_value: 0.04,
      correlation: "failure",
      breakdown: null,
    },
  ],
  breakdowns: null,
  meta,
};

export const timeHeatmap: InsightResult = {
  kind: "time_heatmap",
  axes: "weekday_hour",
  aggregate: "sum",
  timezone: "UTC",
  scale: "sqrt",
  rows: [1, 2, 3, 4, 5, 6, 7],
  cols: Array.from({ length: 24 }, (_, h) => h),
  segments: [
    {
      key: "all",
      label: null,
      cells: [
        [1, 16, 9],
        [2, 9, 4],
      ],
      row_totals: [
        [1, 9],
        [2, 4],
      ],
      col_totals: [
        [9, 4],
        [16, 9],
      ],
      total: 13,
      summary: { kind: "peak", row: 1, col: 16, value: 9 },
    },
  ],
  meta,
};

export const ALL: Record<string, InsightResult> = {
  trends,
  funnel,
  funnelTtc,
  retention,
  stickiness,
  lifecycle,
  paths,
  correlation,
  timeHeatmap,
};

export const sql: SqlResult = {
  columns: [
    { name: "day", type: "Date" },
    { name: "browser", type: "String" },
    { name: "n", type: "UInt64" },
  ],
  rows: [
    ["2026-01-01", "Chrome", "5"],
    ["2026-01-01", "=HYPERLINK()", "2"],
    ["2026-01-02", "Chrome", "7"],
  ],
  sql: "SELECT 1",
  meta: {},
};
