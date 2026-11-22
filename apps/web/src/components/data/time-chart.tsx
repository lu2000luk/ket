// A small time series (08 §2.2: uPlot, loaded lazily) with the numbers also in a visually hidden table, so the data
// reads without the canvas (screen readers, tests, a failed chart load).
import { useEffect, useRef } from "react";
import { formatNumber } from "@/lib/i18n";

export interface Point {
  /** epoch ms */
  x: number;
  y: number;
}

export function TimeChart({
  points,
  label,
  xLabel,
  yLabel,
  format = (ms) => new Date(ms).toLocaleDateString(),
  height = 160,
}: {
  points: Point[];
  label: string;
  xLabel: string;
  yLabel: string;
  format?: (ms: number) => string;
  height?: number;
}) {
  const el = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const node = el.current;
    // no 2D canvas (tests, locked-down browsers): the table below carries the data
    if (!node || points.length === 0 || !document.createElement("canvas").getContext("2d")) return;
    let chart: { destroy(): void } | undefined;
    let cancelled = false;
    void Promise.all([import("uplot"), import("uplot/dist/uPlot.min.css")])
      .then(([{ default: uPlot }]) => {
        if (cancelled) return;
        const color = getComputedStyle(node).getPropertyValue("--chart-1").trim() || "#ea580c";
        chart = new uPlot(
          {
            width: node.clientWidth || 600,
            height,
            legend: { show: false },
            series: [{}, { label: yLabel, stroke: color, width: 2 }],
          },
          [points.map((p) => p.x / 1000), points.map((p) => p.y)] as never,
          node,
        );
      })
      // the chart chunk failed to load: the table still carries the data
      .catch(() => undefined);
    return () => {
      cancelled = true;
      chart?.destroy();
    };
  }, [points, height, yLabel]);

  return (
    <figure className="flex flex-col gap-1">
      <div
        ref={el}
        role="img"
        aria-label={label}
        style={{ minHeight: points.length ? height : 0 }}
      />
      <table className="sr-only">
        <caption>{label}</caption>
        <thead>
          <tr>
            <th scope="col">{xLabel}</th>
            <th scope="col">{yLabel}</th>
          </tr>
        </thead>
        <tbody>
          {points.map((p) => (
            <tr key={p.x}>
              <td>{format(p.x)}</td>
              <td>{formatNumber(p.y)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </figure>
  );
}
