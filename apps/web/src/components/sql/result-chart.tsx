// A SQL result as a uPlot line or bar chart (08 §2.2: uPlot for series; colors from the CSS tokens, re-read on each
// theme change). Lazy: only a result shown as a chart loads uPlot.
import { useEffect, useRef, useState } from "react";
import uPlot from "uplot";
import "uplot/dist/uPlot.min.css";
import { chartData, type SqlResult, type Viz } from "@/lib/sql";

const token = (name: string, fallback: string) =>
  getComputedStyle(document.documentElement).getPropertyValue(name).trim() || fallback;
const color = (i: number) => token(`--chart-${(i % 5) + 1}`, "#888");

/** Bumps on every `class` change of <html> (the theme toggles `dark` there), so the chart redraws in new colors. */
function useThemeKey() {
  const [key, setKey] = useState(0);
  useEffect(() => {
    const o = new MutationObserver(() => setKey((k) => k + 1));
    o.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
    return () => o.disconnect();
  }, []);
  return key;
}

export default function ResultChart({
  result,
  viz,
  label,
}: {
  result: SqlResult;
  viz: Viz;
  label: string;
}) {
  const el = useRef<HTMLDivElement>(null);
  const theme = useThemeKey();
  // biome-ignore lint/correctness/useExhaustiveDependencies: `theme` only triggers a redraw with re-read tokens
  useEffect(() => {
    const host = el.current as HTMLElement;
    const { xs, labels, ys, time } = chartData(result, viz);
    const bars = viz.type === "bar" ? uPlot.paths.bars?.({ size: [0.6, 64] }) : undefined;
    const fg = token("--muted-foreground", "#666");
    const axis = {
      stroke: fg,
      grid: { stroke: token("--border", "rgba(128,128,128,.15)"), width: 1 },
      ticks: { stroke: token("--border", "rgba(128,128,128,.15)"), width: 1 },
    };
    const u = new uPlot(
      {
        width: host.clientWidth || 800,
        height: 300,
        scales: { x: { time } },
        axes: [
          time
            ? axis
            : {
                ...axis,
                values: (_u: uPlot, splits: number[]) => splits.map((s) => labels[s] ?? ""),
              },
          axis,
        ],
        series: [
          {},
          ...(viz.y ?? []).map((name, i) => ({
            label: name,
            stroke: color(i),
            fill: bars ? color(i) : undefined,
            paths: bars,
          })),
        ],
      },
      [xs, ...ys] as uPlot.AlignedData,
      host,
    );
    const ro = new ResizeObserver(() => u.setSize({ width: host.clientWidth, height: 300 }));
    ro.observe(host);
    return () => {
      ro.disconnect();
      u.destroy();
    };
  }, [result, viz, theme]);
  return <div ref={el} role="img" aria-label={label} className="w-full" />;
}
