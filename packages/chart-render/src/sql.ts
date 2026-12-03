// The SQL result viz model (15 §4), shared by the SQL page and the server render (15 §6.3): result and viz types,
// the default chart of a result shape and `chartData`, the columnar series every SQL chart draws.
import type { GaugeBand, TreeNode } from "./options.ts";

export interface SqlColumn {
  name: string;
  type: string;
}

export interface SqlResult {
  columns: SqlColumn[];
  rows: unknown[][];
  sql: string;
  meta: {
    query_id?: string;
    query_ms?: number;
    rows_read?: number;
    bytes_read?: number;
    row_limit?: number;
    truncated?: boolean;
    cached?: boolean;
  };
}

/** The chart types of a SQL result (15 §4); "table" is "no chart chosen" (the editor then charts the default),
 * "stacked" is the older name of a stacked area. */
export const VIZ_TYPES = [
  "line",
  "area",
  "bar",
  "bar_list",
  "pie",
  "donut",
  "scatter",
  "number",
  "gauge",
  "heatmap",
  "time_heatmap",
  "treemap",
] as const;
export type VizType = (typeof VIZ_TYPES)[number] | "table" | "stacked";
export type AxisFormat = "number" | "percent" | "currency" | "bytes" | "duration";

export interface Viz {
  type: VizType;
  /** the dimension: x axis, pie/bar-list labels, heatmap columns, the timestamp of a time heatmap */
  x?: string;
  /** the measures */
  y?: string[];
  /** break down by: one series per value (line, area, bar), heatmap rows, scatter colour, treemap second level */
  split?: string;
  /** scatter: the bubble size column */
  size?: string;
  stacked?: boolean;
  horizontal?: boolean;
  format?: AxisFormat;
  /** ISO 4217 code for `format: "currency"` (default USD) */
  currency?: string;
  log?: boolean;
  /** default true */
  legend?: boolean;
  sort?: "desc" | "asc" | "label";
  /** top N categories, the rest summed into "Other" */
  limit?: number;
  /** gauge range */
  min?: number;
  max?: number;
  /** gauge: the value to reach, drawn as a tick on the arc */
  target?: number;
  /** gauge: coloured ranges of the arc, each up to its `to` */
  bands?: GaugeBand[];
}

/** A cell as text: JSON for arrays/objects, empty for null. */
export function cellText(v: unknown): string {
  if (v === null || v === undefined) return "";
  return typeof v === "object" ? JSON.stringify(v) : String(v);
}

const NUMERIC = /^(Nullable\()?(U?Int\d+|Float\d+|Decimal)/;
const TIME = /^(Nullable\()?(Date|DateTime)/;
export const isNumericType = (type: string) => NUMERIC.test(type);
export const isTimeType = (type: string) => TIME.test(type);

const DATE_ONLY = /^(Nullable\()?Date(32)?(\)|$)/;
/** The label of a null or empty x / split value. */
export const NONE_LABEL = "(none)";

export const colIndex = (result: { columns: SqlColumn[] }, name?: string) =>
  name ? result.columns.findIndex((c) => c.name === name) : -1;

/** A cell as a number: null for null, empty, boolean, non-numeric or non-finite values (CH quotes 64-bit ints). */
export function cellNumber(v: unknown): number | null {
  if (v === null || v === undefined || v === "" || typeof v === "boolean") return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}

/** A chart default from the result's shape (15 §7): a time column → line (split by a text column when there is
 * one); one text column + one measure → bar list, + more measures → grouped bars; two text columns → heatmap; a
 * single row of numbers → number; only numeric columns → scatter; null when nothing plots. */
export function defaultViz(columns: SqlColumn[], rows?: unknown[][]): Viz | null {
  const nums = columns.filter((c) => isNumericType(c.type)).map((c) => c.name);
  const time = columns.find((c) => isTimeType(c.type));
  const dims = columns
    .filter((c) => !isNumericType(c.type) && !isTimeType(c.type))
    .map((c) => c.name);
  if (nums.length === 0) return null;
  if (time)
    return dims.length
      ? { type: "line", x: time.name, y: [nums[0]], split: dims[0] }
      : { type: "line", x: time.name, y: nums };
  if (dims.length >= 2) return { type: "heatmap", x: dims[1], split: dims[0], y: [nums[0]] };
  if (dims.length === 1)
    return nums.length === 1
      ? { type: "bar_list", x: dims[0], y: nums }
      : { type: "bar", x: dims[0], y: nums };
  if (nums.length >= 2 && (rows?.length ?? 2) > 1)
    return { type: "scatter", x: nums[0], y: [nums[1]] };
  return { type: "number", y: nums.slice(0, 2) };
}

/** Types that draw one measure. */
export const SINGLE_MEASURE = new Set<VizType>([
  "bar_list",
  "pie",
  "donut",
  "scatter",
  "gauge",
  "heatmap",
  "time_heatmap",
  "treemap",
]);

/** `v` switched to `type`, with the columns that type needs filled in from the result where `v` lacks them. */
export function retarget(v: Viz, type: VizType, columns: SqlColumn[]): Viz {
  const nums = columns.filter((c) => isNumericType(c.type)).map((c) => c.name);
  const times = columns.filter((c) => isTimeType(c.type)).map((c) => c.name);
  const dims = columns
    .filter((c) => !isNumericType(c.type) && !isTimeType(c.type))
    .map((c) => c.name);
  const next: Viz = { ...v, type };
  if (type === "time_heatmap") next.x = v.x && times.includes(v.x) ? v.x : times[0];
  else if (type === "scatter") {
    next.x = v.x && nums.includes(v.x) ? v.x : nums[0];
    next.split = v.split && dims.includes(v.split) ? v.split : undefined;
  } else if (type !== "number" && type !== "gauge" && (!next.x || nums.includes(next.x)))
    // a numeric x (from a scatter) becomes a dimension where there is one
    next.x = dims[0] ?? times[0] ?? next.x ?? columns[0]?.name;
  if (type === "heatmap" && (!next.split || next.split === next.x))
    next.split = [...dims, ...times].find((c) => c !== next.x);
  let y = (next.y ?? []).filter((n) => n !== next.x);
  if (!y.length) y = nums.filter((n) => n !== next.x).slice(0, 1);
  next.y = SINGLE_MEASURE.has(type) ? y.slice(0, 1) : y;
  return next;
}

/** The viz with the older "stacked" type spelled as a stacked area. */
export const normalizeViz = (v: Viz): Viz =>
  v.type === "stacked" ? { ...v, type: "area", stacked: true } : v;

/** Whether `v` names everything its type needs to draw. */
export function vizReady(v: Viz | null | undefined): v is Viz {
  if (!v || v.type === "table") return false;
  if (v.type === "time_heatmap") return !!v.x;
  if (!v.y?.length) return false;
  if (v.type === "number" || v.type === "gauge") return true;
  return !!v.x;
}

/** Whether every column `v` names is in `columns` (a re-run with other columns falls back to the default chart). */
export function vizFits(v: Viz, columns: SqlColumn[]): boolean {
  const names = new Set(columns.map((c) => c.name));
  return [v.x, v.split, v.size, ...(v.y ?? [])].every((n) => n === undefined || names.has(n));
}

export interface ChartData {
  /** x is a time column: `xs` are epoch seconds, ascending */
  time: boolean;
  /** a Date column (no time of day): its buckets are UTC midnights, to be shown in UTC */
  dateOnly: boolean;
  /** epoch seconds (time) or the category index */
  xs: number[];
  /** the x values as text: the category, or a time's raw value; "(none)" for null */
  labels: string[];
  ys: (number | null)[][];
  /** one per series: the y column, the split value, or "split · y" */
  names: string[];
}

/** At most this many series from a split (line, area, bar; DESIGN.md "Charts": ≤ 6); the rest sum into "Other". */
export const SPLIT_MAX = 6;
const SPLIT_CAPPED = new Set<VizType>(["line", "area", "bar", "stacked"]);
/** Default top-N per type (15 §4: ≤ 12 slices); unset means every category. */
const DEFAULT_LIMIT: Partial<Record<VizType, number>> = {
  pie: 12,
  donut: 12,
  bar_list: 100,
  bar: 100,
  treemap: 100,
};

/** Element-wise sum over `n` positions; null where every input is null. */
function addUp(cols: (number | null)[][], n: number): (number | null)[] {
  return Array.from({ length: n }, (_, i) => {
    let s: number | null = null;
    for (const c of cols) if (c[i] != null) s = (s ?? 0) + (c[i] as number);
    return s;
  });
}

/** Columnar series for a chart. Rows are grouped by x (and the split value), summing duplicates; a time x is sorted
 * ascending with unparseable times dropped (uPlot needs ascending, unique x); categories may be sorted and cut to
 * the top N with the rest summed into "Other". */
export function chartData(result: SqlResult, viz: Viz, other = "Other"): ChartData {
  const xi = colIndex(result, viz.x);
  const si = colIndex(result, viz.split);
  const yNames = (viz.y ?? []).filter((n) => colIndex(result, n) >= 0);
  const yis = yNames.map((n) => colIndex(result, n));
  const xType = xi >= 0 ? result.columns[xi].type : "";
  const time = isTimeType(xType);
  const index = new Map<string, number>();
  const labels: string[] = [];
  const rawXs: number[] = [];
  const cells = new Map<string, (number | null)[]>();
  for (const r of result.rows) {
    let key = xi >= 0 ? cellText(r[xi]) : "";
    let x = 0;
    if (time) {
      x = epochMs(key) / 1000;
      if (Number.isNaN(x)) continue;
      key = String(x);
    }
    let i = index.get(key);
    if (i === undefined) {
      i = labels.length;
      index.set(key, i);
      labels.push(time ? cellText(r[xi]) : key || NONE_LABEL);
      rawXs.push(x);
    }
    const part = si >= 0 ? cellText(r[si]) || NONE_LABEL : null;
    yis.forEach((yi, k) => {
      const name = part === null ? yNames[k] : yNames.length > 1 ? `${part} · ${yNames[k]}` : part;
      let vals = cells.get(name);
      if (!vals) {
        vals = [];
        cells.set(name, vals);
      }
      const v = cellNumber(r[yi]);
      if (v !== null) vals[i] = (vals[i] ?? 0) + v;
    });
  }
  let names = [...cells.keys()];
  let ys = names.map((k) => labels.map((_, i) => cells.get(k)?.[i] ?? null));

  // positions in display order; index labels.length stands for "Other"
  let order = labels.map((_, i) => i);
  if (time) order.sort((a, b) => rawXs[a] - rawXs[b]);
  else {
    const total = (i: number) => ys.reduce((a, s) => a + (s[i] ?? 0), 0);
    if (viz.sort === "desc") order.sort((a, b) => total(b) - total(a));
    else if (viz.sort === "asc") order.sort((a, b) => total(a) - total(b));
    else if (viz.sort === "label")
      order.sort((a, b) => labels[a].localeCompare(labels[b], undefined, { numeric: true }));
    const limit = viz.limit ?? DEFAULT_LIMIT[viz.type];
    if (limit && limit > 0 && labels.length > limit) {
      // a category already named "Other" (a trends `$other`) folds into the Other bucket, never sits beside it
      const top = new Set(
        order
          .filter((i) => labels[i] !== other)
          .sort((a, b) => total(b) - total(a))
          .slice(0, limit),
      );
      const rest = order.filter((i) => !top.has(i));
      ys = ys.map((s) => [...s, sumOf(rest, s)]);
      order = [...order.filter((i) => top.has(i)), labels.length];
      labels.push(other);
    }
  }
  const outLabels = order.map((i) => labels[i]);
  ys = ys.map((s) => order.map((i) => s[i]));

  // too many split series: keep the largest, sum the rest
  if (si >= 0 && SPLIT_CAPPED.has(viz.type) && names.length > SPLIT_MAX) {
    const size = (s: (number | null)[]) => s.reduce<number>((a, v) => a + Math.abs(v ?? 0), 0);
    const ranked = ys.map((s, k) => ({ k, size: size(s) })).sort((a, b) => b.size - a.size);
    const keep = ranked
      .slice(0, SPLIT_MAX - 1)
      .map((r) => r.k)
      .sort((a, b) => a - b);
    const rest = ranked.slice(SPLIT_MAX - 1).map((r) => ys[r.k]);
    names = [...keep.map((k) => names[k]), other];
    ys = [...keep.map((k) => ys[k]), addUp(rest, outLabels.length)];
  }
  return {
    time,
    dateOnly: DATE_ONLY.test(xType),
    xs: time ? order.map((i) => rawXs[i]) : outLabels.map((_, i) => i),
    labels: outLabels,
    ys,
    names,
  };
}

/** The sum of `s` at `idx`; null when every one is null. */
function sumOf(idx: number[], s: (number | null)[]): number | null {
  return addUp(
    idx.map((i) => [s[i]]),
    1,
  )[0];
}

/** The bucket size of ascending epoch-second xs from the smallest step (ticks and tooltips never finer). */
export function guessInterval(xs: number[]): "minute" | "hour" | "day" | "week" | "month" {
  let step = Number.POSITIVE_INFINITY;
  for (let i = 1; i < xs.length; i++)
    if (xs[i] > xs[i - 1]) step = Math.min(step, xs[i] - xs[i - 1]);
  if (!Number.isFinite(step)) return "day";
  if (step >= 28 * 86_400) return "month";
  if (step >= 7 * 86_400) return "week";
  if (step >= 86_400) return "day";
  if (step >= 3600) return "hour";
  return "minute";
}

/** A ClickHouse Date/DateTime JSON value (`2026-03-01`, `2026-03-01 10:00:00.000`, UTC unless zoned) as epoch ms. */
export function epochMs(v: string): number {
  let s = v.trim().replace(" ", "T");
  if (/^\d{4}-\d\d-\d\d$/.test(s)) s += "T00:00:00";
  if (!/(Z|[+-]\d\d:?\d\d)$/.test(s)) s += "Z";
  return Date.parse(s);
}

/** Points drawn per scatter (15 §4: server-sampled ≤ 20k). */
export const MAX_SCATTER_POINTS = 20_000;

/** The value a number/gauge shows: the latest bucket (a time x, with the one before as the comparison and the
 * series as a sparkline), else the first value with the second measure as the comparison. */
export function headline(data: ChartData): {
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

export function treeNodes(data: ChartData, split: boolean): TreeNode[] {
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
export function scatterSpec(
  result: SqlResult,
  viz: Viz,
  fmt: (n: number) => string,
  formatX: (n: number) => string = fmt,
) {
  const xi = colIndex(result, viz.x);
  const yi = colIndex(result, viz.y?.[0]);
  const zi = colIndex(result, viz.size);
  const gi = colIndex(result, viz.split);
  const groups = new Map<string, [number, number, number?][]>();
  let lo = Number.POSITIVE_INFINITY;
  let hi = Number.NEGATIVE_INFINITY;
  let n = 0;
  for (const r of result.rows) {
    if (n >= MAX_SCATTER_POINTS) break;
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
    formatX,
  };
}
