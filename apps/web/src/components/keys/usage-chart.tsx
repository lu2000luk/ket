// Calls per hour of an API key (keys.usage `summary.series`), drawn with uPlot (08 §2.2: time series), loaded lazily
// so the chart library stays out of the route chunk. The numbers are also in the tables beside it (a11y).
import { useEffect, useRef, useState } from "react";
import "uplot/dist/uPlot.min.css";
import { t } from "@/lib/i18n";
import type { UsageCount } from "@/lib/keys";

type Point = UsageCount & { hour: string };

const HOUR = 3_600_000;

/** The series with every silent hour between the first and last call as zero (the server leaves them out). */
export function fillHours(series: Point[]): Point[] {
  if (series.length === 0) return [];
  const by = new Map(series.map((p) => [Date.parse(p.hour), p]));
  const times = [...by.keys()].sort((a, b) => a - b);
  const out: Point[] = [];
  // shortcut: capped at 90 days of hours (the longest usage window); a wider series is drawn unfilled
  if ((times[times.length - 1] - times[0]) / HOUR > 24 * 90) return series;
  for (let at = times[0]; at <= times[times.length - 1]; at += HOUR)
    out.push(by.get(at) ?? { hour: new Date(at).toISOString(), calls: 0, errors: 0 });
  return out;
}

const cssVar = (name: string, fallback: string) =>
  getComputedStyle(document.documentElement).getPropertyValue(name).trim() || fallback;

/** Bumps on every theme switch (the `dark` class on <html>), so colors are read once per theme (08 §2.2). */
function useThemeVersion() {
  const [v, setV] = useState(0);
  useEffect(() => {
    const o = new MutationObserver(() => setV((x) => x + 1));
    o.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
    return () => o.disconnect();
  }, []);
  return v;
}

export function UsageChart({ series }: { series: Point[] }) {
  const el = useRef<HTMLDivElement>(null);
  const theme = useThemeVersion();

  useEffect(() => {
    void theme;
    const node = el.current;
    // no 2D canvas (tests, very old browsers): the tables carry the same numbers
    if (!node || series.length === 0 || !document.createElement("canvas").getContext("2d")) return;
    let chart: { destroy(): void; setSize(s: { width: number; height: number }): void } | undefined;
    let cancelled = false;
    const filled = fillHours(series);
    const xs = filled.map((p) => Date.parse(p.hour) / 1000);
    const data = [xs, filled.map((p) => p.calls), filled.map((p) => p.errors)];
    const text = cssVar("--muted-foreground", "#737373");
    const grid = cssVar("--border", "rgba(128,128,128,0.2)");
    const axis = {
      stroke: text,
      grid: { stroke: grid, width: 1 },
      ticks: { stroke: grid, width: 1 },
    };
    const resize = new ResizeObserver(() =>
      chart?.setSize({ width: Math.max(node.clientWidth, 200), height: 180 }),
    );
    import("uplot")
      .then(({ default: UPlot }) => {
        if (cancelled) return;
        chart = new UPlot(
          {
            width: Math.max(node.clientWidth, 200),
            height: 180,
            legend: { show: true },
            axes: [axis, axis],
            series: [
              {},
              { label: t("keys.calls"), stroke: cssVar("--chart-1", "#ea580c"), width: 2 },
              { label: t("keys.errors"), stroke: cssVar("--destructive", "#ef4444"), width: 2 },
            ],
          },
          data as [number[], number[], number[]],
          node,
        );
        resize.observe(node);
      })
      .catch(() => {});
    return () => {
      cancelled = true;
      resize.disconnect();
      chart?.destroy();
    };
  }, [series, theme]);

  return (
    <div
      ref={el}
      role="img"
      aria-label={t("keys.chart_label", { n: series.length })}
      className="min-h-[180px] w-full min-w-0 overflow-hidden"
    />
  );
}
