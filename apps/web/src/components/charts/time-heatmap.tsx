// <TimeHeatmap> (15 §3.9): a weekday × hour punch card, day-of-month × hour, date × hour or calendar grid in SVG,
// inside <ChartFrame>. Column totals as bars above the cells, row totals as numbers on the right, the segment toggle
// top-right, the summary line and a "Less … More" legend under the grid, the time zone in the footer. Cells mix
// --chart-1 into --muted over the colour scale, so every theme gets its own ramp. The grid is an ARIA grid with one
// roving tab stop (arrows, Home/End, PageUp/PageDown); each cell's name is its tooltip text. Below 480 px of width the
// grid transposes (hours as rows), below 300 px the marginals hide; `date_hour` scrolls inside the tile.
import { type KeyboardEvent, useEffect, useId, useMemo, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { t } from "@/lib/i18n";
import {
  buildGrid,
  cellFill,
  cellText,
  firstDay,
  type Grid,
  gridTable,
  hourCycle,
  summaryText,
  viewerLocale,
  viewerZone,
} from "@/lib/insights/time-heatmap";
import type { TimeHeatmapOptions, TimeHeatmapResult } from "@/lib/insights/types";
import { ChartFrame, DataTable } from "./chart-frame";
import { fmtCompact } from "./format";

const GAP = 3;
const TICKS_H = 18;
const BARS_H = 28;
const TOTALS_W = 44;
const NARROW = 480;
const TINY = 300;
// a tile's frame around the grid: the header row, legend and summary, the zone line, the ticks and the gaps
const CHROME_H = 122;

/** The element's content width, or null before the first measure (tests, first paint). */
function useWidth() {
  const ref = useRef<HTMLDivElement>(null);
  const [w, setW] = useState<number | null>(null);
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    const read = () => setW(el.clientWidth || null);
    read();
    if (typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(read);
    ro.observe(el);
    return () => ro.disconnect();
  }, []);
  return [ref, w] as const;
}

export interface TimeHeatmapProps {
  result: TimeHeatmapResult;
  label: string;
  /** a visible title top-left (tiles carry their own) */
  title?: string;
  /** the series math, for "4 events" in tooltips */
  math?: string | null;
  scale?: TimeHeatmapOptions["scale"];
  /** the selected segment key (controlled with `onSegment`) */
  segment?: string;
  onSegment?: (key: string) => void;
  /** a tile's body height: the cells shrink (to 10 px) so the grid fits it */
  height?: number;
}

export function TimeHeatmap({
  result: r,
  label,
  title,
  math,
  scale,
  segment,
  onSegment,
  height,
}: TimeHeatmapProps) {
  const [own, setOwn] = useState<string | undefined>(undefined);
  const segs = r.segments;
  const chosen = segs.find((s) => s.key === (segment ?? own)) ?? segs[0];
  const pick = (key: string) => {
    setOwn(key);
    onSegment?.(key);
  };
  const locale = viewerLocale();
  const cycle = hourCycle(locale);
  const first = firstDay(r.week_start, locale);
  const grid = useMemo(
    () => (chosen ? buildGrid(r, chosen, { first, cycle }) : null),
    [r, chosen, first, cycle],
  );
  const zone = r.meta?.source === "sql" ? undefined : (r.meta?.timezone ?? r.timezone);
  const summary = summaryText(r, chosen?.summary, { cycle, viewerZone: viewerZone() });

  if (!grid || grid.rows.length === 0 || grid.cols.length === 0)
    return (
      <p className="py-8 text-center text-muted-foreground text-sm">{t("insights.no_data")}</p>
    );
  const table = () => {
    const tb = gridTable(grid);
    return (
      <DataTable
        caption={t("chart.table")}
        columns={tb.columns}
        rows={tb.rows}
        numeric={(i) => i > 0}
      />
    );
  };
  return (
    <ChartFrame
      label={label}
      title={title}
      summary={summary ?? label}
      timeZone={zone}
      table={table}
      actions={
        // a segmented control holds 2–5 options (design update); 6 segments get a select
        segs.length > 5 ? (
          <Choice
            size="sm"
            label={t("th.segment")}
            value={chosen?.key ?? ""}
            options={segs.map((s) => ({ value: s.key, label: s.label ?? s.key }))}
            onChange={pick}
          />
        ) : (
          segs.length > 1 && (
            <SegmentedControl size="sm" aria-label={t("th.segment")}>
              {segs.map((s) => {
                const on = s.key === chosen?.key;
                return (
                  <SegmentedControlItem
                    key={s.key}
                    aria-pressed={on}
                    data-pressed={on ? "" : undefined}
                    onClick={() => pick(s.key)}
                  >
                    {s.label ?? s.key}
                  </SegmentedControlItem>
                );
              })}
            </SegmentedControl>
          )
        )
      }
    >
      {(describedBy) => (
        <div className="flex min-w-0 flex-col gap-2">
          <HeatmapGrid
            grid={grid}
            label={label}
            describedBy={describedBy}
            scale={scale ?? r.scale ?? "sqrt"}
            math={math}
            zone={zone}
            height={height}
          />
          <div className="flex flex-wrap items-center justify-between gap-x-4 gap-y-1">
            {/* screen readers get it once, as the grid's description */}
            {summary ? (
              <p aria-hidden className="text-meta text-muted-foreground">
                {summary}
              </p>
            ) : (
              <span />
            )}
            <Legend min={grid.min} max={grid.max} />
          </div>
        </div>
      )}
    </ChartFrame>
  );
}

function Legend({ min, max }: { min: number; max: number }) {
  // the swatches are levels of the ramp (empty, then 22 % … 100 % of --chart-1)
  const steps = [0, 0.25, 0.5, 0.75, 1];
  return (
    <div
      className="flex items-center gap-1.5 text-meta text-muted-foreground tabular-nums"
      role="img"
      aria-label={t("th.legend", { min: fmtCompact(min), max: fmtCompact(max) })}
    >
      <span aria-hidden>{t("th.less")}</span>
      <svg aria-hidden width={5 * 13} height={10} className="block">
        {steps.map((x, i) => (
          <rect
            // biome-ignore lint/suspicious/noArrayIndexKey: fixed swatches
            key={i}
            x={i * 13}
            y={0}
            width={10}
            height={10}
            rx={2.5}
            style={{ fill: x === 0 ? cellFill(0, 1) : cellFill(x, 1, "linear") }}
          />
        ))}
      </svg>
      <span aria-hidden>{t("th.more")}</span>
      {max > 0 && (
        <span aria-hidden className="ms-1">
          {fmtCompact(min)}–{fmtCompact(max)}
        </span>
      )}
    </div>
  );
}

const labelWidth = (labels: string[]) =>
  Math.ceil(Math.max(0, ...labels.map((l) => l.length)) * 6.4) + 10;

function HeatmapGrid({
  grid: g,
  label,
  describedBy,
  scale,
  math,
  zone,
  height,
}: {
  grid: Grid;
  label: string;
  describedBy: string;
  scale: TimeHeatmapOptions["scale"];
  math?: string | null;
  zone?: string;
  height?: number;
}) {
  const [ref, measured] = useWidth();
  const width = measured ?? 640;
  const marg = width >= TINY;
  // date × hour is already tall and narrow; the other grids turn hours into rows on narrow tiles once their columns
  // would drop under the 10 px cell
  const flatW =
    labelWidth(g.rows.filter((x) => x.tick).map((x) => x.label)) +
    (marg && g.rowTotals ? TOTALS_W : 0) +
    g.cols.length * (10 + GAP);
  const tr = width < NARROW && g.axes !== "date_hour" && width < flatW;
  const rows = tr ? g.cols : g.rows;
  const cols = tr ? g.rows : g.cols;
  const data = (dr: number, dc: number): [number, number] => (tr ? [dc, dr] : [dr, dc]);
  const value = (dr: number, dc: number) => {
    const [i, j] = data(dr, dc);
    return g.values[i]?.[j] ?? 0;
  };
  const bars = marg ? (tr ? g.rowTotals : g.colTotals) : null;
  const totals = marg ? (tr ? g.colTotals : g.rowTotals) : null;
  const labelW = labelWidth(rows.filter((x) => x.tick).map((x) => x.label));
  const totalsW = totals ? TOTALS_W : 0;
  const tall = rows.length > 31;
  const barsH = bars ? BARS_H : 0;
  // in a tile the rows share its height with the frame (header, legend, zone line, ticks, bars)
  // under 360 px the header controls, the summary and the legend wrap onto more lines
  const chrome = CHROME_H + (width < 360 ? 72 : 0);
  const avail = height ? Math.max(height - chrome - barsH, 4 * (10 + GAP)) : null;
  const fit = avail && !tall ? Math.floor(avail / rows.length) : 99;
  const pitch = Math.max(
    10 + GAP,
    Math.min(28 + GAP, fit, Math.floor((width - labelW - totalsW) / Math.max(cols.length, 1))),
  );
  const cell = pitch - GAP;
  const gridW = labelW + cols.length * pitch + totalsW;
  // rows that still do not fit (date × hour, a transposed grid in a short tile) scroll; the ticks stay below
  const scroll = tall || (avail !== null && rows.length * pitch > avail);
  const barMax = Math.max(0, ...(bars ?? []));
  // ticks that would overlap their left neighbour are skipped (weekday names under 10 px columns)
  const shownTicks = new Set<number>();
  let lastEnd = Number.NEGATIVE_INFINITY;
  cols.forEach((c, dc) => {
    if (!c.tick) return;
    const w = c.label.length * 6.4;
    const start = dc * pitch + (g.axes === "calendar" && !tr ? 0 : cell / 2 - w / 2);
    if (start < lastEnd + 4) return;
    shownTicks.add(dc);
    lastEnd = start + w;
  });

  const [active, setActive] = useState<[number, number]>([0, 0]);
  const [hover, setHover] = useState<{ dr: number; dc: number; x: number; y: number } | null>(null);
  const [focused, setFocused] = useState(false);
  const cells = useRef(new Map<string, SVGRectElement>());
  const tipId = useId();

  // the tooltip sits in the outer box (outside the scroll panes, so it is never clipped), above the cell
  const show = (dr: number, dc: number, el: Element) => {
    const host = ref.current?.getBoundingClientRect();
    const b = el.getBoundingClientRect();
    const w = ref.current?.clientWidth ?? width;
    setHover({
      dr,
      dc,
      x: Math.max(80, Math.min(w - 80, b.left - (host?.left ?? 0) + b.width / 2)),
      y: b.top - (host?.top ?? 0),
    });
  };
  const move = (dr: number, dc: number) => {
    const r = Math.max(0, Math.min(rows.length - 1, dr));
    const c = Math.max(0, Math.min(cols.length - 1, dc));
    setActive([r, c]);
    const el = cells.current.get(`${r}:${c}`);
    el?.focus();
    if (el) show(r, c, el);
  };
  const onKey = (e: KeyboardEvent) => {
    const [r, c] = active;
    const to: Record<string, [number, number]> = {
      ArrowUp: [r - 1, c],
      ArrowDown: [r + 1, c],
      ArrowLeft: [r, c - 1],
      ArrowRight: [r, c + 1],
      Home: e.ctrlKey ? [0, 0] : [r, 0],
      End: e.ctrlKey ? [rows.length - 1, cols.length - 1] : [r, cols.length - 1],
      PageUp: [0, c],
      PageDown: [rows.length - 1, c],
    };
    const next = to[e.key];
    if (!next) {
      if (e.key === "Escape") setHover(null);
      return;
    }
    e.preventDefault();
    move(next[0], next[1]);
  };
  const text = (dr: number, dc: number) => {
    const [i, j] = data(dr, dc);
    return cellText(g, i, j, { math, timeZone: zone });
  };
  const at = active[0] < rows.length && active[1] < cols.length ? active : [0, 0];

  return (
    <div ref={ref} className="relative min-w-0">
      <div className="overflow-x-auto">
        <div style={{ width: gridW }}>
          {bars && (
            <svg aria-hidden width={gridW} height={barsH} className="block">
              {cols.map((c, dc) => {
                const v = bars[dc] ?? 0;
                if (v <= 0 || barMax <= 0) return null;
                const h = Math.max(1, (v / barMax) * (barsH - 4));
                return (
                  <rect
                    key={String(c.key)}
                    x={labelW + dc * pitch}
                    y={barsH - h - 2}
                    width={cell}
                    height={h}
                    rx={2}
                    style={{
                      fill: "var(--chart-1)",
                      opacity: hover?.dc === dc ? 1 : 0.45,
                    }}
                  />
                );
              })}
            </svg>
          )}
          {/* the SVG is presentational: its rows and cells are the grid's ARIA rows and cells */}
          {/* biome-ignore lint/a11y/useSemanticElements: SVG cells cannot live in a <table> */}
          <div
            role="grid"
            aria-label={label}
            aria-describedby={describedBy}
            aria-rowcount={rows.length}
            aria-colcount={cols.length}
            className={scroll ? "overflow-y-auto" : undefined}
            style={scroll ? { maxHeight: avail ?? 448 } : undefined}
            onKeyDown={onKey}
            onFocus={() => setFocused(true)}
            onBlur={(e) => {
              if (!e.currentTarget.contains(e.relatedTarget as Node | null)) {
                setFocused(false);
                setHover(null);
              }
            }}
            onMouseLeave={() => !focused && setHover(null)}
          >
            <svg role="presentation" width={gridW} height={rows.length * pitch} className="block">
              {rows.map((rItem, dr) => {
                const tot = totals?.[dr] ?? 0;
                return (
                  // biome-ignore lint/a11y/useSemanticElements: SVG grid row
                  <g key={String(rItem.key)} role="row" aria-rowindex={dr + 1}>
                    {rItem.tick && (
                      <text
                        aria-hidden
                        x={labelW - 6}
                        y={dr * pitch + cell / 2}
                        dominantBaseline="central"
                        textAnchor="end"
                        className="fill-muted-foreground text-[11px]"
                      >
                        {rItem.label}
                      </text>
                    )}
                    {cols.map((cItem, dc) => {
                      const v = value(dr, dc);
                      const on = at[0] === dr && at[1] === dc;
                      return (
                        // biome-ignore lint/a11y/useSemanticElements: SVG grid cell
                        <rect
                          key={String(cItem.key)}
                          ref={(el) => {
                            if (el) cells.current.set(`${dr}:${dc}`, el);
                            else cells.current.delete(`${dr}:${dc}`);
                          }}
                          role="gridcell"
                          aria-colindex={dc + 1}
                          aria-label={text(dr, dc)}
                          aria-describedby={hover?.dr === dr && hover.dc === dc ? tipId : undefined}
                          tabIndex={on ? 0 : -1}
                          x={labelW + dc * pitch}
                          y={dr * pitch}
                          width={cell}
                          height={cell}
                          rx={3}
                          style={{
                            fill: cellFill(v, g.max, scale),
                            stroke: focused && on ? "var(--ring)" : undefined,
                            strokeWidth: focused && on ? 2 : undefined,
                          }}
                          className="outline-none"
                          onMouseEnter={(e) => show(dr, dc, e.currentTarget)}
                          onFocus={(e) => {
                            setActive([dr, dc]);
                            show(dr, dc, e.currentTarget);
                          }}
                        />
                      );
                    })}
                    {totals && tot > 0 && (
                      <text
                        aria-hidden
                        x={labelW + cols.length * pitch + 4}
                        y={dr * pitch + cell / 2}
                        dominantBaseline="central"
                        className={
                          hover?.dr === dr
                            ? "fill-foreground text-[11px] tabular-nums"
                            : "fill-muted-foreground text-[11px] tabular-nums"
                        }
                      >
                        {fmtCompact(tot)}
                      </text>
                    )}
                  </g>
                );
              })}
            </svg>
          </div>
          <svg aria-hidden width={gridW} height={TICKS_H} className="block">
            {cols.map((c, dc) =>
              shownTicks.has(dc) ? (
                <text
                  key={String(c.key)}
                  x={labelW + dc * pitch + (g.axes === "calendar" && !tr ? 0 : cell / 2)}
                  y={TICKS_H - 5}
                  textAnchor={g.axes === "calendar" && !tr ? "start" : "middle"}
                  className="fill-muted-foreground text-[11px]"
                >
                  {c.label}
                </text>
              ) : null,
            )}
          </svg>
        </div>
      </div>
      {hover && (
        <div
          id={tipId}
          role="tooltip"
          className="pointer-events-none absolute z-10 max-w-72 -translate-x-1/2 -translate-y-full rounded-lg border border-popover-border bg-popover px-2 py-1 text-popover-foreground text-xs"
          style={{ left: hover.x, top: hover.y - 6 }}
        >
          {text(hover.dr, hover.dc)}
        </div>
      )}
    </div>
  );
}
