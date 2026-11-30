// <Sparkline> (08 §2.1): a tiny SVG trend line for lists and stat tiles; decorative next to its number, so it
// carries a text label rather than being a chart of its own. `fluid` stretches it to its container's width (KPI
// cards): the stroke and the end dot keep their size (non-scaling stroke), the area fades from 28% to 0.
import { useId } from "react";
import { colorAt, useChartColors } from "./palette";

export function Sparkline({
  values,
  label,
  width = 96,
  height = 24,
  color = 0,
  fill = false,
  fluid = false,
}: {
  values: (number | null)[];
  label: string;
  width?: number;
  height?: number;
  color?: number;
  /** a gradient area under the line (28% → 0) and a dot on the last point */
  fill?: boolean;
  fluid?: boolean;
}) {
  const colors = useChartColors();
  const id = useId();
  const v = values.map((x) => x ?? 0);
  if (v.length < 2) return null;
  const lo = Math.min(...v);
  const hi = Math.max(...v);
  const span = hi - lo || 1;
  const xy = v.map((y, i) => [
    (i / (v.length - 1)) * width,
    height - 3 - ((y - lo) / span) * (height - 6),
  ]);
  const pts = xy.map(([x, y]) => `${x},${y}`).join(" ");
  const c = colorAt(colors, color);
  const [ex, ey] = xy[xy.length - 1];
  return (
    <svg
      width={fluid ? "100%" : width}
      height={height}
      viewBox={`0 0 ${width} ${height}`}
      preserveAspectRatio={fluid ? "none" : undefined}
      role="img"
      aria-label={label}
      className="block shrink-0 overflow-visible"
    >
      {fill && (
        <>
          <defs>
            <linearGradient id={id} x1="0" x2="0" y1="0" y2="1">
              <stop offset="0" stopColor={c} stopOpacity={0.28} />
              <stop offset="1" stopColor={c} stopOpacity={0} />
            </linearGradient>
          </defs>
          <polygon points={`0,${height} ${pts} ${width},${height}`} fill={`url(#${id})`} />
        </>
      )}
      <polyline
        points={pts}
        fill="none"
        stroke={c}
        strokeWidth={1.5}
        strokeLinejoin="round"
        vectorEffect="non-scaling-stroke"
      />
      {fill && (
        // a zero-length round-capped line stays a circle (r 2.5) under the non-uniform `fluid` scale
        <line
          x1={ex}
          y1={ey}
          x2={ex}
          y2={ey}
          stroke={c}
          strokeWidth={5}
          strokeLinecap="round"
          vectorEffect="non-scaling-stroke"
        />
      )}
    </svg>
  );
}
