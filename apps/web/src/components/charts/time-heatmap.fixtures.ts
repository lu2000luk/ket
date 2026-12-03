// Time heatmap results for the tests and the screenshot harness (15 §3, §11): one per summary rule (`sparse`, `flat`,
// `weekday_band`, `weekend`, `peak`, `peak_day`), every grid (`weekday_hour`, `monthday_hour`, `date_hour`,
// `calendar`), two segments ("All traffic | Bots"), the viewer's zone, `average`, no marginals and a SQL result.
// Deterministic: the values are functions of the cell, the dates fixed.
import type {
  HeatmapAxes,
  HeatmapKey,
  HeatmapSegment,
  HeatmapSummary,
  TimeHeatmapResult,
} from "@/lib/insights/types";

const DAYS = [1, 2, 3, 4, 5, 6, 7];
const HOURS = Array.from({ length: 24 }, (_, h) => h);

type Cell = [HeatmapKey, HeatmapKey, number];

function segment(
  key: string,
  label: string | null,
  cells: Cell[],
  summary: HeatmapSummary | null,
  marginals = true,
): HeatmapSegment {
  const live = cells.filter((c) => c[2] !== 0);
  const sums = (i: 0 | 1) => {
    const m = new Map<HeatmapKey, number>();
    for (const c of live) m.set(c[i], (m.get(c[i]) ?? 0) + c[2]);
    return [...m.entries()] as [HeatmapKey, number][];
  };
  return {
    key,
    label,
    cells: live,
    row_totals: marginals ? sums(0) : null,
    col_totals: marginals ? sums(1) : null,
    total: live.reduce((a, c) => a + c[2], 0),
    summary,
  };
}

function result(
  axes: HeatmapAxes,
  rows: HeatmapKey[],
  cols: HeatmapKey[],
  segments: HeatmapSegment[],
  meta: Partial<TimeHeatmapResult["meta"]> = {},
): TimeHeatmapResult {
  return {
    kind: "time_heatmap",
    axes,
    aggregate: "sum",
    timezone: "Europe/Rome",
    week_start: "locale",
    scale: "sqrt",
    weekend: [6, 7],
    rows,
    cols,
    segments,
    meta: {
      timezone: "Europe/Rome",
      timezone_source: "project",
      project_timezone: "Europe/Rome",
      aggregate: "sum",
      query_ms: 61,
      cached: false,
      ...meta,
    },
  };
}

// office traffic: weekdays 8–19 with a peak Mon–Thu 14–16, a quiet weekend; bots flat around the clock
const office = (d: number, h: number) => {
  if (d >= 6) return h >= 10 && h <= 20 ? 14 + ((d * 7 + h) % 9) : (h % 5) * 2;
  if (h < 7 || h > 21) return (d + h) % 4;
  const base = 40 + ((d * 11 + h * 7) % 23);
  return h >= 14 && h <= 16 && d <= 4 ? base + 160 - (h - 15) ** 2 * 30 : base + (h - 7) * 6;
};
const bots = (d: number, h: number) => 6 + ((d * 5 + h * 3) % 7);

const grid = (f: (d: number, h: number) => number, rows = DAYS): Cell[] =>
  rows.flatMap((d) => HOURS.map((h) => [d, h, f(d, h)] as Cell));

/** The overview tile: "All traffic | Bots", busiest Mon around 15, in the project's zone. */
export const punchCard = result("weekday_hour", DAYS, HOURS, [
  segment("all", "All traffic", grid(office), {
    kind: "peak",
    row: 1,
    col: 15,
    value: 213,
    share: 0.02,
    band: [14, 16],
  }),
  segment("bots", "Bots", grid(bots), { kind: "flat" }),
]);

/** Weekdays hold the traffic, peaks in 9–12, the viewer's zone. */
export const weekdayBand = result(
  "weekday_hour",
  DAYS,
  HOURS,
  [
    segment(
      "all",
      null,
      grid((d, h) =>
        d >= 6 ? (h === 12 ? 2 : 0) : h >= 9 && h <= 12 ? 20 + d : h > 7 && h < 19 ? 2 : 0,
      ),
      { kind: "weekday_band", band: [9, 12], share: 0.97 },
    ),
  ],
  { timezone: "America/New_York", timezone_source: "viewer" },
);

/** A weekend app: Sat/Sun around 11. */
export const weekend = result("weekday_hour", DAYS, HOURS, [
  segment(
    "all",
    null,
    grid((d, h) => (d >= 6 ? Math.max(0, 30 - Math.abs(h - 11) * 4) : h === 9 ? 2 : 0)),
    { kind: "weekend", col: 11, value: 60, share: 0.93 },
  ),
]);

/** Fewer than 20 events. */
export const sparse = result("weekday_hour", DAYS, HOURS, [
  segment(
    "all",
    null,
    [
      [1, 9, 3],
      [2, 9, 4],
      [4, 18, 1],
    ],
    { kind: "sparse" },
  ),
]);

/** Day of month × hour with average per occurrence (fractional cells). */
export const monthday = result(
  "monthday_hour",
  Array.from({ length: 31 }, (_, i) => i + 1),
  HOURS,
  [
    segment(
      "all",
      null,
      Array.from({ length: 31 }, (_, i) => i + 1).flatMap((d) =>
        HOURS.map(
          (h) => [d, h, d === 1 && h >= 8 && h <= 11 ? 42.5 : ((d + h) % 6) * 1.25] as Cell,
        ),
      ),
      { kind: "peak", row: 1, col: 9, value: 42.5, share: 0.04, band: [8, 11] },
    ),
  ],
  { aggregate: "average" },
);

const DATES = Array.from({ length: 14 }, (_, i) =>
  new Date(Date.UTC(2026, 10, 2 + i)).toISOString().slice(0, 10),
);

/** Date × hour over two weeks, busiest on 4 Nov around 16. */
export const dateHour = result("date_hour", DATES, HOURS, [
  segment(
    "all",
    null,
    DATES.flatMap((d, i) =>
      HOURS.map((h) => [d, h, i === 2 && h === 16 ? 90 : (i * 3 + h) % 11] as Cell),
    ),
    { kind: "peak_day", date: DATES[2], col: 16, value: 90, share: 0.03 },
  ),
]);

const MONDAYS = Array.from({ length: 26 }, (_, w) =>
  new Date(Date.UTC(2026, 5, 1 + w * 7)).toISOString().slice(0, 10),
);

/** Half a year of days, GitHub style. */
export const calendar = result("calendar", DAYS, MONDAYS, [
  segment(
    "all",
    null,
    MONDAYS.flatMap((m, w) =>
      DAYS.map((d) => [d, m, w === 20 && d === 2 ? 400 : ((w * 7 + d * 13) % 17) * 9] as Cell),
    ),
    { kind: "peak_day", date: "2026-10-20", value: 400, share: 0.02 },
  ),
]);

/** Marginals and the summary switched off. */
export const bare = result("weekday_hour", DAYS, HOURS, [
  segment("all", null, grid(office), null, false),
]);

/** A SQL insight's heatmap (`insights.run`, 15 §3.8): no zone stated, totals summed. */
export const sqlHeatmap: TimeHeatmapResult = {
  ...result("weekday_hour", DAYS, HOURS, [
    segment("ok", "ok", grid(office), {
      kind: "peak",
      row: 1,
      col: 15,
      value: 213,
      share: 0.02,
      band: [14, 16],
    }),
    segment("error", "error", grid(bots), { kind: "flat" }),
  ]),
  meta: { source: "sql", totals: "sum" },
};

export const FIXTURES = {
  punchCard,
  weekdayBand,
  weekend,
  sparse,
  monthday,
  dateHour,
  calendar,
  bare,
  sqlHeatmap,
};
