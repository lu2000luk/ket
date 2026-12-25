// <TimeSeries> (08 §2.1, §2.2): uPlot on canvas for line, area, bar and stacked charts, with our own React legend
// and tooltip, drag-to-zoom (double-click resets), a keyboard crosshair (arrow keys step buckets, Home/End, Enter
// selects) and a compare overlay (dashed, aligned by bucket index). Data is downsampled to the width budget first.
import { useEffect, useMemo, useRef, useState } from "react";
import uPlot from "uplot";
import "uplot/dist/uPlot.min.css";
import { useAnnotationLayer } from "@/components/annotations/lane";
import type { PlotGeometry } from "@/lib/annotations";
import { locale, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { canvasSupported, DataTable } from "./chart-frame";
import { type Columns, downsample, pointsBudget, stack } from "./data";
import { fmtBucket, fmtCompact, safeTimeZone } from "./format";
import { colorAt, useChartColors } from "./palette";
import { PointMenu } from "./point-menu";

export type TimeSeriesMode = "line" | "area" | "bar" | "stacked";

export interface TimeSeriesProps {
  cols: Columns;
  /** an earlier period, overlaid by bucket index (insight `compare`) */
  compare?: Columns | null;
  mode?: TimeSeriesMode;
  height?: number;
  /** accessible name of the chart */
  label: string;
  describedBy?: string;
  format?: (n: number) => string;
  /** x values are epoch seconds (default) or plain numbers */
  time?: boolean;
  interval?: string | null;
  timeZone?: string;
  /** Enter on the crosshair or a click on the plot: the bucket's x value */
  onSelect?: (x: number) => void;
  /** a fixed y axis (e.g. 0 and 100 for a percentage score), so small moves are not blown up */
  yMin?: number;
  yMax?: number;
  /** a log10 y axis (values ≤ 0 leave gaps) */
  log?: boolean;
  /** default true: the series legend above the plot */
  legend?: boolean;
  /** a dashed horizontal reference line (an alert rule's threshold); the y axis always includes it */
  threshold?: number;
  /** CSS variables coloring the series in order (e.g. severities) in place of the chart palette */
  colorTokens?: readonly string[];
}

// x tick steps (days) never finer than the bucket: a wide daily chart must not tick at 12am/12pm
const DAY_S = 86_400;
const DAY_STEPS = [1, 2, 3, 4, 5, 7, 10, 14, 15, 30, 60, 91, 182, 365, 730, 1825];
const MIN_DAYS: Record<string, number> = { day: 1, week: 7, month: 30, quarter: 91, year: 365 };
const xIncrs = (interval?: string | null) => {
  const min = interval ? MIN_DAYS[interval] : undefined;
  return min ? DAY_STEPS.filter((d) => d >= min).map((d) => d * DAY_S) : undefined;
};
/** One-row x tick labels (DESIGN.md "Charts"): minutes under a day, hours within two days, days within a year,
 * else months. */
export function axisDateFormat(spanSeconds: number): Intl.DateTimeFormatOptions {
  if (spanSeconds < 86_400) return { hour: "numeric", minute: "2-digit" };
  if (spanSeconds <= 2 * 86_400) return { hour: "numeric" };
  if (spanSeconds <= 400 * 86_400) return { month: "short", day: "numeric" };
  return { month: "short", year: "numeric" };
}

const withAlpha = (c: string, a: number) =>
  `color-mix(in srgb, ${c} ${Math.round(a * 100)}%, transparent)`;

/** The columns drawn: current series, then the compare series realigned onto the current xs by index. */
export function overlay(cols: Columns, compare?: Columns | null): Columns {
  if (!compare?.ys.length) return cols;
  return {
    xs: cols.xs,
    ys: [...cols.ys, ...compare.ys.map((ys) => cols.xs.map((_, i) => ys[i] ?? null))],
    labels: [...cols.labels, ...compare.labels],
  };
}

export function TimeSeries({
  cols,
  compare,
  mode = "line",
  height = 280,
  label,
  describedBy,
  format = fmtCompact,
  time = true,
  interval,
  timeZone: tzIn,
  onSelect,
  yMin,
  yMax,
  log = false,
  legend = true,
  threshold,
  colorTokens,
}: TimeSeriesProps) {
  const timeZone = safeTimeZone(tzIn);
  const box = useRef<HTMLDivElement>(null);
  const plot = useRef<uPlot | null>(null);
  const [width, setWidth] = useState(800);
  const [hidden, setHidden] = useState<Set<number>>(() => new Set());
  const [idx, setIdx] = useState<number | null>(null);
  const [canvas] = useState(canvasSupported);
  // a drag-zoom ends in a click on the plot: only a press that did not move selects a bucket
  const downX = useRef<number | null>(null);
  // read through a ref: callers pass new closures each render, which must not rebuild the chart
  const fmtRef = useRef(format);
  fmtRef.current = format;
  const colors = useChartColors(colorTokens);
  const nCurrent = cols.ys.length;
  // where the plot was drawn: the annotation layer hangs from it
  const [geometry, setGeometry] = useState<PlotGeometry | null>(null);

  useEffect(() => {
    const el = box.current;
    if (!el || typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(([e]) =>
      setWidth(Math.max(200, Math.floor(e.contentRect.width))),
    );
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  const { shown, sampled } = useMemo(() => {
    const all = overlay(cols, compare);
    const d = downsample(all, pointsBudget(width));
    return { shown: d.cols, sampled: d.sampled };
  }, [cols, compare, width]);

  const layer = useAnnotationLayer({
    enabled: time && canvas,
    height,
    geometry,
    xs: shown.xs,
    crosshair: idx === null ? null : (shown.xs[idx] ?? null),
    label,
    timeZone,
  });
  const plotHeight = height - layer.reserved;

  const fmtX = (x: number) => (time ? fmtBucket(x, interval, timeZone) : String(x));

  useEffect(() => {
    const el = box.current;
    if (!el || !canvas) return;
    const stacked = mode === "stacked";
    const visible = shown.ys.map((_, k) => !hidden.has(k));
    // stacked: cumulative sums of the visible current-period series; compare series are not stacked
    const cur = shown.ys.slice(0, nCurrent).map((ys, k) => (visible[k] ? ys : ys.map(() => 0)));
    const ys = stacked ? [...stack(cur), ...shown.ys.slice(nCurrent)] : shown.ys;
    // bars at most 46 wide; lines and areas use a monotone spline (no overshoot below the data)
    const bars =
      mode === "bar" ? uPlot.paths.bars?.({ size: [0.7, 46], radius: [0.08, 0] }) : undefined;
    const curve = mode === "bar" ? undefined : uPlot.paths.spline?.();
    const axisFont = '11px "Inter Variable", ui-sans-serif, system-ui, sans-serif';
    // an area fades from 30% at the top of the plot to 0 at the baseline
    const fade = (c: string) => (u: uPlot) => {
      const g = u.ctx.createLinearGradient(0, u.bbox.top, 0, u.bbox.top + u.bbox.height);
      g.addColorStop(0, withAlpha(c, 0.3));
      g.addColorStop(1, withAlpha(c, 0));
      return g;
    };
    // canvas cannot resolve `currentColor`: the axis ink is the muted text color of the theme in use
    const ink = getComputedStyle(el).color || "#62626b";
    const opts: uPlot.Options = {
      width,
      height: plotHeight,
      legend: { show: false },
      cursor: { drag: { x: true, y: false }, points: { size: 6 } },
      // filled shapes (area, stacked, bars) read as amounts: their y axis starts at zero; lines may fit the data
      scales: {
        x: { time },
        ...(log
          ? { y: { distr: 3, log: 10 } }
          : yMin != null && yMax != null
            ? { y: { range: (): uPlot.Range.MinMax => [yMin, yMax] } }
            : mode === "line"
              ? threshold == null
                ? {}
                : {
                    y: {
                      range: (_u: uPlot, min: number, max: number): uPlot.Range.MinMax => {
                        const lo = Math.min(min, threshold);
                        const hi = Math.max(max, threshold);
                        const pad = (hi - lo) * 0.1 || Math.abs(hi) * 0.1 || 1;
                        return [lo - pad, hi + pad];
                      },
                    },
                  }
              : {
                  y: {
                    range: (_u: uPlot, min: number, max: number): uPlot.Range.MinMax => {
                      const lo = Math.min(0, min, threshold ?? 0);
                      const top = Math.max(max, threshold ?? max);
                      const hi = top > lo ? top : lo + 1;
                      return [lo, hi + (hi - lo) * 0.05];
                    },
                  },
                }),
      },
      ...(time && timeZone
        ? { tzDate: (ts: number) => uPlot.tzDate(new Date(ts * 1000), timeZone) }
        : {}),
      axes: [
        // horizontal gridlines only (DESIGN.md "Charts"); at most 7 x labels on one row, 3-5 y ticks
        {
          stroke: ink,
          font: axisFont,
          grid: { show: false },
          ticks: { show: false },
          // one 11px label row: uPlot's default 50px left a blank band under every chart
          size: 28,
          space: (_u, _i, _min, _max, dim) => Math.max(56, dim / 7),
          ...(time && xIncrs(interval) ? { incrs: xIncrs(interval) } : {}),
          ...(time
            ? {
                values: (u: uPlot, splits: number[]) => {
                  const span = (u.scales.x.max ?? 0) - (u.scales.x.min ?? 0);
                  const f = new Intl.DateTimeFormat(locale, { ...axisDateFormat(span), timeZone });
                  return splits.map((v) => f.format(new Date(v * 1000)));
                },
              }
            : {}),
        },
        {
          stroke: ink,
          font: axisFont,
          // dashed 1px gridlines at ~7% ink
          grid: { stroke: withAlpha(ink, 0.18), width: 1, dash: [3, 3] },
          ticks: { show: false },
          space: (_u, _i, _min, _max, dim) => Math.max(32, dim / 4),
          values: (_u, vals) => vals.map((v) => fmtRef.current(v)),
          // at least 56px, wider when a tick label (e.g. "176.6 KB/s") would be clipped at the left edge
          size: (u, values, i) => {
            const longest = (values ?? []).reduce((a, v) => (v.length > a.length ? v : a), "");
            if (!longest || !u.ctx) return 56;
            // at runtime uPlot keeps the axis font as [css font scaled by pxRatio, size]
            const font = (u.axes[i] as { font?: unknown }).font;
            if (Array.isArray(font)) u.ctx.font = String(font[0]);
            const w = u.ctx.measureText(longest).width / (window.devicePixelRatio || 1);
            return Math.max(56, Math.ceil(w + 13));
          },
        },
      ],
      series: [
        {},
        ...shown.labels.map((l, k) => {
          const isCompare = k >= nCurrent;
          const c = colorAt(colors, isCompare ? k - nCurrent : k);
          return {
            label: l,
            show: visible[k],
            stroke: c,
            width: isCompare ? 1.5 : 2,
            spanGaps: false,
            dash: isCompare ? [4, 4] : undefined,
            fill:
              !isCompare && stacked
                ? withAlpha(c, 0.8)
                : !isCompare && mode === "area"
                  ? fade(c)
                  : mode === "bar" && !isCompare
                    ? withAlpha(c, 0.8)
                    : undefined,
            paths: isCompare ? curve : (bars ?? curve),
            points: { show: false },
          } satisfies uPlot.Series;
        }),
      ],
      hooks: {
        setCursor: [(u) => setIdx(u.cursor.idx ?? null)],
        draw: [
          (u: uPlot) => setGeometry((g) => geometryOf(u, g)),
          ...(threshold == null || log
            ? []
            : [
                (u: uPlot) => {
                  const y = u.valToPos(threshold, "y", true);
                  const { ctx, bbox } = u;
                  ctx.save();
                  ctx.strokeStyle = ink;
                  ctx.lineWidth = globalThis.devicePixelRatio || 1;
                  ctx.setLineDash([4, 4]);
                  ctx.beginPath();
                  ctx.moveTo(bbox.left, y);
                  ctx.lineTo(bbox.left + bbox.width, y);
                  ctx.stroke();
                  ctx.restore();
                },
              ]),
        ],
      },
    };
    // stacked areas draw last-first so each band sits on the one below
    if (stacked) opts.series = [opts.series[0], ...opts.series.slice(1).reverse()];
    const data = [shown.xs, ...(stacked ? [...ys].reverse() : ys)] as uPlot.AlignedData;
    const u = new uPlot(opts, data, el);
    plot.current = u;
    return () => {
      u.destroy();
      plot.current = null;
    };
  }, [
    shown,
    hidden,
    mode,
    width,
    plotHeight,
    colors,
    nCurrent,
    canvas,
    time,
    timeZone,
    yMin,
    yMax,
    interval,
    log,
    threshold,
  ]);

  if (!canvas)
    return (
      <DataTable
        caption={label}
        columns={["", ...cols.labels]}
        rows={cols.xs.map((x, i) => [
          fmtX(x),
          ...cols.ys.map((ys) => (ys[i] == null ? null : format(ys[i] as number))),
        ])}
      />
    );

  const move = (to: number) => {
    const u = plot.current;
    if (!u || !shown.xs.length) return;
    const i = Math.max(0, Math.min(shown.xs.length - 1, to));
    const y = shown.ys.find((_, k) => !hidden.has(k))?.[i] ?? 0;
    u.setCursor({ left: u.valToPos(shown.xs[i], "x"), top: u.valToPos(y, "y") });
    setIdx(i);
  };

  const onKey = (e: React.KeyboardEvent) => {
    const cur = idx ?? -1;
    const steps: Record<string, number> = {
      ArrowRight: cur + 1,
      ArrowLeft: cur < 0 ? shown.xs.length - 1 : cur - 1,
      Home: 0,
      End: shown.xs.length - 1,
    };
    if (e.key in steps) {
      e.preventDefault();
      move(steps[e.key]);
    } else if (e.key === "Enter" && idx !== null && onSelect) {
      e.preventDefault();
      onSelect(shown.xs[idx]);
    } else if (e.key === "Escape") setIdx(null);
  };

  const tipLeft = idx !== null && plot.current ? plot.current.valToPos(shown.xs[idx], "x") : 0;

  return (
    <div className="flex flex-col gap-2" {...layer.frame}>
      {legend && (
        <Legend
          labels={shown.labels}
          colors={colors}
          nCurrent={nCurrent}
          hidden={hidden}
          onToggle={(k) =>
            setHidden((h) => {
              const n = new Set(h);
              n.has(k) ? n.delete(k) : n.add(k);
              return n;
            })
          }
        />
      )}
      <PointMenu
        extra={(at) => {
          const over = plot.current?.over;
          if (at.keyboard || !over) return layer.actions(idx === null ? null : shown.xs[idx]);
          return layer.actions(
            plot.current?.posToVal(at.x - over.getBoundingClientRect().left, "x") ?? null,
          );
        }}
        point={(at) => {
          const u = plot.current;
          const i = at.keyboard ? idx : u?.posToIdx(at.x - u.over.getBoundingClientRect().left);
          if (i == null || shown.xs[i] === undefined) return null;
          return {
            title: fmtX(shown.xs[i]),
            values: shown.labels.flatMap((label, k) => {
              const v = shown.ys[k][i];
              return hidden.has(k) || v == null ? [] : [{ label, text: format(v) }];
            }),
            onSelect: onSelect && (() => onSelect(shown.xs[i])),
          };
        }}
        className="relative rounded-md text-muted-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring"
        role="application"
        aria-roledescription={t("chart.role")}
        aria-label={label}
        aria-describedby={describedBy}
        // a keyboard crosshair (08 §2.11): arrow keys step buckets
        tabIndex={0}
        onKeyDown={onKey}
        onMouseLeave={() => setIdx(null)}
        onPointerDown={(e) => {
          downX.current = e.clientX;
        }}
        onClick={(e) => {
          const moved = downX.current !== null && Math.abs(e.clientX - downX.current) > 3;
          downX.current = null;
          if (!moved && idx !== null) onSelect?.(shown.xs[idx]);
        }}
      >
        <div ref={box} style={{ minHeight: height }} />
        {idx !== null && shown.xs[idx] !== undefined && (
          <div
            className="pointer-events-none absolute top-2 z-10 min-w-40 max-w-72 rounded-xl border border-popover-border bg-popover px-2.5 py-2 text-popover-foreground text-xs"
            style={{ left: Math.max(0, Math.min(tipLeft + 64, width - 288)) }}
          >
            <div className="mb-1 font-medium">{fmtX(shown.xs[idx])}</div>
            {shown.labels.map((l, k) =>
              hidden.has(k) ? null : (
                // biome-ignore lint/suspicious/noArrayIndexKey: series are positional (labels can repeat)
                <div key={`${k}-${l}`} className="flex items-center justify-between gap-3">
                  <span className="flex items-center gap-1.5 truncate">
                    <span
                      className={cn(
                        "inline-block size-2 rounded-full",
                        k >= nCurrent && "opacity-50",
                      )}
                      style={{ background: colorAt(colors, k >= nCurrent ? k - nCurrent : k) }}
                    />
                    {l}
                  </span>
                  <span className="tabular-nums">
                    {shown.ys[k][idx] == null ? "–" : format(shown.ys[k][idx] as number)}
                  </span>
                </div>
              ),
            )}
          </div>
        )}
      </PointMenu>
      {layer.lane}
      <span className="sr-only" aria-live="polite">
        {idx !== null && shown.xs[idx] !== undefined
          ? [
              fmtX(shown.xs[idx]),
              ...shown.labels.flatMap((l, k) =>
                hidden.has(k)
                  ? []
                  : [
                      `${l}: ${shown.ys[k][idx] == null ? "–" : format(shown.ys[k][idx] as number)}`,
                    ],
              ),
            ].join(", ")
          : ""}
      </span>
      {sampled && <span className="sr-only">{t("chart.downsampled")}</span>}
    </div>
  );
}

/** The plot's box and x scale after a draw; the same object while nothing moved, so a redraw renders nothing. */
function geometryOf(u: uPlot, last: PlotGeometry | null): PlotGeometry | null {
  const { min, max } = u.scales.x;
  if (min == null || max == null) return null;
  const px = globalThis.devicePixelRatio || 1;
  const next = {
    left: u.bbox.left / px,
    width: u.bbox.width / px,
    height: u.bbox.height / px,
    below: u.height - (u.bbox.top + u.bbox.height) / px,
    min,
    max,
  };
  const same =
    last && (Object.keys(next) as (keyof PlotGeometry)[]).every((k) => next[k] === last[k]);
  return same ? last : next;
}

/** Series toggles: buttons with `aria-pressed`, colored swatches plus the label (never color alone). */
export function Legend({
  labels,
  colors,
  nCurrent = labels.length,
  hidden,
  onToggle,
}: {
  labels: string[];
  colors: string[];
  nCurrent?: number;
  hidden?: Set<number>;
  onToggle?: (k: number) => void;
}) {
  const swatch = (k: number) => (
    <span
      aria-hidden
      className={cn(
        "inline-block size-2 shrink-0 rounded-[2.5px]",
        k >= nCurrent && "border border-dashed bg-transparent!",
      )}
      style={{
        background: colorAt(colors, k >= nCurrent ? k - nCurrent : k),
        borderColor: colorAt(colors, k >= nCurrent ? k - nCurrent : k),
      }}
    />
  );
  return (
    <ul className="flex min-w-0 flex-wrap gap-x-4 gap-y-1 text-meta">
      {labels.map((raw, k) => {
        const l = raw || t("insights.none_value");
        return (
          // biome-ignore lint/suspicious/noArrayIndexKey: series are positional (labels can repeat)
          <li key={`${k}-${l}`} className="min-w-0 max-w-full">
            {onToggle ? (
              <button
                type="button"
                title={l}
                className={cn(
                  "flex max-w-full items-center gap-1.5 rounded px-1 outline-none press focus-visible:ring-2 focus-visible:ring-ring",
                  hidden?.has(k) && "opacity-40 line-through",
                )}
                aria-pressed={!hidden?.has(k)}
                onClick={() => onToggle(k)}
              >
                {swatch(k)}
                <span className="truncate">{l}</span>
              </button>
            ) : (
              <span className="flex max-w-full items-center gap-1.5 px-1" title={l}>
                {swatch(k)}
                <span className="truncate">{l}</span>
              </span>
            )}
          </li>
        );
      })}
    </ul>
  );
}
