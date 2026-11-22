// Calls per hour of an API key (keys.usage `summary.series`), drawn with uPlot (08 §2.2: time series), loaded lazily
// so the chart library stays out of the route chunk. The numbers are also in the tables beside it (a11y).
import { useEffect, useRef } from "react";
import "uplot/dist/uPlot.min.css";
import { t } from "@/lib/i18n";
import type { UsageCount } from "@/lib/keys";

type Point = UsageCount & { hour: string };

const cssVar = (name: string, fallback: string) =>
  getComputedStyle(document.documentElement).getPropertyValue(name).trim() || fallback;

export function UsageChart({ series }: { series: Point[] }) {
  const el = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const node = el.current;
    // no 2D canvas (tests, very old browsers): the tables carry the same numbers
    if (!node || series.length === 0 || !document.createElement("canvas").getContext("2d")) return;
    let chart: { destroy(): void } | undefined;
    let cancelled = false;
    const xs = series.map((p) => Date.parse(p.hour) / 1000);
    const data = [xs, series.map((p) => p.calls), series.map((p) => p.errors)];
    import("uplot")
      .then(({ default: UPlot }) => {
        if (cancelled) return;
        chart = new UPlot(
          {
            width: Math.max(node.clientWidth, 320),
            height: 180,
            legend: { show: true },
            series: [
              {},
              { label: t("keys.calls"), stroke: cssVar("--chart-1", "#2563eb"), width: 2 },
              { label: t("keys.errors"), stroke: cssVar("--chart-2", "#dc2626"), width: 2 },
            ],
          },
          data as [number[], number[], number[]],
          node,
        );
      })
      .catch(() => {});
    return () => {
      cancelled = true;
      chart?.destroy();
    };
  }, [series]);

  return (
    <div
      ref={el}
      role="img"
      aria-label={t("keys.chart_label", { n: series.length })}
      className="min-h-[180px] w-full"
    />
  );
}
