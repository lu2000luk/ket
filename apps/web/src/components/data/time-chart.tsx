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
  utc = false,
  format,
  height = 160,
}: {
  points: Point[];
  label: string;
  xLabel: string;
  yLabel: string;
  /** date-only buckets (UTC midnight): label them in UTC, else west of UTC shows the previous day */
  utc?: boolean;
  format?: (ms: number) => string;
  height?: number;
}) {
  const el = useRef<HTMLDivElement>(null);
  const fmt =
    format ??
    ((ms: number) => new Date(ms).toLocaleDateString(undefined, utc ? { timeZone: "UTC" } : {}));
  // callers pass a fresh array each render: rebuild the chart only when the data changes
  const key = JSON.stringify(points);
  const latest = useRef(points);
  latest.current = points;

  // biome-ignore lint/correctness/useExhaustiveDependencies: `key` stands for `points` (content, not identity)
  useEffect(() => {
    const node = el.current;
    const pts = latest.current;
    // no 2D canvas (tests, locked-down browsers): the table below carries the data
    if (!node || pts.length === 0 || !document.createElement("canvas").getContext("2d")) return;
    let chart: { destroy(): void; setSize(s: { width: number; height: number }): void } | undefined;
    let ro: ResizeObserver | undefined;
    let cancelled = false;
    void Promise.all([import("uplot"), import("uplot/dist/uPlot.min.css")])
      .then(([{ default: uPlot }]) => {
        if (cancelled) return;
        const css = getComputedStyle(node);
        const color = css.getPropertyValue("--chart-1").trim() || "#ea580c";
        // resolved theme colors (the node carries text-muted-foreground / border-border): uPlot defaults to black
        const axis = {
          stroke: css.color,
          grid: { stroke: css.borderTopColor, width: 1 },
          ticks: { stroke: css.borderTopColor, width: 1 },
        };
        chart = new uPlot(
          {
            width: node.clientWidth || 300,
            height,
            legend: { show: false },
            axes: [axis, axis],
            ...(utc ? { tzDate: (ts: number) => uPlot.tzDate(new Date(ts * 1e3), "Etc/UTC") } : {}),
            series: [{}, { label: yLabel, stroke: color, width: 2 }],
          },
          [pts.map((p) => p.x / 1000), pts.map((p) => p.y)] as never,
          node,
        );
        if (typeof ResizeObserver !== "undefined") {
          ro = new ResizeObserver(() => chart?.setSize({ width: node.clientWidth, height }));
          ro.observe(node);
        }
      })
      // the chart chunk failed to load: the table still carries the data
      .catch(() => undefined);
    return () => {
      cancelled = true;
      ro?.disconnect();
      chart?.destroy();
    };
  }, [key, height, yLabel, utc]);

  return (
    <figure className="flex flex-col gap-1">
      <div
        ref={el}
        className="w-full min-w-0 overflow-hidden border-border text-muted-foreground"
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
              <td>{fmt(p.x)}</td>
              <td>{formatNumber(p.y)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </figure>
  );
}
