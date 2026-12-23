// ECharts option builders for the categorical chart types (15 §4: bar, line/area on categories, pie, donut, scatter,
// treemap, gauge). Pure (no DOM), so tests check them per type and the server render (15 §6.3) can reuse them. The
// look follows DESIGN.md "Charts": dashed horizontal gridlines at ~18 % ink, 11px axis labels, series colours in
// palette order, the tooltip on the popover surface, no animation.
import type { PathNode, PathsResult } from "./types.ts";

/** Resolved colours (canvas cannot read CSS variables). */
export interface ChartTheme {
  colors: string[];
  /** axis text (muted foreground) */
  ink: string;
  /** gridlines and empty gauge track */
  grid: string;
  tip: { bg: string; fg: string; border: string };
  /** the page background (cell gaps of heatmaps); the server render sets it */
  background?: string;
  /** gauge band colours (success, warning, destructive); the first series colour without them */
  tones?: Record<GaugeTone, string>;
}

export type GaugeTone = "good" | "warn" | "bad";
/** A gauge band: the arc from the previous band's end up to `to` drawn in `tone` (15 §4). */
export interface GaugeBand {
  to: number;
  tone: GaugeTone;
}

export type Fmt = (n: number) => string;
type Option = Record<string, unknown>;

const FONT = '"Inter Variable", ui-sans-serif, system-ui, sans-serif';

/** `c` (rgb(), rgba() or #rrggbb) at alpha `a`; other notations are returned unchanged. */
export function alpha(c: string, a: number): string {
  const rgb = /^rgba?\((\d+),\s*(\d+),\s*(\d+)/.exec(c);
  if (rgb) return `rgba(${rgb[1]},${rgb[2]},${rgb[3]},${a})`;
  const hex = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(c);
  if (hex)
    return `rgba(${Number.parseInt(hex[1], 16)},${Number.parseInt(hex[2], 16)},${Number.parseInt(hex[3], 16)},${a})`;
  return c;
}

function base(th: ChartTheme, fmt: Fmt, trigger: "axis" | "item", legend: boolean): Option {
  return {
    animation: false,
    color: th.colors,
    textStyle: { fontFamily: FONT, fontSize: 11, color: th.ink },
    tooltip: {
      trigger,
      confine: true,
      backgroundColor: th.tip.bg,
      borderColor: th.tip.border,
      borderWidth: 1,
      padding: [6, 10],
      textStyle: { color: th.tip.fg, fontSize: 12, fontFamily: FONT },
      extraCssText: "border-radius:8px;box-shadow:none;",
      valueFormatter: (v: unknown) => (typeof v === "number" ? fmt(v) : "–"),
      ...(trigger === "axis"
        ? { axisPointer: { type: "line", lineStyle: { color: th.grid } } }
        : {}),
    },
    legend: legend
      ? {
          type: "scroll",
          top: 0,
          left: 0,
          icon: "roundRect",
          itemWidth: 8,
          itemHeight: 8,
          itemGap: 16,
          textStyle: { color: th.ink, fontSize: 12 },
          pageTextStyle: { color: th.ink },
        }
      : { show: false },
  };
}

const valueAxis = (th: ChartTheme, fmt: Fmt, log: boolean) => ({
  type: log ? "log" : "value",
  splitNumber: 4,
  axisLabel: { color: th.ink, fontSize: 11, formatter: (v: number) => fmt(v) },
  axisLine: { show: false },
  axisTick: { show: false },
  splitLine: { lineStyle: { color: th.grid, type: [3, 3] } },
});

const categoryAxis = (th: ChartTheme, categories: string[], gap: boolean) => ({
  type: "category",
  data: categories,
  boundaryGap: gap,
  // a dozen categories or fewer: every label, truncated to its slot; more: ECharts thins them
  axisLabel: {
    color: th.ink,
    fontSize: 11,
    width: 96,
    overflow: "truncate",
    ...(categories.length <= 12 ? { interval: 0 } : { hideOverlap: true }),
  },
  axisTick: { show: false },
  axisLine: { lineStyle: { color: th.grid } },
});

/** Log axes cannot draw 0 or negatives: those values become gaps. */
const forLog = (vals: (number | null)[], log: boolean) =>
  log ? vals.map((v) => (v != null && v > 0 ? v : null)) : vals;

export interface CartesianSpec {
  kind: "bar" | "line" | "area";
  categories: string[];
  series: { name: string; values: (number | null)[] }[];
  stacked?: boolean;
  horizontal?: boolean;
  log?: boolean;
  legend?: boolean;
  format: Fmt;
}

/** Bars (grouped or stacked, vertical or horizontal) and lines/areas over categories. */
export function cartesianOption(s: CartesianSpec, th: ChartTheme): Option {
  const legend = (s.legend ?? true) && s.series.length > 1;
  const log = !!s.log && !s.stacked;
  const cat = {
    ...categoryAxis(th, s.categories, s.kind === "bar"),
    // horizontal bars read top-down in result order
    ...(s.horizontal ? { inverse: true } : {}),
  };
  const val = valueAxis(th, s.format, log);
  return {
    ...base(th, s.format, "axis", legend),
    grid: { left: 4, right: 16, top: legend ? 32 : 12, bottom: 4, containLabel: true },
    xAxis: s.horizontal ? val : cat,
    yAxis: s.horizontal ? cat : val,
    series: s.series.map((x) => ({
      name: x.name,
      type: s.kind === "bar" ? "bar" : "line",
      data: forLog(x.values, log),
      ...(s.stacked ? { stack: "total" } : {}),
      ...(s.kind === "bar"
        ? {
            barMaxWidth: 46,
            itemStyle: { borderRadius: s.horizontal ? [0, 3, 3, 0] : [3, 3, 0, 0] },
          }
        : {
            smooth: true,
            smoothMonotone: "x",
            showSymbol: s.categories.length <= 1,
            symbolSize: 6,
            lineStyle: { width: 2 },
            connectNulls: false,
          }),
      ...(s.kind === "area" ? { areaStyle: { opacity: s.stacked ? 0.8 : 0.3 } } : {}),
      emphasis: { focus: "series" },
    })),
  };
}

export interface PieSpec {
  slices: { name: string; value: number }[];
  donut?: boolean;
  legend?: boolean;
  format: Fmt;
}

/** Each value's share of the total (negative and zero values are left out: a share cannot be negative). */
export function pieOption(s: PieSpec, th: ChartTheme): Option {
  const legend = s.legend ?? true;
  return {
    ...base(th, s.format, "item", legend),
    tooltip: {
      ...(base(th, s.format, "item", false).tooltip as Option),
      formatter: (p: { name: string; value: number; percent: number }) =>
        `${escapeHtml(p.name)}: ${s.format(p.value)} (${p.percent}%)`,
    },
    series: [
      {
        type: "pie",
        radius: s.donut ? ["48%", "72%"] : [0, "72%"],
        center: ["50%", legend ? "56%" : "50%"],
        padAngle: 1,
        itemStyle: { borderRadius: 3 },
        // short lines and no outer margin: in a narrow tile the names keep their room
        label: { color: th.ink, fontSize: 11, formatter: "{b} {d}%", bleedMargin: 0 },
        labelLine: { length: 8, length2: 6, lineStyle: { color: th.grid } },
        data: s.slices.filter((x) => x.value > 0),
      },
    ],
  };
}

export interface ScatterSpec {
  groups: { name: string; points: [number, number, number?][] }[];
  xName: string;
  yName: string;
  /** the size column's range, when points carry a third value */
  sizeRange?: [number, number];
  log?: boolean;
  legend?: boolean;
  format: Fmt;
  formatX: Fmt;
}

/** x/y numeric points, one series per colour group; a size column scales the symbols 6–28 px (by area). */
export function scatterOption(s: ScatterSpec, th: ChartTheme): Option {
  const legend = (s.legend ?? true) && s.groups.length > 1;
  const [lo, hi] = s.sizeRange ?? [0, 0];
  const size = (p: number[]) =>
    p[2] == null || hi <= lo ? 8 : 6 + Math.sqrt((p[2] - lo) / (hi - lo)) * 22;
  const x = valueAxis(th, s.formatX, false);
  return {
    ...base(th, s.format, "item", legend),
    tooltip: {
      ...(base(th, s.format, "item", false).tooltip as Option),
      formatter: (p: { seriesName: string; value: number[] }) =>
        `${legend ? `${escapeHtml(p.seriesName)}<br/>` : ""}${escapeHtml(s.xName)}: ${s.formatX(p.value[0])}<br/>${escapeHtml(s.yName)}: ${s.format(p.value[1])}`,
    },
    grid: { left: 4, right: 16, top: legend ? 32 : 12, bottom: 4, containLabel: true },
    xAxis: { ...x, scale: true, splitLine: { show: false } },
    yAxis: { ...valueAxis(th, s.format, !!s.log), scale: !s.log },
    series: s.groups.map((g) => ({
      name: g.name,
      type: "scatter",
      symbolSize: size,
      itemStyle: { opacity: 0.75 },
      data: s.log ? g.points.filter((p) => p[1] > 0) : g.points,
      large: g.points.length > 2000,
    })),
  };
}

export interface TreeNode {
  name: string;
  value: number;
  children?: TreeNode[];
}

/** Shares as nested rectangles (two levels at most). */
export function treemapOption(
  s: { nodes: TreeNode[]; format: Fmt; label: string },
  th: ChartTheme,
): Option {
  return {
    ...base(th, s.format, "item", false),
    tooltip: {
      ...(base(th, s.format, "item", false).tooltip as Option),
      formatter: (p: { name: string; value: number }) =>
        `${escapeHtml(p.name)}: ${s.format(p.value)}`,
    },
    series: [
      {
        type: "treemap",
        name: s.label,
        roam: false,
        nodeClick: false,
        breadcrumb: { show: false },
        top: 0,
        left: 0,
        right: 0,
        bottom: 0,
        label: { fontSize: 12, color: "#fff" },
        upperLabel: { show: true, height: 20, fontSize: 11, color: "#fff" },
        itemStyle: { borderColor: "transparent", gapWidth: 2, borderRadius: 3 },
        levels: [
          // the root: no band with the series name
          { upperLabel: { show: false }, itemStyle: { gapWidth: 3, borderWidth: 0 } },
          { colorSaturation: [0.35, 0.6], itemStyle: { gapWidth: 1, borderColorSaturation: 0.6 } },
        ],
        data: s.nodes.filter((n) => n.value > 0),
      },
    ],
  };
}

/** A rounded "nice" maximum for a gauge with no range set (4 111 → 5 000). */
export function niceMax(v: number): number {
  if (!(v > 0)) return 1;
  const p = 10 ** Math.floor(Math.log10(v));
  const m = v / p;
  return (m <= 1 ? 1 : m <= 2 ? 2 : m <= 5 ? 5 : 10) * p;
}

/** One value on an arc between `min` and `max`, with an optional `target` tick and coloured `bands` (the value's
 * band colours the progress arc). With no `max` the range rounds up from the larger of value and target. */
export function gaugeOption(
  s: {
    value: number | null;
    name: string;
    min?: number;
    max?: number;
    target?: number;
    bands?: GaugeBand[];
    format: Fmt;
  },
  th: ChartTheme,
): Option {
  const min = s.min ?? 0;
  const top = Math.max(s.value ?? 0, s.target ?? Number.NEGATIVE_INFINITY, min + 1);
  const max = s.max != null && s.max > min ? s.max : niceMax(top);
  const frac = (v: number) => Math.min(1, Math.max(0, (v - min) / (max - min)));
  const bands = (s.bands ?? []).filter((b) => Number.isFinite(b.to)).sort((a, b) => a.to - b.to);
  const tone = (b: GaugeBand) => th.tones?.[b.tone] ?? th.colors[0];
  const v = s.value;
  const hit = v == null ? undefined : bands.find((b) => v <= b.to);
  // colour stops, strictly increasing: ECharts draws a zero-length stop as a full disc
  const track: [number, string][] = [];
  for (const [at, color] of [
    ...bands.map((b): [number, string] => [frac(b.to), alpha(tone(b), 0.3)]),
    [1, th.grid] as [number, string],
  ])
    if (at > (track.at(-1)?.[0] ?? 0)) track.push([at, color]);
  const ring = { startAngle: 210, endAngle: -30, radius: "92%", center: ["50%", "58%"], min, max };
  const series: Option[] = [
    {
      type: "gauge",
      ...ring,
      progress: {
        show: true,
        width: 12,
        roundCap: true,
        itemStyle: { color: hit ? tone(hit) : th.colors[0] },
      },
      axisLine: { roundCap: true, lineStyle: { width: 12, color: track } },
      pointer: { show: false },
      axisTick: { show: false },
      splitLine: { show: false },
      axisLabel: { show: false },
      anchor: { show: false },
      title: { offsetCenter: [0, "36%"], color: th.ink, fontSize: 12 },
      detail: {
        offsetCenter: [0, "0%"],
        color: th.tip.fg,
        fontSize: 24,
        fontWeight: 500,
        formatter: (v: number) => s.format(v),
      },
      data: [{ value: s.value ?? 0, name: s.name }],
    },
  ];
  if (s.target != null && Number.isFinite(s.target))
    // the target: a short tick across the arc (a pointer pushed out to the track)
    series.push({
      type: "gauge",
      ...ring,
      axisLine: { show: false },
      progress: { show: false },
      axisTick: { show: false },
      splitLine: { show: false },
      axisLabel: { show: false },
      anchor: { show: false },
      title: { show: false },
      detail: { show: false },
      pointer: {
        show: true,
        icon: "rect",
        length: "16%",
        width: 3,
        offsetCenter: [0, "-80%"],
        itemStyle: { color: th.tip.fg },
      },
      data: [{ value: Math.min(max, Math.max(min, s.target)), name: "target" }],
    });
  return { ...base(th, s.format, "item", false), tooltip: { show: false }, series };
}

const escapeHtml = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

/** A paths result as a sankey (08 §2.1, U5): nodes keyed by level so the graph is acyclic, labelled by name. */
export function sankeyOption(r: PathsResult, th: ChartTheme): Option {
  const key = (level: number, n: PathNode) => `${level} ${n.type}:${n.name}`;
  const names = new Map<string, { level: number; node: PathNode }>();
  for (const n of r.nodes) names.set(key(n.level, n.node), { level: n.level, node: n.node });
  for (const e of r.edges) {
    names.set(key(e.level, e.source), { level: e.level, node: e.source });
    names.set(key(e.level + 1, e.target), { level: e.level + 1, node: e.target });
  }
  return {
    animation: false,
    color: th.colors,
    textStyle: { fontFamily: FONT, fontSize: 11, color: th.ink },
    tooltip: { trigger: "item" },
    series: [
      {
        type: "sankey",
        emphasis: { focus: "adjacency" },
        nodeAlign: "left",
        label: { color: th.ink, fontSize: 11 },
        data: [...names.entries()].map(([name, v]) => ({
          name,
          depth: v.level - 1,
          label: { formatter: v.node.name },
        })),
        links: r.edges.map((e) => ({
          source: key(e.level, e.source),
          target: key(e.level + 1, e.target),
          value: e.count,
        })),
        lineStyle: { color: "gradient", opacity: 0.35 },
      },
    ],
  };
}

export interface HeatmapSpec {
  /** top to bottom */
  rows: string[];
  /** left to right */
  cols: string[];
  /** [col index, row index, value]; missing cells are empty */
  cells: [number, number, number][];
  /** marginal totals beside the grid (time heatmaps, 15 §3.9) */
  rowTotals?: number[];
  colTotals?: number[];
  /** "sqrt" (default) | "linear" | "log": how values map onto the colour ramp */
  scale?: "sqrt" | "linear" | "log";
  format: Fmt;
}

/** A grid of cells shaded from the background to the first series colour (retention, time heatmaps, SQL heatmaps),
 * with optional marginal bars (row totals right, column totals on top). */
export function heatmapOption(s: HeatmapSpec, th: ChartTheme): Option {
  const max = Math.max(0, ...s.cells.map((c) => c[2]));
  const level = (v: number) => {
    if (!(max > 0) || !(v > 0)) return 0;
    if (s.scale === "linear") return v / max;
    if (s.scale === "log") return Math.log1p(v) / Math.log1p(max);
    return Math.sqrt(v / max);
  };
  const right = s.rowTotals ? 56 : 8;
  const top = s.colTotals ? 40 : 4;
  const label = { color: th.ink, fontSize: 11 };
  const hidden = { show: false };
  const grids: Option[] = [{ left: 4, right, top, bottom: 4, containLabel: true }];
  const xAxis: Option[] = [
    {
      type: "category",
      data: s.cols,
      gridIndex: 0,
      position: "bottom",
      axisLabel: { ...label, hideOverlap: true },
      axisTick: hidden,
      axisLine: hidden,
      splitArea: hidden,
    },
  ];
  const yAxis: Option[] = [
    {
      type: "category",
      data: s.rows,
      gridIndex: 0,
      inverse: true,
      axisLabel: { ...label, hideOverlap: true },
      axisTick: hidden,
      axisLine: hidden,
    },
  ];
  const series: Option[] = [
    {
      type: "heatmap",
      xAxisIndex: 0,
      yAxisIndex: 0,
      // the 4th dimension is the cell's level on the colour ramp (the visual map reads it, tooltips the value)
      data: s.cells.filter((c) => c[2] > 0).map((c) => [...c, level(c[2])]),
      itemStyle: { borderColor: th.background ?? "transparent", borderWidth: 2, borderRadius: 3 },
      label: hidden,
    },
  ];
  if (s.rowTotals) {
    grids.push({ right: 4, width: right - 12, top, bottom: 4, containLabel: false });
    xAxis.push({ type: "value", gridIndex: 1, show: false });
    yAxis.push({ type: "category", data: s.rows, gridIndex: 1, inverse: true, show: false });
    series.push({
      type: "bar",
      xAxisIndex: 1,
      yAxisIndex: 1,
      data: s.rowTotals,
      barWidth: "60%",
      itemStyle: { color: alpha(th.colors[0], 0.5), borderRadius: [0, 2, 2, 0] },
    });
  }
  if (s.colTotals) {
    grids.push({ left: 4, right, top: 4, height: top - 12, containLabel: false });
    xAxis.push({ type: "category", data: s.cols, gridIndex: grids.length - 1, show: false });
    yAxis.push({ type: "value", gridIndex: grids.length - 1, show: false });
    series.push({
      type: "bar",
      xAxisIndex: xAxis.length - 1,
      yAxisIndex: yAxis.length - 1,
      data: s.colTotals,
      barWidth: "60%",
      itemStyle: { color: alpha(th.colors[0], 0.5), borderRadius: [2, 2, 0, 0] },
    });
  }
  return {
    ...base(th, s.format, "item", false),
    visualMap: {
      type: "continuous",
      show: false,
      seriesIndex: 0,
      dimension: 3,
      min: 0,
      max: 1,
      inRange: { color: [alpha(th.colors[0], 0.12), alpha(th.colors[0], 1)] },
    },
    grid: grids,
    xAxis,
    yAxis,
    series,
  };
}
