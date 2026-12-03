// <EChart>: one ECharts canvas for the option builders of options.ts, loaded only when such a chart renders (a lazy
// chunk with modular imports, beside the sankey's). Theme colours are resolved to rgb() first (ECharts' colour math
// does not parse oklch) and re-read when the theme changes; without canvas, or if the chunk fails, it shows `fallback`.
import { type ReactNode, useEffect, useRef, useState } from "react";
import { canvasSupported } from "./chart-frame";
import type { ChartTheme } from "./options";
import { useChartColors } from "./palette";

type Core = typeof import("echarts/core");
type Instance = ReturnType<Core["init"]>;

let loading: Promise<Core> | null = null;
function loadECharts(): Promise<Core> {
  loading ??= Promise.all([
    import("echarts/core"),
    import("echarts/charts"),
    import("echarts/components"),
    import("echarts/renderers"),
  ]).then(([core, charts, components, renderers]) => {
    core.use([
      charts.BarChart,
      charts.LineChart,
      charts.PieChart,
      charts.ScatterChart,
      charts.TreemapChart,
      charts.GaugeChart,
      components.GridComponent,
      components.TooltipComponent,
      components.LegendComponent,
      renderers.CanvasRenderer,
    ]);
    return core;
  });
  loading.catch(() => {
    loading = null;
  });
  return loading;
}

let probe: CanvasRenderingContext2D | null | undefined;
/** Any CSS colour (oklch, color-mix…) as rgb()/rgba(), read back from a 1px canvas; unchanged without canvas. */
export function toRgb(color: string): string {
  if (probe === undefined) {
    try {
      const c = document.createElement("canvas");
      c.width = 1;
      c.height = 1;
      probe = c.getContext("2d", { willReadFrequently: true });
    } catch {
      probe = null;
    }
  }
  if (!probe || !color) return color;
  probe.clearRect(0, 0, 1, 1);
  probe.fillStyle = "#000";
  probe.fillStyle = color;
  probe.fillRect(0, 0, 1, 1);
  const [r, g, b, a] = probe.getImageData(0, 0, 1, 1).data;
  return a === 255 ? `rgb(${r},${g},${b})` : `rgba(${r},${g},${b},${(a / 255).toFixed(3)})`;
}

function readTheme(host: HTMLElement, colors: string[]): ChartTheme {
  const root = getComputedStyle(document.documentElement);
  const v = (name: string, fallback: string) =>
    toRgb(root.getPropertyValue(name).trim() || fallback);
  const ink = toRgb(getComputedStyle(host).color || "#62626b");
  const rgb = /^rgba?\((\d+),(\d+),(\d+)/.exec(ink);
  return {
    colors: colors.map(toRgb),
    ink,
    grid: rgb ? `rgba(${rgb[1]},${rgb[2]},${rgb[3]},0.18)` : "rgba(98,98,107,0.18)",
    tip: {
      bg: v("--popover", "#fff"),
      fg: v("--popover-foreground", "#111"),
      border: v("--popover-border", "#ddd"),
    },
    tones: {
      good: v("--success", "#16a34a"),
      warn: v("--warning", "#d97706"),
      bad: v("--destructive", "#dc2626"),
    },
  };
}

export function EChart({
  option,
  label,
  describedBy,
  height = 300,
  fallback,
}: {
  /** the option for the resolved theme; a new function redraws the chart */
  option: (theme: ChartTheme) => Record<string, unknown>;
  label: string;
  describedBy?: string;
  height?: number;
  /** the values as a table, shown without canvas or when the chart chunk fails to load */
  fallback: () => ReactNode;
}) {
  const el = useRef<HTMLDivElement>(null);
  const [canvas] = useState(canvasSupported);
  const [failed, setFailed] = useState(false);
  const [chart, setChart] = useState<Instance | null>(null);
  const colors = useChartColors();

  useEffect(() => {
    const host = el.current;
    if (!host || !canvas) return;
    let disposed = false;
    let c: Instance | null = null;
    let ro: ResizeObserver | null = null;
    loadECharts()
      .then((core) => {
        if (disposed) return;
        c = core.init(host, undefined, { renderer: "canvas" });
        setChart(c);
        if (typeof ResizeObserver !== "undefined") {
          ro = new ResizeObserver(() => c?.resize());
          ro.observe(host);
        }
      })
      .catch(() => !disposed && setFailed(true));
    return () => {
      disposed = true;
      ro?.disconnect();
      c?.dispose();
      setChart(null);
    };
  }, [canvas]);

  useEffect(() => {
    const host = el.current;
    if (!chart || !host) return;
    chart.setOption(option(readTheme(host, colors)), { notMerge: true });
  }, [chart, option, colors]);

  if (!canvas || failed) return <>{fallback()}</>;
  return (
    <div
      ref={el}
      role="img"
      aria-label={label}
      aria-describedby={describedBy}
      style={{ height }}
      className="w-full min-w-0 text-muted-foreground"
    />
  );
}
