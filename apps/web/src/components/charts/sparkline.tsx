// <Sparkline> (08 §2.1): a tiny SVG trend line for lists and stat tiles; decorative next to its number, so it
// carries a text label rather than being a chart of its own.
import { colorAt, useChartColors } from "./palette";

export function Sparkline({
  values,
  label,
  width = 96,
  height = 24,
  color = 0,
}: {
  values: (number | null)[];
  label: string;
  width?: number;
  height?: number;
  color?: number;
}) {
  const colors = useChartColors();
  const v = values.map((x) => x ?? 0);
  if (v.length < 2) return null;
  const lo = Math.min(...v);
  const hi = Math.max(...v);
  const span = hi - lo || 1;
  const pts = v
    .map(
      (y, i) => `${(i / (v.length - 1)) * width},${height - 1 - ((y - lo) / span) * (height - 2)}`,
    )
    .join(" ");
  return (
    <svg
      width={width}
      height={height}
      viewBox={`0 0 ${width} ${height}`}
      role="img"
      aria-label={label}
    >
      <polyline points={pts} fill="none" stroke={colorAt(colors, color)} strokeWidth={1.5} />
    </svg>
  );
}
