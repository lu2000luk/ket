// <Sankey> (08 §2.1, U5): paths drawn by ECharts' sankey, imported only when a paths insight renders (a lazy chunk
// with modular imports). Nodes are keyed by level so the graph is acyclic; without canvas it shows the edge table.
import { useEffect, useRef, useState } from "react";
import type { PathNode, PathsResult } from "@/lib/insights/types";
import { canvasSupported, DataTable } from "./chart-frame";
import { fmtNumber } from "./format";
import { sankeyOption } from "./options";
import { useChartColors } from "./palette";

export const nodeName = (n: PathNode) => n.name;

export function edgeRows(r: PathsResult) {
  return r.edges.map((e) => [e.level, nodeName(e.source), nodeName(e.target), fmtNumber(e.count)]);
}

export function Sankey({
  result,
  label,
  describedBy,
  height = 420,
  columns,
}: {
  result: PathsResult;
  label: string;
  describedBy?: string;
  height?: number;
  columns: string[];
}) {
  const el = useRef<HTMLDivElement>(null);
  const [canvas] = useState(canvasSupported);
  const [failed, setFailed] = useState(false);
  const colors = useChartColors();

  useEffect(() => {
    const host = el.current;
    if (!host || !canvas) return;
    let disposed = false;
    let chart: { dispose(): void; resize(): void } | null = null;
    let ro: ResizeObserver | null = null;
    void Promise.all([
      import("echarts/core"),
      import("echarts/charts"),
      import("echarts/components"),
      import("echarts/renderers"),
    ])
      .then(([core, charts, components, renderers]) => {
        if (disposed) return;
        core.use([charts.SankeyChart, components.TooltipComponent, renderers.CanvasRenderer]);
        const c = core.init(host, undefined, { renderer: "canvas" });
        // the theme's ink from the host (canvas cannot read CSS variables); the builder is shared with the server
        const ink = getComputedStyle(host).color || "#62626b";
        c.setOption(
          sankeyOption(result, {
            colors,
            ink,
            grid: ink,
            tip: { bg: "#fff", fg: "#111", border: "#ddd" },
          }),
        );
        chart = c;
        if (typeof ResizeObserver !== "undefined") {
          ro = new ResizeObserver(() => c.resize());
          ro.observe(host);
        }
      })
      .catch(() => !disposed && setFailed(true)); // chunk load failed: show the edge table instead
    return () => {
      disposed = true;
      ro?.disconnect();
      chart?.dispose();
    };
  }, [result, colors, canvas]);

  if (!canvas || failed)
    return <DataTable caption={label} columns={columns} rows={edgeRows(result)} />;
  return (
    <div
      ref={el}
      role="img"
      aria-label={label}
      aria-describedby={describedBy}
      style={{ height }}
      className="w-full"
    />
  );
}
