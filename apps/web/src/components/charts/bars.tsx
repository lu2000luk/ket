// <Bars>: hand-written SVG bars for categorical data (stickiness by active windows, the time-to-convert histogram,
// lifecycle with dormant below the axis). Grouped or stacked; negative values grow downward. The keyboard steps
// categories (arrow keys, Home/End) and a live caption reads the active one.
import { useState } from "react";
import { t } from "@/lib/i18n";
import { fmtCompact } from "./format";
import { colorAt, useChartColors } from "./palette";
import { PointMenu } from "./point-menu";
import { Legend } from "./time-series";

/** `s` cut to `max` characters (at least 3) with an ellipsis, so neighbouring axis labels do not overlap. */
export const clip = (s: string, max: number) => {
  const chars = [...s];
  const m = Math.max(3, max);
  return chars.length > m ? `${chars.slice(0, m - 1).join("")}…` : s;
};

export interface BarSeries {
  label: string;
  values: (number | null)[];
  /** a fixed color index (lifecycle states keep theirs) */
  color?: number;
}

export function Bars({
  categories,
  series,
  stacked = false,
  height = 240,
  label,
  describedBy,
  format = fmtCompact,
  onSelect,
}: {
  categories: string[];
  series: BarSeries[];
  stacked?: boolean;
  height?: number;
  label: string;
  describedBy?: string;
  format?: (n: number) => string;
  onSelect?: (category: number) => void;
}) {
  const colors = useChartColors();
  const [active, setActive] = useState<number | null>(null);
  const n = categories.length;
  const W = 1000;
  const top = 8;
  const bottom = 2;
  const plotH = height - top - bottom;

  // the value range the bars span (stacked: per category, positives and negatives summed separately)
  let hi = 0;
  let lo = 0;
  for (let c = 0; c < n; c++) {
    let pos = 0;
    let neg = 0;
    for (const s of series) {
      const v = s.values[c] ?? 0;
      if (stacked && v >= 0) pos += v;
      else if (stacked) neg += v;
      else {
        hi = Math.max(hi, v);
        lo = Math.min(lo, v);
      }
    }
    if (stacked) {
      hi = Math.max(hi, pos);
      lo = Math.min(lo, neg);
    }
  }
  const span = hi - lo || 1;
  const y = (v: number) => top + ((hi - v) / span) * plotH;
  const slot = W / Math.max(n, 1);
  // the rest keep their bar's tooltip and the live caption
  const labelEvery = Math.ceil(n / 7) || 1;
  const groupW = slot * 0.75;
  const barW = stacked ? groupW : groupW / Math.max(series.length, 1);

  const onKey = (e: React.KeyboardEvent) => {
    const cur = active ?? -1;
    const next: Record<string, number> = {
      ArrowRight: Math.min(n - 1, cur + 1),
      ArrowLeft: cur < 0 ? n - 1 : Math.max(0, cur - 1),
      Home: 0,
      End: n - 1,
    };
    if (e.key in next) {
      e.preventDefault();
      setActive(next[e.key]);
    } else if (e.key === "Enter" && active !== null) onSelect?.(active);
    else if (e.key === "Escape") setActive(null);
  };

  return (
    <div className="flex flex-col gap-2">
      <PointMenu
        point={(at) => {
          const r = at.target.closest("[role=application]")?.getBoundingClientRect();
          const c = at.keyboard || !r?.width ? active : Math.floor(((at.x - r.left) / r.width) * n);
          if (c === null || categories[c] === undefined) return null;
          return {
            title: categories[c],
            values: series.flatMap((s) => {
              const v = s.values[c];
              return v == null ? [] : [{ label: s.label, text: format(v) }];
            }),
            onSelect: onSelect && (() => onSelect(c)),
          };
        }}
        className="rounded-md text-muted-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring"
        role="application"
        aria-roledescription={t("chart.role")}
        aria-label={label}
        aria-describedby={describedBy}
        // a keyboard crosshair (08 §2.11): arrow keys step categories
        tabIndex={0}
        onKeyDown={onKey}
        onMouseMove={(e) => {
          const r = e.currentTarget.getBoundingClientRect();
          if (r.width > 0)
            setActive(Math.min(n - 1, Math.floor(((e.clientX - r.left) / r.width) * n)));
        }}
        onMouseLeave={() => setActive(null)}
        onClick={() => active !== null && onSelect?.(active)}
      >
        <svg
          viewBox={`0 0 ${W} ${height}`}
          className="h-auto w-full"
          preserveAspectRatio="none"
          aria-hidden
        >
          <line x1={0} x2={W} y1={y(0)} y2={y(0)} stroke="currentColor" strokeOpacity={0.3} />
          {categories.map((cat, c) => {
            let pos = 0;
            let neg = 0;
            const x0 = c * slot + (slot - groupW) / 2;
            return (
              // biome-ignore lint/suspicious/noArrayIndexKey: categories are positional
              <g key={c} opacity={active === null || active === c ? 1 : 0.45}>
                {series.map((s, k) => {
                  const v = s.values[c];
                  if (v == null || v === 0) return null;
                  let from: number;
                  let to: number;
                  if (stacked) {
                    from = v >= 0 ? pos : neg;
                    to = from + v;
                    if (v >= 0) pos = to;
                    else neg = to;
                  } else {
                    from = 0;
                    to = v;
                  }
                  const x = stacked ? x0 : x0 + k * barW;
                  return (
                    <rect
                      // biome-ignore lint/suspicious/noArrayIndexKey: series are positional
                      key={`${k}-${s.label}`}
                      x={x}
                      width={Math.max(barW - 2, 1)}
                      y={Math.min(y(from), y(to))}
                      height={Math.max(Math.abs(y(to) - y(from)), 1)}
                      fill={colorAt(colors, s.color ?? k)}
                    >
                      <title>{`${cat} · ${s.label}: ${format(v)}`}</title>
                    </rect>
                  );
                })}
              </g>
            );
          })}
        </svg>
        {/* category labels in HTML, not SVG text: the stretched viewBox would scale them off the type scale */}
        {n <= 7 ? (
          <div
            className="grid pt-1 text-center text-meta tabular-nums"
            style={{ gridTemplateColumns: `repeat(${n}, minmax(0, 1fr))` }}
          >
            {categories.map((cat, c) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: categories are positional
              <span key={c} className="truncate px-0.5" title={cat}>
                {cat}
              </span>
            ))}
          </div>
        ) : (
          // DESIGN.md "Charts": at most 7 x labels, each centred on its bar with the room of the skipped ones
          <div className="relative h-5 text-meta tabular-nums">
            {categories
              .map((cat, c) => ({ cat, c }))
              .filter(({ c }) => c % labelEvery === 0)
              .map(({ cat, c }) => (
                <span
                  key={`${c}:${cat}`}
                  className="-translate-x-1/2 absolute top-1 whitespace-nowrap"
                  style={{ left: `${((c + 0.5) / n) * 100}%` }}
                  title={cat}
                >
                  {cat}
                </span>
              ))}
          </div>
        )}
      </PointMenu>
      <p className="min-h-5 text-sm tabular-nums" aria-live="polite">
        {active !== null &&
          `${categories[active]}: ${series.map((s) => `${s.label} ${s.values[active] == null ? "–" : format(s.values[active] as number)}`).join(", ")}`}
      </p>
      {series.length > 1 && (
        <Legend
          labels={series.map((s) => s.label)}
          colors={series.map((s, k) => colorAt(colors, s.color ?? k))}
        />
      )}
    </div>
  );
}
