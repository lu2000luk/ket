// The render pipeline (15 §6.3) without the workerd wrapper, so Node tests run it: a result (insight or SQL) and a
// viz → the shaped table (`@ket/chart-render`) and the chart as SVG (ECharts server-side rendering, no DOM).
// shortcut: PNG (@resvg/resvg-wasm) and PDF (pdf-lib + fontkit) are not in the lockfile yet; they plug in after
// `svg` once the dependencies are added (plan 15 §6.3 as built).
import {
  chartTheme,
  DEFAULT_DARK,
  DEFAULT_LIGHT,
  english,
  type InsightResult,
  insightOption,
  type RenderViz,
  type SqlResult,
  sqlOption,
  sqlTable,
  type Table,
  type Triple,
  table,
} from "@ket/chart-render";
import {
  BarChart,
  GaugeChart,
  HeatmapChart,
  LineChart,
  PieChart,
  SankeyChart,
  ScatterChart,
  TreemapChart,
} from "echarts/charts";
import {
  GraphicComponent,
  GridComponent,
  LegendComponent,
  TooltipComponent,
  VisualMapComponent,
} from "echarts/components";
import * as echarts from "echarts/core";
import { LegacyGridContainLabel } from "echarts/features";
import { SVGRenderer } from "echarts/renderers";

echarts.use([
  BarChart,
  GaugeChart,
  HeatmapChart,
  LineChart,
  PieChart,
  SankeyChart,
  ScatterChart,
  TreemapChart,
  GraphicComponent,
  GridComponent,
  LegendComponent,
  // the builders' tooltips are inert in SVG; registered so the options need no server variant
  TooltipComponent,
  VisualMapComponent,
  // the builders size grids with `containLabel` (the ECharts 5 layout the dashboard was designed with)
  LegacyGridContainLabel,
  SVGRenderer,
]);

export interface RenderInput {
  /** "insight" (an InsightResult) or "sql" (columns + rows) */
  source: "insight" | "sql";
  result: InsightResult | SqlResult;
  viz?: RenderViz | null;
  /** what to return; default both */
  want?: ("table" | "svg")[];
  theme?: "light" | "dark" | Triple;
  /** px at scale 1 (15 §6.1 default 960 × 540, ≤ 4096) */
  width?: number;
  height?: number;
  locale?: string;
  timezone?: string;
  /** time heatmaps: the segment drawn */
  segment?: string;
}

export interface RenderOutput {
  table?: Table;
  /** null when the viz draws nothing (a table viz, no rows) */
  svg?: string | null;
}

const MAX_PX = 4096;
const px = (v: unknown, d: number) =>
  typeof v === "number" && Number.isFinite(v) ? Math.min(MAX_PX, Math.max(16, Math.round(v))) : d;

function triple(t: RenderInput["theme"]): Triple {
  if (t === "dark") return DEFAULT_DARK;
  if (t && typeof t === "object") return t;
  return DEFAULT_LIGHT;
}

/** Validates the input (Ket builds it, but the worker trusts nothing) and renders what `want` asks for. */
export function render(input: RenderInput): RenderOutput {
  if (!input || (input.source !== "insight" && input.source !== "sql"))
    throw new TypeError("source must be insight or sql");
  if (!input.result || typeof input.result !== "object") throw new TypeError("result is required");
  const want = input.want ?? ["table", "svg"];
  const out: RenderOutput = {};
  const sql = input.source === "sql";
  if (want.includes("table"))
    out.table = sql
      ? sqlTable(input.result as SqlResult, input.viz as never, english("chart.other"))
      : table(input.result as InsightResult, { locale: input.locale ?? "en-US" });
  if (want.includes("svg")) {
    const width = px(input.width, 960);
    const height = px(input.height, 540);
    const th = chartTheme(triple(input.theme));
    const o = {
      locale: input.locale ?? "en-US",
      timeZone: input.timezone,
      segment: input.segment,
      width,
    };
    const option = sql
      ? sqlOption(input.result as SqlResult, input.viz as never, th, o)
      : insightOption(input.result as InsightResult, input.viz, th, o);
    out.svg = option ? svg({ ...option, backgroundColor: th.background }, width, height) : null;
  }
  return out;
}

function svg(option: Record<string, unknown>, width: number, height: number): string {
  const chart = echarts.init(null, null, { renderer: "svg", ssr: true, width, height });
  try {
    chart.setOption(option);
    return chart.renderToSVGString();
  } finally {
    chart.dispose();
  }
}
