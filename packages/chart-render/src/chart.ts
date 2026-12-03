// One ECharts option per insight kind and viz (15 §6.3): what the server render draws for exports. Built on the same
// builders as the dashboard's ECharts charts (options.ts) and the same tokens (theme.ts); time series are drawn as
// lines over formatted buckets (the screen uses uPlot, so the server copy matches the rules, not the pixels).
import { downsample, pointsBudget, toColumns } from "./data.ts";
import { type Formats, formats } from "./format.ts";
import {
  alpha,
  type ChartTheme,
  cartesianOption,
  type Fmt,
  gaugeOption,
  heatmapOption,
  pieOption,
  sankeyOption,
  scatterOption,
  treemapOption,
} from "./options.ts";
import {
  chartData,
  headline,
  normalizeViz,
  type SqlResult,
  scatterSpec,
  treeNodes,
  type Viz,
  vizReady,
} from "./sql.ts";
import { english, heatKeyLabel, type Label } from "./table.ts";
import { derive, type Triple, toHex } from "./theme.ts";
import type { InsightResult, TimeHeatmapResult, TrendsResult } from "./types.ts";

type Option = Record<string, unknown>;

/** The insight viz types (02 §10.9, 15 §4) plus the SQL ones. */
export interface RenderViz extends Omit<Partial<Viz>, "type"> {
  type?: string;
  /** gauge target (15 §4) */
  target?: number;
}

export interface ChartOptions {
  locale?: string;
  timeZone?: string;
  label?: Label;
  /** time heatmaps: the segment drawn (default the first) */
  segment?: string;
  /** the chart width in px: time series past 2 points per px are downsampled (LTTB, 08 §2.2) */
  width?: number;
}

/** The chart colours of a theme triple (DESIGN.md "Color": the same derivation as the dashboard). */
export function chartTheme(t: Triple): ChartTheme {
  const k = derive(t).tokens;
  const hex = (n: string) => toHex(k[n]);
  const ink = hex("gray-900");
  return {
    colors: Array.from({ length: 10 }, (_, i) => hex(`chart-${i + 1}`)),
    ink,
    grid: alpha(ink, 0.18),
    tip: { bg: hex("gray-100"), fg: hex("gray-1000"), border: hex("gray-400") },
    background: hex("gray-100"),
  };
}

const lineKind = (type?: string) =>
  type === "bar" ? "bar" : type === "area" || type === "stacked" ? "area" : "line";

/** A big number with its label (the `number` viz): text only. */
function numberOption(items: { name: string; value: number | null }[], th: ChartTheme, fmt: Fmt) {
  const shown = items.slice(0, 4);
  const w = 100 / Math.max(1, shown.length);
  return {
    animation: false,
    graphic: shown.flatMap((it, i) => [
      {
        type: "text",
        left: `${i * w + 2}%`,
        top: "34%",
        style: { text: it.name, fill: th.ink, fontSize: 13 },
      },
      {
        type: "text",
        left: `${i * w + 2}%`,
        top: "46%",
        style: {
          text: it.value == null ? "–" : fmt(it.value),
          fill: th.tip.fg,
          fontSize: 36,
          fontWeight: 500,
        },
      },
    ]),
  };
}

function trendsOption(
  r: TrendsResult,
  viz: RenderViz,
  th: ChartTheme,
  f: Formats,
  o: ChartOptions,
) {
  const l = o.label ?? english;
  const shown = r.formula?.length ? r.formula : r.series;
  const name = (s: { label: string; breakdown: string | null }) =>
    s.breakdown == null ? s.label : `${s.label} · ${s.breakdown || l("insights.none_value")}`;
  const totals = shown.map((s) => ({
    name: name(s),
    value: (s as { total?: number | null }).total ?? s.data.reduce((a, p) => a + (p.value ?? 0), 0),
  }));
  const fmt = f.compact;
  switch (viz.type) {
    case "number":
      return numberOption(totals, th, f.number);
    case "pie":
    case "donut":
      return pieOption(
        {
          slices: topSlices(totals, 12, l("chart.other")),
          donut: viz.type === "donut",
          format: fmt,
        },
        th,
      );
    case "treemap":
      return treemapOption({ nodes: totals, format: fmt, label: shown[0]?.label ?? "" }, th);
    case "gauge":
      return gaugeOption(
        {
          value: totals[0]?.value ?? null,
          name: totals[0]?.name ?? "",
          min: viz.min,
          max: viz.max,
          target: viz.target,
          bands: viz.bands,
          format: fmt,
        },
        th,
      );
    case "bar_list":
      return cartesianOption(
        {
          kind: "bar",
          horizontal: true,
          categories: [...totals].sort((a, b) => b.value - a.value).map((x) => x.name),
          series: [
            {
              name: shown[0]?.label ?? "",
              values: [...totals].sort((a, b) => b.value - a.value).map((x) => x.value),
            },
          ],
          legend: false,
          format: fmt,
        },
        th,
      );
  }
  const budget = o.width ? pointsBudget(o.width, 1) : Number.POSITIVE_INFINITY;
  const cols = downsample(
    toColumns(shown.map((s) => ({ label: name(s), data: s.data }))),
    budget,
  ).cols;
  const opt = cartesianOption(
    {
      kind: lineKind(viz.type),
      categories: cols.xs.map((x) => f.bucket(x, r.interval, o.timeZone)),
      series: cols.labels.map((n, k) => ({ name: n, values: cols.ys[k] })),
      stacked: viz.type === "stacked" || !!viz.stacked,
      format: fmt,
    },
    th,
  );
  if (!r.compare?.length || r.formula?.length) return opt;
  // the previous period dashed, aligned by position (DESIGN.md "Charts")
  const prev = downsample(
    toColumns(
      r.compare.map((s) => ({ label: l("insights.previous", { label: name(s) }), data: s.data })),
    ),
    budget,
  ).cols;
  const series = opt.series as Option[];
  series.push(
    ...prev.labels.map((n, k) => ({
      name: n,
      type: "line",
      data: prev.ys[k].slice(0, cols.xs.length),
      showSymbol: false,
      lineStyle: { width: 1.5, type: [4, 4] },
      itemStyle: { color: th.colors[k % th.colors.length] },
    })),
  );
  return opt;
}

/** The largest `n - 1` values and "Other" for the rest (15 §4: ≤ 12 slices). */
function topSlices(items: { name: string; value: number }[], n: number, other: string) {
  const sorted = [...items].sort((a, b) => b.value - a.value);
  if (sorted.length <= n) return sorted;
  const rest = sorted.slice(n - 1).reduce((a, x) => a + x.value, 0);
  return [...sorted.slice(0, n - 1), { name: other, value: rest }];
}

function timeHeatmapOption(r: TimeHeatmapResult, th: ChartTheme, f: Formats, o: ChartOptions) {
  const seg = r.segments.find((s) => s.key === o.segment) ?? r.segments[0];
  const rowAt = new Map(r.rows.map((k, i) => [String(k), i]));
  const colAt = new Map(r.cols.map((k, i) => [String(k), i]));
  const cells: [number, number, number][] = [];
  for (const [row, col, v] of seg?.cells ?? []) {
    const ri = rowAt.get(String(row));
    const ci = colAt.get(String(col));
    if (ri !== undefined && ci !== undefined) cells.push([ci, ri, v]);
  }
  const totals = (list: [string | number, number][] | null | undefined, keys: unknown[]) => {
    if (!list) return undefined;
    const at = new Map(list.map(([k, v]) => [String(k), v]));
    return keys.map((k) => at.get(String(k)) ?? 0);
  };
  return heatmapOption(
    {
      rows: r.rows.map((k) => heatKeyLabel(r, "row", k, o.locale)),
      cols: r.cols.map((k) => heatKeyLabel(r, "col", k, o.locale)),
      cells,
      rowTotals: totals(seg?.row_totals, r.rows),
      colTotals: totals(seg?.col_totals, r.cols),
      scale: r.scale,
      format: f.compact,
    },
    th,
  );
}

/** The ECharts option of an insight result drawn as `viz`; null when there is nothing to draw (the `table` viz, a
 * correlation without rows). */
export function insightOption(
  r: InsightResult,
  viz: RenderViz | null | undefined,
  th: ChartTheme,
  o: ChartOptions = {},
): Option | null {
  const f = formats(o.locale);
  const l = o.label ?? english;
  const v = viz ?? {};
  if (v.type === "table") return null;
  switch (r.kind) {
    case "trends":
      return trendsOption(r, v, th, f, o);
    case "funnel": {
      if (r.time_to_convert)
        return cartesianOption(
          {
            kind: "bar",
            categories: r.time_to_convert.bins.map((b) => f.duration(b.from)),
            series: [
              { name: l("funnel.users"), values: r.time_to_convert.bins.map((b) => b.users) },
            ],
            format: f.compact,
          },
          th,
        );
      if (r.trends) {
        const cols = toColumns(
          r.trends.map((tr) => ({
            label: tr.breakdown ?? l("funnel.conversion"),
            data: tr.data.map((d) => ({ ts: d.ts, value: d.conversion_rate })),
          })),
        );
        return cartesianOption(
          {
            kind: "line",
            categories: cols.xs.map((x) => f.bucket(x, null, o.timeZone)),
            series: cols.labels.map((n, k) => ({ name: n, values: cols.ys[k] })),
            format: f.ratio,
          },
          th,
        );
      }
      const res = r.results ?? [];
      return cartesianOption(
        {
          kind: "bar",
          categories: (res[0]?.steps ?? []).map((s) => `${s.step + 1}. ${s.label}`),
          series: res.map((x) => ({
            name: x.breakdown ?? l("funnel.users"),
            values: x.steps.map((s) => s.count),
          })),
          format: f.compact,
        },
        th,
      );
    }
    case "retention": {
      const periods = Array.from({ length: r.periods + 1 }, (_, i) => i);
      const cells: [number, number, number][] = [];
      r.cohorts.forEach((co, y) => {
        for (const c of co.data) if (c.pct != null) cells.push([c.period, y, c.pct]);
      });
      return heatmapOption(
        {
          rows: r.cohorts.map((co) => f.bucket(co.ts, r.interval, o.timeZone)),
          cols: periods.map((p) => `${l("retention.period_col")} ${p}`),
          cells,
          scale: "linear",
          format: (n: number) => f.pct(n),
        },
        th,
      );
    }
    case "stickiness":
      return cartesianOption(
        {
          kind: "bar",
          categories: Array.from({ length: r.intervals }, (_, i) => String(i + 1)),
          series: r.series.map((s) => ({
            name: s.breakdown == null ? s.label : `${s.label} · ${s.breakdown}`,
            values: s.data.map((d) => d.users),
          })),
          format: f.compact,
        },
        th,
      );
    case "lifecycle": {
      const s = r.series[0];
      if (!s) return null;
      return cartesianOption(
        {
          kind: "bar",
          stacked: true,
          categories: s.data.map((d) => f.bucket(d.ts, r.interval, o.timeZone)),
          series: (["new", "returning", "resurrecting", "dormant"] as const).map((st) => ({
            name: l(`lifecycle.${st}`),
            values: s.data.map((d) => d[st]),
          })),
          format: f.compact,
        },
        th,
      );
    }
    case "paths":
      return r.edges.length ? sankeyOption(r, th) : null;
    case "funnel_correlation": {
      const rows = r.results.slice(0, 20);
      if (!rows.length) return null;
      return cartesianOption(
        {
          kind: "bar",
          horizontal: true,
          categories: rows.map((x) => x.event ?? `${x.scope}.${x.prop} = ${x.value}`),
          series: [{ name: l("correlation.odds"), values: rows.map((x) => x.odds_ratio) }],
          legend: false,
          format: f.number,
        },
        th,
      );
    }
    case "time_heatmap":
      return timeHeatmapOption(r, th, f, o);
    default:
      return null;
  }
}

/** The ECharts option of a SQL result drawn as `viz` (the SQL page's chart types, 15 §4); null when the viz does
 * not draw (a table, a viz naming missing columns, no rows). */
export function sqlOption(
  r: SqlResult,
  raw: Viz | null | undefined,
  th: ChartTheme,
  o: ChartOptions = {},
): Option | null {
  if (!vizReady(raw) || raw.type === "time_heatmap") return null;
  const viz = normalizeViz(raw);
  const f = formats(o.locale);
  const fmt = f.compact;
  const l = o.label ?? english;
  if (viz.type === "scatter") return scatterOption(scatterSpec(r, viz, fmt), th);
  const data = chartData(r, viz, l("chart.other"));
  if (!data.labels.length || !data.ys.length) return null;
  const legend = viz.legend ?? !(viz.type === "pie" || viz.type === "donut");
  const categories = data.time
    ? data.xs.map((x) => f.bucket(x, null, data.dateOnly ? "UTC" : o.timeZone))
    : data.labels;
  switch (viz.type) {
    case "number":
      return numberOption([{ name: viz.y?.[0] ?? "", value: headline(data).value }], th, fmt);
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
      return treemapOption(
        { nodes: treeNodes(data, !!viz.split), format: fmt, label: viz.y?.[0] ?? "" },
        th,
      );
    case "gauge":
      return gaugeOption(
        {
          value: headline(data).value,
          name: viz.y?.[0] ?? "",
          min: viz.min,
          max: viz.max,
          target: viz.target,
          bands: viz.bands,
          format: fmt,
        },
        th,
      );
    case "heatmap": {
      const cells: [number, number, number][] = [];
      data.ys.forEach((s, y) => {
        s.forEach((v, x) => {
          if (v != null) cells.push([x, y, v]);
        });
      });
      return heatmapOption({ rows: data.names, cols: categories, cells, format: fmt }, th);
    }
    case "bar_list":
      return cartesianOption(
        {
          kind: "bar",
          horizontal: true,
          categories,
          series: [{ name: data.names[0] ?? "", values: data.ys[0] ?? [] }],
          legend: false,
          format: fmt,
        },
        th,
      );
    default:
      return cartesianOption(
        {
          kind: lineKind(viz.type),
          categories,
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
}
