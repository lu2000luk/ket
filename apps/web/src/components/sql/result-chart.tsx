// A SQL result as a uPlot line or bar chart (08 §2.2: uPlot for series; colors from the --chart-* tokens).
// Lazy: only a result shown as a chart loads uPlot.
import { useEffect, useRef } from "react";
import uPlot from "uplot";
import "uplot/dist/uPlot.min.css";
import { chartData, type SqlResult, type Viz } from "@/lib/sql";

const color = (i: number) =>
  getComputedStyle(document.documentElement)
    .getPropertyValue(`--chart-${(i % 5) + 1}`)
    .trim() || "#888";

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
  useEffect(() => {
    const host = el.current as HTMLElement;
    const { xs, labels, ys } = chartData(result, viz);
    const time = xs.length > 0 && xs.some((x, i) => x !== i);
    const bars = viz.type === "bar" ? uPlot.paths.bars?.({ size: [0.6, 64] }) : undefined;
    const u = new uPlot(
      {
        width: host.clientWidth || 800,
        height: 300,
        scales: { x: { time } },
        axes: [
          time
            ? {}
            : { values: (_u: uPlot, splits: number[]) => splits.map((s) => labels[s] ?? "") },
          {},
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
  }, [result, viz]);
  return <div ref={el} role="img" aria-label={label} className="w-full" />;
}
