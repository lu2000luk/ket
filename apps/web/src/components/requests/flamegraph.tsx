// The request flamegraph (13 §19): an icicle, root on top, x = time, width = duration. The critical path takes the
// accent, cached spans a dashed outline with a "cached" tag, work after the response is hatched and sits right of the
// dashed "response sent" marker, aggregate spans show their count, linked spans a link glyph. A listbox: j/k or the
// arrows move between spans in tree order, Enter opens the drawer, f fits, z zooms to the selected span (a double
// click does too).
import { Link2, Maximize, ZoomIn } from "lucide-react";
import { type KeyboardEvent, useMemo, useRef, useState } from "react";
import { HATCH } from "@/components/otel/waterfall";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { fmtDuration, ticks } from "@/lib/otel";
import { flame, type ReqSpan, spanEnd, spanLabel, usToMs } from "@/lib/requests";
import { cn } from "@/lib/utils";

const ROW = 22;

/** Shared with the legend: errors a destructive tint, cached spans an outline (dashed) on the card instead of a fill. */
export const ERROR_FILL = "color-mix(in oklch, var(--destructive) 22%, var(--card))";
export const cachedStyle = (critical: boolean) => ({
  backgroundColor: "var(--card)",
  border: `1px dashed ${critical ? "var(--brand)" : "var(--gray-600)"}`,
});

/** The box colors: error, critical path, plain; cached ones outlined instead of filled. */
function boxStyle(s: ReqSpan, critical: boolean) {
  const err = s.status === "error";
  const cached = s.cached && !err;
  return {
    ...(cached
      ? cachedStyle(critical)
      : { backgroundColor: err ? ERROR_FILL : critical ? "var(--brand)" : "var(--gray-400)" }),
    ...(s.phase === "post_response" && { backgroundImage: HATCH }),
    color: err
      ? "var(--destructive-foreground)"
      : critical && !cached
        ? "var(--brand-foreground)"
        : "var(--foreground)",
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
                  left: `min(${b.left}%, calc(100% - 3px))`,
                  width: `max(calc(${b.width}% - 1px), 3px)`,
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
