// The trace waterfall (12 §6.4 `/traces/$traceId`): spans in tree order, each row the span's name indented by depth
// (a chevron collapses its subtree) and its bar on the trace's time axis, colored by service; error spans carry the
// error tone and spans an AI proxy request came from carry an AI chip. Arrow keys move between rows, Enter or a click
// opens the span drawer (`SpanDrawer`), Left/Right collapse and expand. `decor` (the request trace page, 13 §19) recolors
// bars (critical path), fades cached spans, hatches work after the response, adds marks after the name, draws a
// marker on the time axis and hands opening a span to the caller's drawer. A federated trace (21 §4.5) marks each span
// that came from another source with that source's chip.
// shortcut: every row renders (no virtualization); a 5000-span trace is the cap, virtualize if that gets slow.
import { Link, useParams } from "@tanstack/react-router";
import { Bot, ChevronRight, ScrollText } from "lucide-react";
import { type KeyboardEvent, type ReactNode, useEffect, useMemo, useRef, useState } from "react";
import { Mono } from "@/components/ai-obs/parts";
import { AttributeList, AttributesSection } from "@/components/otel/attributes";
import { SourceChip, sourceLabel } from "@/components/otel/sources";
import { FactsList } from "@/components/page";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { JsonInspector } from "@/components/ui/json-inspector";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { t } from "@/lib/i18n";
import {
  fmtDuration,
  labelSide,
  nsToMs,
  type Span,
  serviceColors,
  type Trace,
  ticks,
  waterfall,
} from "@/lib/otel";
import { cn } from "@/lib/utils";

const color = (i: number | undefined) => `var(--chart-${i ?? 1})`;

/** A bar's fill; a cached span's is mixed toward the surface (lighter in light mode, dimmer in dark). */
export const fill = (c: string, faded: boolean) =>
  faded ? `color-mix(in oklch, ${c} 40%, var(--card))` : c;

/** The stripes of a span that ran after the response was sent (flamegraph and waterfall). */
export const HATCH =
  "repeating-linear-gradient(135deg, transparent 0 3px, color-mix(in oklch, var(--background) 55%, transparent) 3px 5px)";

export interface WaterfallDecor {
  /** the bar's fill (default: the service color) */
  color?: (s: Span) => string;
  /** a lighter fill: the span's result came from a cache */
  faded?: (s: Span) => boolean;
  /** hatched: work after the response */
  hatched?: (s: Span) => boolean;
  /** marks after the name (cached tag, link glyph) */
  badges?: (s: Span) => ReactNode;
  /** a vertical line on the time axis at `ns`, labelled */
  marker?: { ns: number; label: string };
  /** opens the caller's drawer instead of the built-in one */
  onOpen?: (spanId: string) => void;
  /** the service legend (off for a single-service trace) */
  legend?: boolean;
}

export function Waterfall({ trace, decor }: { trace: Trace; decor?: WaterfallDecor }) {
  const [collapsed, setCollapsed] = useState<Set<string>>(new Set());
  const [open, setOpen] = useState<string | null>(null);
  const rows = useMemo(() => waterfall(trace.spans, collapsed), [trace.spans, collapsed]);
  const colors = useMemo(() => serviceColors(trace.spans), [trace.spans]);
  const totalMs = Math.max(
    nsToMs(Math.max(1, ...trace.spans.map((s) => s.offset_ns + s.duration_ns))),
    0.001,
  );
  const ai = useMemo(() => {
    const m = new Map<string, string>();
    for (const r of trace.ai_requests ?? []) if (r.span_id) m.set(r.span_id, r.id);
    return m;
  }, [trace.ai_requests]);
  // chips only when the trace really spans more than Ket's own tables
  const sourceKinds = useMemo(
    () =>
      (trace.sources?.length ?? 0) > 1
        ? new Map(trace.sources?.map((x) => [x.name, x.kind]))
        : undefined,
    [trace.sources],
  );
  const list = useRef<HTMLDivElement>(null);
  const track = useRef<HTMLDivElement>(null);
  const [trackPx, setTrackPx] = useState(600);
  useEffect(() => {
    const el = track.current;
    if (!el || typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(([e]) => setTrackPx(e.contentRect.width));
    ro.observe(el);
    return () => ro.disconnect();
  }, []);
  const toggle = (id: string, on?: boolean) =>
    setCollapsed((c) => {
      const next = new Set(c);
      if (on ?? !next.has(id)) next.add(id);
      else next.delete(id);
      return next;
    });

  const onKey = (e: KeyboardEvent<HTMLDivElement>, i: number) => {
    const focus = (j: number) =>
      list.current?.querySelectorAll<HTMLElement>("[data-row]")[j]?.focus();
    const row = rows[i];
    if (e.key === "ArrowDown" || e.key === "j") focus(Math.min(i + 1, rows.length - 1));
    else if (e.key === "ArrowUp" || e.key === "k") focus(Math.max(i - 1, 0));
    else if (e.key === "Home") focus(0);
    else if (e.key === "End") focus(rows.length - 1);
    else if (e.key === "ArrowLeft" && row.children) toggle(row.span.span_id, true);
    else if (e.key === "ArrowRight" && row.children) toggle(row.span.span_id, false);
    else if (e.key === "Enter" || e.key === " ") openSpan(row.span.span_id);
    else return;
    e.preventDefault();
  };

  const openSpan = (id: string) => (decor?.onOpen ? decor.onOpen(id) : setOpen(id));
  const span = open ? trace.spans.find((s) => s.span_id === open) : undefined;
  const at = span ? rows.findIndex((r) => r.span.span_id === span.span_id) : -1;

  return (
    <div className="min-w-0 overflow-x-auto rounded-xl border bg-card">
      <div className="min-w-[36rem]">
        {decor?.legend !== false && (
          <div className="flex flex-wrap items-center gap-x-4 gap-y-1 border-b px-4 py-2 text-meta text-muted-foreground">
            {[...colors].map(([svc, i]) => (
              <span key={svc} className="inline-flex min-w-0 items-center gap-1.5">
                <span
                  aria-hidden
                  className="size-2 shrink-0 rounded-[2.5px]"
                  style={{ background: color(i) }}
                />
                <span className="max-w-40 truncate">{svc}</span>
              </span>
            ))}
          </div>
        )}
        <div className="sticky top-0 z-10 grid grid-cols-[minmax(14rem,34%)_minmax(0,1fr)] border-b bg-gray-200 text-meta text-muted-foreground">
          <div className="flex h-8 items-center px-4 font-medium">{t("otel.span")}</div>
          <div ref={track} className="relative h-8 me-4">
            {ticks(totalMs).map((v) => (
              <span
                key={v}
                className="absolute top-0 flex h-8 -translate-x-1/2 items-center whitespace-nowrap text-micro tabular-nums first:translate-x-0"
                style={{ left: `${(v / totalMs) * 100}%` }}
              >
                {v === 0 ? "0" : fmtDuration(v)}
              </span>
            ))}
          </div>
        </div>
        <div ref={list} role="tree" aria-label={t("otel.waterfall")} className="relative py-1">
          {decor?.marker && (
            <div
              aria-hidden
              className="pointer-events-none absolute inset-0 grid grid-cols-[minmax(14rem,34%)_minmax(0,1fr)]"
            >
              <span />
              <span className="relative me-4">
                <span
                  className="absolute inset-y-0 border-foreground/50 border-s border-dashed"
                  style={{ left: `${(nsToMs(decor.marker.ns) / totalMs) * 100}%` }}
                  title={decor.marker.label}
                />
              </span>
            </div>
          )}
          {rows.map((r, i) => {
            const s = r.span;
            const err = s.status === "error";
            const air = ai.get(s.span_id);
            const side = labelSide(r.left, r.width, trackPx);
            return (
              <div
                key={s.span_id}
                data-row
                role="treeitem"
                aria-level={r.depth + 1}
                aria-expanded={r.children ? !collapsed.has(s.span_id) : undefined}
                aria-selected={open === s.span_id}
                tabIndex={i === 0 ? 0 : -1}
                onKeyDown={(e) => onKey(e, i)}
                onClick={() => openSpan(s.span_id)}
                className={cn(
                  "group grid h-7 cursor-default grid-cols-[minmax(14rem,34%)_minmax(0,1fr)] items-center outline-none hover:bg-gray-200 focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset",
                  open === s.span_id && "bg-gray-200",
                )}
              >
                <div
                  className="flex min-w-0 items-center gap-1.5 pe-3"
                  style={{ paddingInlineStart: 12 + r.depth * 14 }}
                >
                  {r.children ? (
                    <button
                      type="button"
                      tabIndex={-1}
                      aria-label={t(collapsed.has(s.span_id) ? "otel.expand" : "otel.collapse", {
                        name: s.name,
                      })}
                      onClick={(e) => {
                        e.stopPropagation();
                        toggle(s.span_id);
                      }}
                      className="flex size-4 shrink-0 items-center justify-center rounded-sm text-muted-foreground hover:text-foreground"
                    >
                      <ChevronRight
                        aria-hidden
                        className={cn(
                          "size-3 transition-transform duration-(--duration-fast)",
                          !collapsed.has(s.span_id) && "rotate-90",
                        )}
                      />
                    </button>
                  ) : (
                    <span aria-hidden className="size-4 shrink-0" />
                  )}
                  <span
                    aria-hidden
                    className="size-2 shrink-0 rounded-[2.5px]"
                    style={{ background: color(colors.get(s.service)) }}
                  />
                  <span
                    className={cn(
                      "min-w-0 truncate text-body",
                      err && "text-destructive-foreground",
                    )}
                    title={s.name}
                  >
                    {s.name}
                  </span>
                  {decor?.badges?.(s)}
                  {s.source && s.source !== "local" && sourceKinds && (
                    // on hover or selection only, so the span name keeps the room (the span sheet names it too)
                    <SourceChip
                      name={s.source}
                      kind={sourceKinds.get(s.source)}
                      className="hidden group-hover:inline-flex group-focus-visible:inline-flex group-aria-selected:inline-flex"
                    />
                  )}
                  {air && (
                    <span
                      title={t("otel.ai_requests")}
                      className="inline-flex shrink-0 items-center text-muted-foreground"
                    >
                      <Bot aria-hidden className="size-3" />
                    </span>
                  )}
                  {r.children > 0 && collapsed.has(s.span_id) && (
                    <span className="shrink-0 text-micro text-muted-foreground tabular-nums">
                      +{r.children}
                    </span>
                  )}
                </div>
                <div className="relative h-full me-4">
                  <span
                    aria-hidden
                    className={cn(
                      "absolute top-1/2 h-3 -translate-y-1/2 rounded-[2px]",
                      err && "ring-1 ring-destructive",
                    )}
                    style={{
                      left: `${r.left}%`,
                      width: `${r.width}%`,
                      backgroundColor: fill(
                        err
                          ? "var(--destructive)"
                          : (decor?.color?.(s) ?? color(colors.get(s.service))),
                        !err && !!decor?.faded?.(s),
                      ),
                      ...(decor?.hatched?.(s) && { backgroundImage: HATCH }),
                    }}
                  />
                  {/* after the bar when the label fits there, else before it, else inside its start */}
                  <span
                    className={cn(
                      "absolute top-1/2 -translate-y-1/2 whitespace-nowrap px-1.5 text-micro tabular-nums",
                      side !== "inside"
                        ? "text-muted-foreground"
                        : // a decor fill is a tint on the card: ink reads on it, white does not
                          decor?.color
                          ? "text-foreground"
                          : "text-white",
                    )}
                    style={
                      side === "after"
                        ? { left: `${r.left + r.width}%` }
                        : side === "inside"
                          ? { left: `${r.left}%` }
                          : { right: `${100 - r.left}%` }
                    }
                  >
                    {fmtDuration(nsToMs(s.duration_ns))}
                  </span>
                </div>
              </div>
            );
          })}
        </div>
      </div>
      {!decor?.onOpen && (
        <SpanDrawer
          span={span}
          trace={trace}
          aiRequest={span ? ai.get(span.span_id) : undefined}
          onClose={() => setOpen(null)}
          onPrev={at > 0 ? () => setOpen(rows[at - 1].span.span_id) : undefined}
          onNext={
            at >= 0 && at < rows.length - 1 ? () => setOpen(rows[at + 1].span.span_id) : undefined
          }
        />
      )}
    </div>
  );
}

function SpanDrawer({
  span,
  trace,
  aiRequest,
  onClose,
  onPrev,
  onNext,
}: {
  span: Span | undefined;
  trace: Trace;
  aiRequest?: string;
  onClose: () => void;
  onPrev?: () => void;
  onNext?: () => void;
}) {
  const params = useParams({ strict: false }) as { org: string; project: string; env: string };
  const parent = span?.parent_span_id
    ? trace.spans.find((s) => s.span_id === span.parent_span_id)
    : undefined;
  return (
    <Sheet open={!!span} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" size="md">
        {span && (
          <>
            <SheetHeader onPrev={onPrev} onNext={onNext}>
              <SheetTitle className="flex min-w-0 items-center gap-2">
                <span className="truncate">{span.name}</span>
                {span.status !== "unset" && (
                  <StatusBadge
                    status={span.status}
                    tone={span.status === "error" ? "error" : "success"}
                  />
                )}
              </SheetTitle>
              <SheetDescription className="text-meta">
                {span.service} · {fmtDuration(nsToMs(span.duration_ns))}
              </SheetDescription>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6 overflow-y-auto">
              {span.status_message && (
                <p className="whitespace-pre-wrap break-words rounded-xl border bg-muted/40 p-3 font-mono text-mono">
                  {span.status_message}
                </p>
              )}
              <FactsList
                facts={[
                  { label: t("otel.service"), value: span.service || "—" },
                  { label: t("otel.kind"), value: span.kind },
                  {
                    label: t("otel.status"),
                    value: span.status,
                  },
                  { label: t("otel.offset"), value: `+${fmtDuration(nsToMs(span.offset_ns))}` },
                  { label: t("otel.duration"), value: fmtDuration(nsToMs(span.duration_ns)) },
                  { label: t("otel.span_id"), value: span.span_id, mono: true },
                  { label: t("otel.parent"), value: parent?.name ?? span.parent_span_id ?? "—" },
                  { label: t("otel.scope"), value: span.scope ?? "—" },
                  ...(span.source
                    ? [{ label: t("otel.source"), value: sourceLabel(span.source) }]
                    : []),
                  {
                    label: t("otel.user"),
                    value: span.user_id ? (
                      <Link
                        to="/$org/$project/$env/users/$userId"
                        params={{ ...params, userId: span.user_id }}
                        className="font-mono text-mono underline-offset-2 hover:underline"
                      >
                        {span.user_id}
                      </Link>
                    ) : (
                      "—"
                    ),
                  },
                  { label: t("otel.distinct_id"), value: span.distinct_id ?? "", mono: true },
                  { label: t("otel.session"), value: span.session_id ?? "", mono: true },
                ]}
              />
              <div className="flex flex-wrap gap-2">
                <Button
                  variant="outline"
                  size="sm"
                  render={
                    <Link
                      to="/$org/$project/$env/logs"
                      params={params}
                      search={{ trace_id: trace.trace_id, span_id: span.span_id } as never}
                    />
                  }
                >
                  <ScrollText aria-hidden />
                  {t("otel.logs_of_span")}
                </Button>
                {aiRequest && (
                  <Button
                    variant="outline"
                    size="sm"
                    render={
                      <Link
                        to="/$org/$project/$env/ai/requests/$requestId"
                        params={{ ...params, requestId: aiRequest }}
                      />
                    }
                  >
                    <Bot aria-hidden />
                    <Mono copy={false}>{aiRequest}</Mono>
                  </Button>
                )}
              </div>
              <AttributesSection title={t("otel.attributes")} attributes={span.attributes} />
              {span.events.length > 0 && (
                <section className="flex flex-col gap-2">
                  <h3 className="text-meta text-muted-foreground">{t("otel.events")}</h3>
                  <ul className="flex flex-col gap-3">
                    {span.events.map((ev, i) => (
                      // biome-ignore lint/suspicious/noArrayIndexKey: events are positional
                      <li key={i} className="flex flex-col gap-1.5">
                        <span className="flex items-baseline justify-between gap-3 text-body">
                          <span className="truncate font-medium">{ev.name}</span>
                          <span className="shrink-0 text-meta text-muted-foreground tabular-nums">
                            +{fmtDuration(nsToMs(ev.offset_ns))}
                          </span>
                        </span>
                        {Object.keys(ev.attributes).length > 0 && (
                          <AttributeList attributes={ev.attributes} label={ev.name} />
                        )}
                      </li>
                    ))}
                  </ul>
                </section>
              )}
              {span.links.length > 0 && (
                <section className="flex flex-col gap-2">
                  <h3 className="text-meta text-muted-foreground">{t("otel.links")}</h3>
                  <JsonInspector value={span.links} label={t("otel.links")} />
                </section>
              )}
              <section className="flex flex-col gap-2">
                <h3 className="text-meta text-muted-foreground">{t("otel.resource")}</h3>
                <JsonInspector value={span.resource} label={t("otel.resource")} expandDepth={0} />
              </section>
            </SheetBody>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}
