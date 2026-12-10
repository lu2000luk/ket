// The request flamegraph (13 §19): an icicle, root on top, x = time, width = duration. Boxes take a pastel tint of
// their category (db yellow, Ket green, scripts blue, outbound HTTP, AI, cache, queues, hooks), the critical path a
// stronger one of the same color; every box is at least 5px wide. Cached spans a dashed outline with a "cached" tag, work after the response is hatched and sits right of the
// dashed "response sent" marker, aggregate spans show their count, linked spans a link glyph. A listbox: j/k or the
// arrows move between spans in tree order, Enter opens the drawer, f fits, z zooms to the selected span (a double
// click does too).
import { Link2, Maximize, ZoomIn } from "lucide-react";
import { type KeyboardEvent, useMemo, useRef, useState } from "react";
import { HATCH } from "@/components/otel/waterfall";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { fmtDuration, ticks } from "@/lib/otel";
import {
  type FlameBox,
  flame,
  type ReqSpan,
  type SpanCategory,
  spanCategory,
  spanEnd,
  spanLabel,
  usToMs,
} from "@/lib/requests";
import { cn } from "@/lib/utils";

const ROW = 22;
/** the narrowest box, so a 40µs span in a 2s request stays clickable */
const MIN_PX = 5;

const CATEGORY_COLOR: Record<SpanCategory, string> = {
  db: "oklch(0.8 0.16 95)",
  ket: "var(--chart-5)",
  script: "var(--chart-1)",
  http: "var(--chart-6)",
  ai: "var(--chart-8)",
  cache: "var(--chart-7)",
  queue: "var(--chart-2)",
  hooks: "var(--chart-4)",
  edge: "var(--chart-10)",
};

/** A box's left edge and width: never narrower than MIN_PX, never past the right edge. */
export const boxPosition = (b: Pick<FlameBox, "left" | "width">) => ({
  left: `min(${b.left}%, calc(100% - ${MIN_PX}px))`,
  width: `max(calc(${b.width}% - 1px), ${MIN_PX}px)`,
});

/** A category's fill on the card: pastel, or the stronger critical-path shade. Reads in light and dark. */
export const categoryFill = (c: SpanCategory, critical: boolean) =>
  // the edge slate has little chroma: a pastel of it vanishes on the card, so it stays a mid tone
  `color-mix(in oklch, ${CATEGORY_COLOR[c]} ${c === "edge" ? (critical ? 90 : 70) : critical ? 70 : 28}%, var(--card))`;
/** A category's full chart color, for bars on a gray track. */
export const categoryColor = (c: SpanCategory) => CATEGORY_COLOR[c];

/** Shared with the legend: errors a destructive tint, cached spans an outline (dashed) on the card instead of a fill. */
export const ERROR_FILL = "color-mix(in oklch, var(--destructive) 22%, var(--card))";
export const cachedStyle = (color: string) => ({
  backgroundColor: "var(--card)",
  border: `1px dashed ${color}`,
});

/** The box colors: error, or the category tint (stronger on the critical path); cached ones outlined instead. */
function boxStyle(s: ReqSpan, critical: boolean) {
  const err = s.status === "error";
  const fill = categoryFill(spanCategory(s.name), critical);
  return {
    ...(s.cached && !err ? cachedStyle(fill) : { backgroundColor: err ? ERROR_FILL : fill }),
    ...(s.phase === "post_response" && { backgroundImage: HATCH }),
    color: err ? "var(--destructive-foreground)" : "var(--foreground)",
  };
}

export function Flamegraph({
  spans,
  critical,
  responseEndUs,
  selected,
  onSelect,
  onOpen,
  linked,
}: {
  spans: ReqSpan[];
  critical: ReadonlySet<string>;
  /** offset of the last byte to the client; spans after it are the post-response phase */
  responseEndUs: number;
  selected: string | null;
  onSelect: (id: string) => void;
  onOpen: (id: string) => void;
  /** span ids with a link the viewer may open */
  linked: ReadonlySet<string>;
}) {
  const total = useMemo(() => Math.max(1, ...spans.map(spanEnd)), [spans]);
  const [view, setView] = useState<[number, number]>([0, total]);
  const [from, to] = view[1] > total ? [0, total] : view;
  const boxes = useMemo(() => flame(spans, from, to), [spans, from, to]);
  const order = useMemo(() => flame(spans, 0, total).map((b) => b.span), [spans, total]);
  const depth = Math.max(0, ...boxes.map((b) => b.depth)) + 1;
  const viewMs = usToMs(to - from);
  const zoomed = from > 0 || to < total;
  const list = useRef<HTMLDivElement>(null);
  const markerPct = ((responseEndUs - from) / Math.max(to - from, 1)) * 100;

  const zoomTo = (id: string | null) => {
    const s = id ? spans.find((x) => x.span_id === id) : undefined;
    if (!s) return;
    const pad = Math.max(s.duration_us * 0.04, 1);
    setView([Math.max(0, s.start_us - pad), Math.min(total, spanEnd(s) + pad)]);
  };
  const fitAll = () => setView([0, total]);

  const onKey = (e: KeyboardEvent<HTMLDivElement>) => {
    const i = selected ? order.findIndex((s) => s.span_id === selected) : -1;
    const go = (j: number) => {
      const s = order[Math.max(0, Math.min(order.length - 1, j))];
      if (s) onSelect(s.span_id);
    };
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    if (e.key === "j" || e.key === "ArrowDown" || e.key === "ArrowRight") go(i + 1);
    else if (e.key === "k" || e.key === "ArrowUp" || e.key === "ArrowLeft") go(i - 1);
    else if (e.key === "Home") go(0);
    else if (e.key === "End") go(order.length - 1);
    else if ((e.key === "Enter" || e.key === " ") && selected) onOpen(selected);
    else if (e.key === "f") fitAll();
    else if (e.key === "z") zoomTo(selected);
    else return;
    e.preventDefault();
  };

  const domId = (id: string) => `flame-${id}`;
  return (
    <div className="min-w-0 overflow-x-auto rounded-xl border bg-card">
      <div className="min-w-[40rem]">
        <div className="flex h-8 items-center gap-2 border-b bg-gray-200 ps-4 pe-1 text-meta text-muted-foreground">
          <div className="relative h-8 min-w-0 flex-1">
            {ticks(viewMs).map((v) => (
              <span
                key={v}
                className="absolute top-0 flex h-8 -translate-x-1/2 items-center whitespace-nowrap text-micro tabular-nums first:translate-x-0"
                style={{ left: `${(v / Math.max(viewMs, 0.001)) * 100}%` }}
              >
                {v === 0 && from === 0 ? "0" : fmtDuration(usToMs(from) + v)}
              </span>
            ))}
          </div>
          <Button
            size="icon-xs"
            variant="ghost"
            aria-label={t("reqtrace.zoom")}
            shortcut="flame:zoom"
            disabled={!selected}
            onClick={() => zoomTo(selected)}
          >
            <ZoomIn aria-hidden />
          </Button>
          <Button
            size="icon-xs"
            variant="ghost"
            aria-label={t("reqtrace.fit")}
            shortcut="flame:fit"
            disabled={!zoomed}
            onClick={fitAll}
          >
            <Maximize aria-hidden />
          </Button>
        </div>
        <div
          ref={list}
          role="listbox"
          tabIndex={0}
          aria-label={t("reqtrace.flamegraph")}
          aria-activedescendant={selected ? domId(selected) : undefined}
          onKeyDown={onKey}
          onFocus={() => !selected && order[0] && onSelect(order[0].span_id)}
          className="relative mx-4 my-3 overflow-hidden outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-card"
          style={{ height: depth * ROW }}
        >
          {boxes.map((b) => {
            const s = b.span;
            const on = critical.has(s.span_id);
            return (
              // biome-ignore lint/a11y/useKeyWithClickEvents: keys go to the listbox (aria-activedescendant)
              <div
                key={s.span_id}
                id={domId(s.span_id)}
                role="option"
                tabIndex={-1}
                aria-selected={selected === s.span_id}
                aria-label={`${spanLabel(s)} · ${fmtDuration(usToMs(s.duration_us))}`}
                title={`${spanLabel(s)} · ${fmtDuration(usToMs(s.duration_us))}`}
                data-critical={on || undefined}
                data-category={spanCategory(s.name)}
                data-cached={s.cached || undefined}
                data-phase={s.phase}
                onClick={() => {
                  onSelect(s.span_id);
                  onOpen(s.span_id);
                }}
                onDoubleClick={() => zoomTo(s.span_id)}
                className={cn(
                  "absolute flex h-5 cursor-default overflow-hidden rounded-[3px] text-micro hover:ring-1 hover:ring-foreground/40 hover:ring-inset",
                  s.status === "error" && "ring-1 ring-destructive ring-inset",
                  selected === s.span_id && "ring-2 ring-foreground ring-inset hover:ring-2",
                )}
                style={{
                  top: b.depth * ROW,
                  ...boxPosition(b),
                  ...boxStyle(s, on),
                }}
              >
                {/* narrow boxes keep the padding inside a truncating row, so the box never grows past its width */}
                <span className="flex w-full min-w-0 items-center gap-1 truncate px-1.5">
                  {linked.has(s.span_id) && <Link2 aria-hidden className="size-3 shrink-0" />}
                  <span className="min-w-0 truncate">{spanLabel(s)}</span>
                  {s.cached && (
                    <span className="shrink-0 truncate font-normal">{t("reqtrace.cached")}</span>
                  )}
                </span>
              </div>
            );
          })}
          {markerPct > 0 && markerPct < 100 && (
            <span
              aria-hidden
              className="pointer-events-none absolute inset-y-0 border-foreground/60 border-s border-dashed"
              style={{ left: `${markerPct}%` }}
            />
          )}
        </div>
      </div>
    </div>
  );
}
