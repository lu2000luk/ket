// The time heatmap's display model (15 §3.4, §3.6, §3.9), pure so the chart, tiles and tests share it: the viewer's
// week (first day and weekend from `Intl.Locale#getWeekInfo`, fallback Monday and Sat/Sun), the hour cycle, rows and
// columns in display order with labels, the value matrix and its marginals, the colour level of a value, the cell's
// accessible text and the summary line phrased from the server's facts. The server always answers ISO weekdays.
import { fmtNumber, fmtRatio } from "@/components/charts/format";
import { type MessageKey, t } from "@/lib/i18n";
import type {
  HeatmapKey,
  HeatmapSegment,
  HeatmapSummary,
  TimeHeatmapOptions,
  TimeHeatmapResult,
} from "./types";

const TEXT_LOCALE = "en";

export interface WeekInfo {
  /** ISO weekday, 1 = Monday */
  firstDay: number;
  weekend: number[];
}

/** The viewer's locale for week and hour conventions (the UI text stays English). */
export const viewerLocale = () =>
  (typeof navigator !== "undefined" && navigator.language) || TEXT_LOCALE;

export function viewerZone(): string | undefined {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone;
  } catch {
    return undefined;
  }
}

export function weekInfo(locale: string): WeekInfo {
  try {
    const l = new Intl.Locale(locale) as Intl.Locale & {
      getWeekInfo?: () => Partial<WeekInfo>;
      weekInfo?: Partial<WeekInfo>;
    };
    const w = l.getWeekInfo?.() ?? l.weekInfo;
    if (w?.firstDay)
      return { firstDay: w.firstDay, weekend: w.weekend?.length ? [...w.weekend] : [6, 7] };
  } catch {
    // an unknown tag or an engine without week info: R-12's Monday
  }
  return { firstDay: 1, weekend: [6, 7] };
}

const START: Record<string, number> = { monday: 1, sunday: 7, saturday: 6 };

/** The first displayed weekday: `week_start` when set, else the locale's. */
export const firstDay = (weekStart: string | null | undefined, locale: string) =>
  START[weekStart ?? ""] ?? weekInfo(locale).firstDay;

/** ISO weekdays in display order. */
export const dayOrder = (first: number) =>
  Array.from({ length: 7 }, (_, i) => ((first - 1 + i) % 7) + 1);

/** A weekday's name; 2024-01-01 was a Monday. */
export function dayName(iso: number, style: "short" | "long" = "short") {
  return new Intl.DateTimeFormat(TEXT_LOCALE, { weekday: style, timeZone: "UTC" }).format(
    new Date(Date.UTC(2024, 0, iso)),
  );
}

export type HourCycle = "h12" | "h23";

export function hourCycle(locale: string): HourCycle {
  try {
    const c = new Intl.DateTimeFormat(locale, { hour: "numeric" }).resolvedOptions().hourCycle;
    return c === "h11" || c === "h12" ? "h12" : "h23";
  } catch {
    return "h23";
  }
}

const at = (h: number) => new Date(Date.UTC(2024, 0, 1, h));

/** "16" or "4 PM" */
export const hourLabel = (h: number, cycle: HourCycle) =>
  new Intl.DateTimeFormat(TEXT_LOCALE, { hour: "numeric", hourCycle: cycle, timeZone: "UTC" })
    .format(at(h))
    .replace(/^0(\d)$/, "$1");

/** "16:00–17:00" or "4:00 PM–5:00 PM" */
export function hourRange(h: number, cycle: HourCycle) {
  const f = new Intl.DateTimeFormat(TEXT_LOCALE, {
    hour: "numeric",
    minute: "2-digit",
    hourCycle: cycle,
    timeZone: "UTC",
  });
  return `${f.format(at(h))}–${f.format(at((h + 1) % 24))}`;
}

const DAY_MS = 86_400_000;
const dayNum = (iso: string) => Math.floor(Date.parse(`${iso.slice(0, 10)}T00:00:00Z`) / DAY_MS);
const isoOf = (n: number) => new Date(n * DAY_MS).toISOString().slice(0, 10);
const isoWeekday = (n: number) => ((new Date(n * DAY_MS).getUTCDay() + 6) % 7) + 1;

export function dateLabel(iso: string, style: "short" | "long" = "short") {
  const d = Date.parse(`${iso.slice(0, 10)}T00:00:00Z`);
  if (Number.isNaN(d)) return iso;
  return new Intl.DateTimeFormat(
    TEXT_LOCALE,
    style === "short"
      ? { day: "numeric", month: "short", timeZone: "UTC" }
      : { weekday: "short", day: "numeric", month: "short", year: "numeric", timeZone: "UTC" },
  ).format(new Date(d));
}

export interface AxisItem {
  key: HeatmapKey;
  /** short label (axis) */
  label: string;
  /** full name (tooltips, the table) */
  long: string;
  /** whether the axis shows this label */
  tick: boolean;
}

/** One segment as a matrix in data orientation (rows × cols, display order) with its marginals. */
export interface Grid {
  axes: TimeHeatmapResult["axes"];
  rows: AxisItem[];
  cols: AxisItem[];
  values: number[][];
  /** null when the server left the marginals out */
  rowTotals: number[] | null;
  colTotals: number[] | null;
  max: number;
  min: number;
  total: number;
}

export interface GridOptions {
  first: number;
  cycle: HourCycle;
}

const k = (v: HeatmapKey) => String(v);

function hourAxis(cols: HeatmapKey[], cycle: HourCycle): AxisItem[] {
  return cols.map((c) => {
    const h = Number(c);
    return Number.isInteger(h)
      ? { key: c, label: hourLabel(h, cycle), long: hourRange(h, cycle), tick: h % 6 === 0 }
      : { key: c, label: k(c), long: k(c), tick: true };
  });
}

function rowAxis(r: TimeHeatmapResult, first: number): AxisItem[] {
  switch (r.axes) {
    case "weekday_hour":
    case "calendar": {
      const have = new Set(r.rows.map(Number));
      return dayOrder(first)
        .filter((d) => have.has(d))
        .map((d) => ({ key: d, label: dayName(d), long: dayName(d, "long"), tick: true }));
    }
    case "monthday_hour":
      return r.rows.map((d) => ({
        key: d,
        label: k(d),
        long: t("th.day_of_month", { n: k(d) }),
        tick: true,
      }));
    default: {
      const every = r.rows.length > 31 ? 7 : 1;
      return r.rows.map((d, i) => ({
        key: d,
        label: dateLabel(k(d)),
        long: dateLabel(k(d), "long"),
        tick: i % every === 0,
      }));
    }
  }
}

/** A calendar re-bucketed into the display week (columns start on `first`; the server's weeks are ISO weeks). */
function calendarGrid(r: TimeHeatmapResult, seg: HeatmapSegment, first: number): Grid {
  const mondays = r.cols.map((c) => dayNum(k(c))).filter((n) => !Number.isNaN(n));
  const rows = dayOrder(first);
  const rowItems = rows.map((d) => ({
    key: d,
    label: dayName(d),
    long: dayName(d, "long"),
    tick: true,
  }));
  if (mondays.length === 0)
    return { ...empty(r.axes, rowItems, []), rowTotals: seg.row_totals ? [] : null };
  const start = Math.min(...mondays) - ((8 - first) % 7);
  const end = Math.max(...mondays) + 6;
  const n = Math.floor((end - start) / 7) + 1;
  const values = rows.map(() => Array<number>(n).fill(0));
  for (const [wd, monday, v] of seg.cells) {
    const day = dayNum(k(monday)) + Number(wd) - 1;
    const col = Math.floor((day - start) / 7);
    const row = rows.indexOf(isoWeekday(day));
    if (row >= 0 && col >= 0 && col < n) values[row][col] += v;
  }
  let month = -1;
  const cols: AxisItem[] = Array.from({ length: n }, (_, c) => {
    const s = start + c * 7;
    const m = new Date((s + 6) * DAY_MS).getUTCMonth();
    const label =
      m !== month
        ? new Intl.DateTimeFormat(TEXT_LOCALE, { month: "short", timeZone: "UTC" }).format(
            new Date((s + 6) * DAY_MS),
          )
        : "";
    month = m;
    return {
      key: isoOf(s),
      label,
      long: t("th.week_of", { date: dateLabel(isoOf(s), "long") }),
      tick: label !== "",
    };
  });
  return finish(r.axes, rowItems, cols, values, !!seg.row_totals, !!seg.col_totals, seg);
}

function empty(axes: Grid["axes"], rows: AxisItem[], cols: AxisItem[]): Grid {
  return {
    axes,
    rows,
    cols,
    values: rows.map(() => cols.map(() => 0)),
    rowTotals: null,
    colTotals: null,
    max: 0,
    min: 0,
    total: 0,
  };
}

function finish(
  axes: Grid["axes"],
  rows: AxisItem[],
  cols: AxisItem[],
  values: number[][],
  rowMarg: boolean,
  colMarg: boolean,
  seg: HeatmapSegment,
  totals?: { rows: Map<string, number>; cols: Map<string, number> },
): Grid {
  let max = 0;
  let min = Number.POSITIVE_INFINITY;
  for (const r of values)
    for (const v of r)
      if (v > 0) {
        max = Math.max(max, v);
        min = Math.min(min, v);
      }
  const sum = (xs: number[]) => xs.reduce((a, v) => a + v, 0);
  return {
    axes,
    rows,
    cols,
    values,
    // the server's totals are exact (distinct counts, per-day averages); sums only where it has none for the key
    rowTotals: rowMarg
      ? rows.map((r, i) => totals?.rows.get(k(r.key)) ?? (totals ? 0 : sum(values[i])))
      : null,
    colTotals: colMarg
      ? cols.map(
          (c, j) =>
            totals?.cols.get(k(c.key)) ?? (totals ? 0 : sum(values.map((row) => row[j] ?? 0))),
        )
      : null,
    max,
    min: max > 0 ? min : 0,
    total: seg.total,
  };
}

export function buildGrid(r: TimeHeatmapResult, seg: HeatmapSegment, o: GridOptions): Grid {
  if (r.axes === "calendar" && r.meta?.source !== "sql") return calendarGrid(r, seg, o.first);
  const rows = rowAxis(r, o.first);
  // SQL calendars keep their own column keys (free text); `hourAxis` labels them as they are
  const cols = hourAxis(r.cols, o.cycle);
  const ri = new Map(rows.map((x, i) => [k(x.key), i]));
  const ci = new Map(cols.map((x, i) => [k(x.key), i]));
  const values = rows.map(() => cols.map(() => 0));
  for (const [row, col, v] of seg.cells) {
    const i = ri.get(k(row));
    const j = ci.get(k(col));
    if (i !== undefined && j !== undefined) values[i][j] += v;
  }
  return finish(r.axes, rows, cols, values, !!seg.row_totals, !!seg.col_totals, seg, {
    rows: new Map((seg.row_totals ?? []).map(([x, v]) => [k(x), v])),
    cols: new Map((seg.col_totals ?? []).map(([x, v]) => [k(x), v])),
  });
}

/** 0..1 position of a value on the colour scale (15 §3.9: value/max over `scale`). */
export function level(v: number, max: number, scale: TimeHeatmapOptions["scale"] = "sqrt") {
  if (v <= 0 || max <= 0) return 0;
  const x = Math.min(v / max, 1);
  if (scale === "linear") return x;
  if (scale === "log") return Math.log1p(v) / Math.log1p(max);
  return Math.sqrt(x);
}

/** The cell fill: `--muted` when empty, else `--chart-1` mixed from 22 % to 100 % (in OKLab: no hue detour). */
export function cellFill(v: number, max: number, scale?: TimeHeatmapOptions["scale"]) {
  const l = level(v, max, scale);
  if (l === 0) return "var(--muted)";
  return `color-mix(in oklab, var(--chart-1) ${(22 + 78 * l).toFixed(0)}%, var(--muted))`;
}

/** "4 events", "12 users", or the number alone for property maths. */
export function valueText(v: number, math?: string | null) {
  const n = fmtNumber(Math.round(v * 100) / 100);
  if (!math || math === "total") return t("th.unit.events", { n });
  if (math === "unique_users") return t("th.unit.users", { n });
  if (math === "unique_sessions") return t("th.unit.sessions", { n });
  return n;
}

/** The accessible name and tooltip of a cell, in data orientation. */
export function cellText(
  g: Grid,
  i: number,
  j: number,
  o: { math?: string | null; timeZone?: string },
) {
  const v = g.values[i]?.[j] ?? 0;
  const row = g.rows[i];
  const col = g.cols[j];
  const parts =
    g.axes === "calendar" ? [dateLabel(dayAt(col, row), "long")] : [`${row.label} ${col.long}`];
  parts.push(valueText(v, o.math));
  const of = g.rowTotals?.[i] ?? g.values[i].reduce((a, x) => a + x, 0);
  if (g.axes !== "calendar" && v > 0 && of > 0)
    parts.push(t("th.share_of", { pct: fmtRatio(v / of), of: row.long }));
  if (o.timeZone) parts.push(o.timeZone);
  return parts.join(" · ");
}

// a calendar cell's date: its column's first day plus the row's distance from it
function dayAt(col: AxisItem, row: AxisItem) {
  const s = dayNum(k(col.key));
  return isoOf(s + ((Number(row.key) - isoWeekday(s) + 7) % 7));
}

/** "View as table": rows × columns with totals (calendars as weeks × weekdays). */
export function gridTable(g: Grid, format: (n: number) => string = fmtNumber) {
  const tr = g.axes === "calendar";
  const rows = tr ? g.cols : g.rows;
  const cols = tr ? g.rows : g.cols;
  const at = (i: number, j: number) => (tr ? g.values[j][i] : g.values[i][j]);
  const rowTotals = tr ? g.colTotals : g.rowTotals;
  const colTotals = tr ? g.rowTotals : g.colTotals;
  const sum = (xs: number[]) => xs.reduce((a, v) => a + v, 0);
  return {
    columns: ["", ...cols.map((c) => c.label), t("th.total")],
    rows: [
      ...rows.map((r, i) => {
        const vals = cols.map((_, j) => at(i, j));
        return [r.long, ...vals.map((v) => format(v)), format(rowTotals?.[i] ?? sum(vals))];
      }),
      [
        t("th.total"),
        ...cols.map((_, j) => format(colTotals?.[j] ?? sum(rows.map((__, i) => at(i, j))))),
        format(g.total),
      ],
    ],
  };
}

/** The busy run's text: "around 16" or, for 3+ hours, "between 14 and 17". */
function bandText(band: [number, number] | undefined, peak: number, cycle: HourCycle) {
  const len = band ? ((band[1] - band[0] + 24) % 24) + 1 : 1;
  return band && len >= 3
    ? t("th.between", { from: hourLabel(band[0], cycle), to: hourLabel(band[1], cycle) })
    : t("th.around", { hour: hourLabel(peak, cycle) });
}

/**
 * The summary line (15 §3.6) from the server's facts: the rule's sentence, then ", in your time zone" (viewer zone)
 * or ", Europe/Rome time" (a zone other than the viewer's); SQL results state no zone.
 */
export function summaryText(
  r: TimeHeatmapResult,
  s: HeatmapSummary | null | undefined,
  o: { cycle: HourCycle; viewerZone?: string },
): string | null {
  if (!s) return null;
  let text: string;
  switch (s.kind) {
    case "sparse":
      return t("th.sum.sparse");
    case "flat":
      text = t(
        r.axes === "weekday_hour"
          ? "th.sum.flat_week"
          : r.axes === "monthday_hour"
            ? "th.sum.flat_month"
            : "th.sum.flat",
      );
      break;
    case "weekday_band":
      text = t("th.sum.weekdays", {
        when: bandText(s.band, Number(s.band?.[0] ?? 0), o.cycle),
      });
      break;
    case "weekend":
      text = t("th.sum.weekend", { when: bandText(undefined, Number(s.col ?? 0), o.cycle) });
      break;
    case "peak": {
      const day =
        r.axes === "weekday_hour"
          ? dayName(Number(s.row))
          : r.axes === "monthday_hour"
            ? t("th.day_of_month", { n: String(s.row) })
            : dateLabel(String(s.row));
      text = t("th.sum.peak", { day, when: bandText(s.band, Number(s.col ?? 0), o.cycle) });
      break;
    }
    case "peak_day":
      text = t("th.sum.peak_day", { day: dateLabel(String(s.date ?? "")) });
      if (s.col != null) text += ` ${t("th.around", { hour: hourLabel(Number(s.col), o.cycle) })}`;
      break;
    default:
      return null;
  }
  return text + zoneSuffix(r, o.viewerZone);
}

export function zoneSuffix(r: TimeHeatmapResult, viewer?: string) {
  if (r.meta?.source === "sql") return "";
  const zone = r.meta?.timezone ?? r.timezone;
  if (r.meta?.timezone_source === "viewer") return t("th.in_your_zone");
  if (zone && viewer && zone !== viewer) return t("th.zone_time", { zone });
  return "";
}

/**
 * Summary facts for a client-bucketed grid (a SQL result read as weekday × hour by the browser): `sparse` under 20 or
 * fewer than 5 cells, else the busiest cell and the run of hours around it at ≥ 70 % of it (≤ 4, wrapping).
 */
export function peakFacts(values: number[][], rowKeys: number[]): HeatmapSummary {
  let total = 0;
  let cells = 0;
  let best = { r: 0, c: 0, v: 0 };
  values.forEach((row, r) => {
    row.forEach((v, c) => {
      total += v;
      if (v > 0) cells++;
      if (v > best.v) best = { r, c, v };
    });
  });
  if (total < 20 || cells < 5) return { kind: "sparse" };
  const row = values[best.r];
  const at = (h: number) => row[(h + 24) % 24] ?? 0;
  let lo = best.c;
  let hi = best.c;
  while (hi - lo < 3) {
    const left = at(lo - 1);
    const right = at(hi + 1);
    const next = Math.max(left, right);
    if (next < 0.7 * best.v) break;
    if (left >= right) lo--;
    else hi++;
  }
  return {
    kind: "peak",
    row: rowKeys[best.r],
    col: best.c,
    value: best.v,
    share: best.v / total,
    band: [(lo + 24) % 24, hi % 24],
  };
}

/** The message key of a time heatmap option value (builder choices). */
export const optKey = (group: string, value: string) => `th.${group}.${value}` as MessageKey;
