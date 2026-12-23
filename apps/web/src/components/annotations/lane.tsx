// Annotations on a time chart (22 §22): moments as hairlines and ranges as faint bands over the plot, and a lane under
// the x axis with an icon per annotation (a count where they would overlap). Hover shows the card, a click pins it.
// Writing starts on the chart: a click on the lane marks a moment, a drag on it (or Shift + drag on the plot) a range,
// `A` the bucket under the keyboard crosshair. The lane keeps its height when empty or turned off, so nothing moves.
//
// Prior art: Grafana draws a region as a band with a handle under the axis; Datadog and Dynatrace group nearby
// markers and list them in one tooltip; TanStack Charts uses a ranged area for intervals.
import { useQuery } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { History, MessageSquarePlus, Plus, RotateCw } from "lucide-react";
import {
  type KeyboardEvent,
  type MouseEvent,
  type ReactNode,
  type PointerEvent as ReactPointerEvent,
  useCallback,
  useMemo,
  useRef,
  useState,
} from "react";
import { type ActionList, type At, ContextMenu } from "@/components/ui/action-menu";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { Tip } from "@/components/ui/tooltip";
import {
  type Annotation,
  type AnnotationPage,
  bucketWidth,
  type Cluster,
  clusterMarks,
  colorVar,
  kindIcon,
  kindLabelKey,
  type PlotGeometry,
  placeMarks,
  queryRange,
  shows,
  snapTo,
} from "@/lib/annotations";
import { useApi } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";
import { cn, popIn } from "@/lib/utils";
import { annotationActions, envBaseOf, useAnnotationOps } from "./actions";
import { AnnotationCard } from "./card";
import { type AnnotationsHere, useAnnotationsHere } from "./context";
import { AnnotationForm } from "./form";
import { plainText } from "./text";

/** The lane's height, and how much of it lies below the axis row it tucks under. */
const LANE_PX = 20;
export const LANE_RESERVED_PX = 14;
/** the gap between a chart's rows, which the lane closes */
const GAP_PX = 8;
/** below this a chart is a miniature: lines and bands only */
const LANE_MIN_CHART_PX = 120;
/** icons are 16 px with a 24 px target: closer ones become a count */
const CLUSTER_PX = 24;
const DRAG_PX = 4;
// 200 rows is the Op's page; five of them are more marks than a chart can show apart
const PAGE = 200;
const MAX_PAGES = 5;

interface Draft {
  from: number;
  to: number | null;
  /** the form is open (else the pointer is still down) */
  done: boolean;
  /** the form is on its way out */
  closing?: boolean;
}

export interface AnnotationLayer {
  /** px the plot gives up for the lane */
  reserved: number;
  /** for the element around the plot and its lane */
  frame: {
    onPointerDownCapture?: (e: ReactPointerEvent) => void;
    onMouseDownCapture?: (e: MouseEvent) => void;
    onClickCapture?: (e: MouseEvent) => void;
    onKeyDown?: (e: KeyboardEvent) => void;
  };
  lane: ReactNode;
  /** the plot's own context menu items at `x` (epoch seconds) */
  actions: (x: number | null) => ActionList;
}

/**
 * The layer of one chart. `geometry` is the drawn plot inside the frame (null until the first draw), `xs` its bucket
 * starts, `crosshair` the bucket under the keyboard or the pointer. Without `<AnnotationsProvider>` it is empty.
 */
export function useAnnotationLayer({
  enabled,
  height,
  geometry: g,
  xs,
  crosshair,
  label,
  timeZone,
}: {
  enabled: boolean;
  height: number;
  geometry: PlotGeometry | null;
  xs: number[];
  crosshair: number | null;
  label: string;
  timeZone?: string;
}): AnnotationLayer {
  const ctx = useAnnotationsHere();
  const here = enabled ? ctx : null;
  const [draft, setDraft] = useState<Draft | null>(null);
  // closing the form by accident (a click outside, Escape) keeps what was typed for the next one
  const typed = useRef("");
  const hasLane = !!here && height >= LANE_MIN_CHART_PX;
  const canWrite = hasLane && here.canWrite && !!g && xs.length > 0;

  /** The time at `px` from the plot's left edge: a bucket's start, or `exact` to the minute (Alt). */
  const timeAt = (px: number, p: PlotGeometry, exact = false) => {
    const s = p.min + Math.max(0, Math.min(1, px / p.width)) * (p.max - p.min);
    if (!exact) return snapTo(xs, s);
    return p.max - p.min > 600 ? Math.round(s / 60) * 60 : s;
  };
  const mark = (x: number | null) => {
    if (!g) return;
    const at = snapTo(xs, x ?? g.max);
    setDraft({ from: at, to: null, done: true });
  };

  /** Follows the pointer from its press: a click is a moment, a drag a range, Escape neither. */
  const press = (e: ReactPointerEvent, left: number) => {
    if (!g || e.button !== 0) return;
    const x0 = e.clientX;
    const from = timeAt(x0 - left, g, e.altKey);
    let next: Draft = { from, to: null, done: false };
    setDraft(next);
    const move = (ev: PointerEvent) => {
      const to = timeAt(ev.clientX - left, g, ev.altKey);
      next =
        Math.abs(ev.clientX - x0) < DRAG_PX || to === from
          ? { from, to: null, done: false }
          : { from: Math.min(from, to), to: Math.max(from, to), done: false };
      setDraft(next);
    };
    const stop = () => {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
      window.removeEventListener("pointercancel", cancel);
      window.removeEventListener("keydown", key, true);
    };
    const up = () => {
      stop();
      setDraft({ ...next, done: true });
    };
    const cancel = () => {
      stop();
      setDraft(null);
    };
    const key = (ev: globalThis.KeyboardEvent) => {
      if (ev.key !== "Escape") return;
      ev.preventDefault();
      ev.stopPropagation();
      cancel();
    };
    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
    window.addEventListener("pointercancel", cancel);
    window.addEventListener("keydown", key, true);
  };

  /** Shift with the pointer on the plot itself (uPlot's own drag zooms). */
  const onPlot = (e: MouseEvent) =>
    canWrite && e.shiftKey && !!(e.target as HTMLElement).closest?.(".u-over");

  return {
    reserved: hasLane ? LANE_RESERVED_PX : 0,
    frame: canWrite
      ? {
          onPointerDownCapture: (e) => {
            const over = (e.target as HTMLElement).closest?.(".u-over");
            if (onPlot(e) && over) press(e, over.getBoundingClientRect().left);
          },
          onMouseDownCapture: (e) => {
            if (!onPlot(e)) return;
            e.stopPropagation();
            // no text selection while dragging
            e.preventDefault();
          },
          onClickCapture: (e) => {
            if (onPlot(e)) e.stopPropagation();
          },
          onKeyDown: (e) => {
            // the form and the cards bubble here through React
            if (!e.currentTarget.contains(e.target as Node)) return;
            if (e.key.toLowerCase() !== "a" || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey)
              return;
            e.preventDefault();
            e.stopPropagation();
            mark(crosshair);
          },
        }
      : {},
    // before the first draw the lane's place is held
    lane:
      here &&
      (!g || xs.length === 0 ? (
        hasLane && <div style={{ height: LANE_RESERVED_PX, marginTop: -GAP_PX }} />
      ) : (
        <Lane
          here={here}
          g={g}
          xs={xs}
          label={label}
          timeZone={timeZone}
          lane={hasLane}
          draft={draft}
          setDraft={setDraft}
          typed={typed}
          press={canWrite ? press : undefined}
          timeAt={(px) => timeAt(px, g)}
          mark={mark}
        />
      )),
    actions: (x) => [
      canWrite && {
        id: "annotate",
        label: t(x === null ? "ann.add" : "ann.add_here"),
        icon: <MessageSquarePlus aria-hidden />,
        shortcut: "A",
        onSelect: () => mark(x),
      },
    ],
  };
}

/** The annotations of a chart from `from` to `to` that its toggle and place let in. */
function useMarks(here: AnnotationsHere, from: string, to: string) {
  const api = useApi();
  const { shown, dashboardId, insightId } = here;
  const input = {
    project_id: here.project.id,
    env_id: here.env.id,
    from,
    to,
    ...(typeof shown === "object" ? { kinds: shown } : {}),
  };
  const q = useQuery({
    queryKey: ["annotations.list", input, "chart"],
    queryFn: async ({ signal }) => {
      const rows: Annotation[] = [];
      let after: string | undefined;
      for (let i = 0; i < MAX_PAGES; i++) {
        const page = await api.op<AnnotationPage>(
          "annotations.list",
          { ...input, limit: PAGE, ...(after ? { after } : {}) },
          { signal },
        );
        rows.push(...page.annotations);
        after = page.next ?? undefined;
        if (!after) break;
      }
      return { rows, more: !!after };
    },
    enabled: shown !== "off",
    placeholderData: (prev) => prev,
    staleTime: 30_000,
    // a chart that reaches the present picks up new deploys and incidents by itself
    refetchInterval: Date.parse(to) >= Date.now() ? 60_000 : false,
  });
  const rows = useMemo(
    () =>
      (shown === "off" ? [] : (q.data?.rows ?? [])).filter(
        (a) =>
          shows(shown, a.kind) &&
          (a.scope === "project" ||
            a.scope_id === (a.scope === "dashboard" ? dashboardId : insightId)),
      ),
    [q.data, shown, dashboardId, insightId],
  );
  const more = shown !== "off" && !!q.data?.more;
  return {
    rows,
    more,
    error: q.isError && !q.data ? q.error : null,
    retry: () => void q.refetch(),
  };
}

function Lane({
  here,
  g,
  xs,
  label,
  timeZone,
  lane,
  draft,
  setDraft,
  typed,
  press,
  timeAt,
  mark,
}: {
  here: AnnotationsHere;
  g: PlotGeometry;
  xs: number[];
  label: string;
  timeZone?: string;
  lane: boolean;
  draft: Draft | null;
  setDraft: (d: Draft | null) => void;
  typed: { current: string };
  press?: (e: ReactPointerEvent, left: number) => void;
  timeAt: (px: number) => number;
  mark: (x: number | null) => void;
}) {
  const ops = useAnnotationOps();
  const box = useRef<HTMLDivElement>(null);
  const [ghost, setGhost] = useState<number | null>(null);
  const [hot, setHot] = useState<string | null>(null);
  const [active, setActive] = useState(0);
  const anchor = useRef<HTMLSpanElement>(null);
  const bucket = bucketWidth(xs);
  const { from, to } = queryRange(xs[0] ?? g.min, xs[xs.length - 1] ?? g.max, bucket);
  const { rows, more, error, retry } = useMarks(here, from, to);
  const marks = useMemo(() => placeMarks(rows, g, bucket), [rows, g, bucket]);
  const clusters = useMemo(() => clusterMarks(marks, CLUSTER_PX), [marks]);
  const byKey = new Map(clusters.map((c) => [c.key, c]));
  const px = (s: number) => ((s - g.min) / (g.max - g.min)) * g.width;
  const onHot = useCallback(
    (key: string, on: boolean) => setHot((h) => (on ? key : h === key ? null : h)),
    [],
  );
  const hotIds = new Set(hot ? byKey.get(hot)?.marks.map((m) => m.annotation.id) : []);

  const roving = (e: KeyboardEvent) => {
    const steps: Record<string, number> = {
      ArrowRight: active + 1,
      ArrowLeft: active - 1,
      Home: 0,
      End: clusters.length - 1,
    };
    if (!(e.key in steps) || !e.currentTarget.contains(e.target as Node)) return;
    e.preventDefault();
    const next = Math.max(0, Math.min(clusters.length - 1, steps[e.key]));
    setActive(next);
    box.current?.querySelectorAll<HTMLElement>("[data-annotation]")[next]?.focus();
  };
  const actions = ({ target, x }: At): ActionList => {
    const c = byKey.get(target.closest("[data-annotation]")?.getAttribute("data-annotation") ?? "");
    if (c?.marks.length === 1) return annotationActions(c.marks[0].annotation, here, ops);
    if (c)
      return c.marks.slice(0, 8).map((m) => {
        const Icon = kindIcon(m.annotation.kind);
        return {
          id: m.annotation.id,
          label: plainText(m.annotation.text).slice(0, 60),
          icon: <Icon aria-hidden />,
          items: annotationActions(m.annotation, here, ops),
        };
      });
    const left = box.current?.getBoundingClientRect().left ?? 0;
    return [
      !!press && {
        id: "annotate",
        label: t("ann.add_here"),
        icon: <MessageSquarePlus aria-hidden />,
        onSelect: () => mark(timeAt(x - left - g.left)),
      },
    ];
  };

  const close = () => draft && setDraft({ ...draft, closing: true });
  const draftX = draft ? px(draft.from) : 0;
  const draftEnd = draft?.to != null ? px(draft.to) : null;
  const iso = (s: number) => new Date(s * 1000).toISOString();
  return (
    <ContextMenu
      ref={box}
      actions={actions}
      className="relative"
      style={{
        height: lane ? LANE_PX : 0,
        marginTop: (lane ? LANE_RESERVED_PX - LANE_PX : 0) - GAP_PX,
      }}
      data-slot="annotation-lane"
    >
      {/* over the plot: seen, never in the way of the pointer */}
      <div
        aria-hidden
        className="pointer-events-none absolute"
        style={{ left: g.left, width: g.width, bottom: "100%", height: 0 }}
      >
        <Plot g={g} lane={lane}>
          {marks.map(({ annotation: a, x, end }) => (
            <Marker
              key={a.id}
              x={x}
              end={end}
              open={a.open}
              color={colorVar(a.color)}
              hot={hotIds.has(a.id)}
            />
          ))}
          {ghost !== null && !draft && <Marker x={ghost} color="var(--muted-foreground)" />}
          {draft && <Marker x={draftX} end={draftEnd ?? undefined} color="var(--primary)" hot />}
        </Plot>
      </div>
      {lane && (
        <div
          role="toolbar"
          aria-label={t("ann.lane", { label })}
          className="absolute inset-y-0 touch-pan-y"
          style={{ left: g.left, width: g.width }}
          onKeyDown={roving}
          onPointerMove={(e) => {
            if (!press || e.pointerType !== "mouse") return;
            const r = e.currentTarget.getBoundingClientRect();
            setGhost(e.target === e.currentTarget ? e.clientX - r.left : null);
          }}
          onPointerLeave={() => setGhost(null)}
          onPointerDown={(e) => {
            if (!press || e.target !== e.currentTarget) return;
            setGhost(null);
            press(e, e.currentTarget.getBoundingClientRect().left);
          }}
        >
          {marks.map(
            ({ annotation: a, x, end }) =>
              end !== undefined && (
                <span
                  key={a.id}
                  aria-hidden
                  className={cn(
                    "pointer-events-none absolute top-[9px] h-0.5 rounded-full transition-opacity duration-150",
                    hotIds.has(a.id) ? "opacity-100" : "opacity-45",
                  )}
                  style={{ left: x, width: Math.max(2, end - x), background: colorVar(a.color) }}
                />
              ),
          )}
          {clusters.map((c, i) => (
            <ClusterButton
              key={c.key}
              c={c}
              here={here}
              ops={ops}
              timeZone={timeZone}
              tabIndex={i === Math.min(active, clusters.length - 1) ? 0 : -1}
              onFocus={() => setActive(i)}
              onHot={onHot}
            />
          ))}
          {ghost !== null && !draft && (
            <span
              aria-hidden
              className="pointer-events-none absolute top-0.5 -ms-2 flex size-4 items-center justify-center rounded-full bg-muted text-muted-foreground"
              style={{ left: ghost }}
            >
              <Plus className="size-3" />
            </span>
          )}
          {draft && (
            <span
              ref={anchor}
              aria-hidden
              className={cn(
                "pointer-events-none absolute top-0.5 flex h-4 min-w-4 items-center justify-center rounded-full bg-primary text-primary-foreground",
                popIn,
                draft.closing && "scale-50 opacity-0",
                draftEnd === null && "-ms-2",
              )}
              style={{
                left: draftX,
                width: draftEnd === null ? 16 : Math.max(16, draftEnd - draftX),
              }}
            >
              <Plus className="size-3" />
            </span>
          )}
          {more && (
            // in the axis gutter: covers no mark, moves nothing
            <Tip label={t("ann.truncated", { n: formatNumber(MAX_PAGES * PAGE) })}>
              <Link
                to={`${envBaseOf(here)}/annotations` as "/"}
                aria-label={t("ann.truncated", { n: formatNumber(MAX_PAGES * PAGE) })}
                className={cn(
                  "press absolute end-full top-0.5 me-1 flex size-4 items-center justify-center rounded-full text-muted-foreground outline-none after:absolute after:-inset-1 hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring",
                  popIn,
                )}
              >
                <History aria-hidden className="size-3" />
              </Link>
            </Tip>
          )}
          {error && (
            <Tip label={t("ann.load_failed", { error: errorMessage(error) })}>
              <button
                type="button"
                aria-label={t("ann.load_failed", { error: errorMessage(error) })}
                className="press absolute start-0 top-0.5 flex size-4 items-center justify-center rounded-full text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                onClick={retry}
              >
                <RotateCw aria-hidden className="size-3" />
              </button>
            </Tip>
          )}
        </div>
      )}
      <Popover
        open={!!draft?.done && !draft.closing}
        onOpenChange={(open) => !open && close()}
        onOpenChangeComplete={(open) => !open && setDraft(null)}
      >
        <PopoverPopup anchor={anchor} side="bottom" sideOffset={6} className="w-72">
          {draft && (
            <AnnotationForm
              here={here}
              of={{
                text: typed.current,
                starts_at: iso(draft.from),
                ends_at: draft.to === null ? null : iso(draft.to),
              }}
              onText={(text) => {
                typed.current = text;
              }}
              onDone={(saved) => {
                if (saved) typed.current = "";
                close();
              }}
            />
          )}
        </PopoverPopup>
      </Popover>
    </ContextMenu>
  );
}

/** The plot's own box, above the lane and the axis row. */
function Plot({ g, lane, children }: { g: PlotGeometry; lane: boolean; children: ReactNode }) {
  return (
    <div
      className="absolute inset-x-0"
      style={{ bottom: g.below - (lane ? LANE_PX - LANE_RESERVED_PX : 0), height: g.height }}
    >
      {children}
    </div>
  );
}

function Marker({
  x,
  end,
  open,
  color,
  hot = false,
}: {
  x: number;
  end?: number;
  open?: boolean;
  color: string;
  hot?: boolean;
}) {
  return (
    <span
      className={cn(
        "absolute inset-y-0 border-s transition-opacity duration-150",
        end !== undefined && !open && "border-e",
        hot ? "opacity-100" : "opacity-60",
      )}
      style={{
        left: x,
        width: end === undefined ? 0 : Math.max(1, end - x),
        borderColor: color,
        // an edge in the card's color: a line over a bar of its own color still shows
        boxShadow: "-1px 0 var(--card), 1px 0 var(--card)",
        background:
          end === undefined
            ? undefined
            : `color-mix(in oklab, ${color} ${hot ? 20 : 12}%, transparent)`,
      }}
    />
  );
}

function ClusterButton({
  c,
  here,
  ops,
  timeZone,
  tabIndex,
  onFocus,
  onHot,
}: {
  c: Cluster;
  here: AnnotationsHere;
  ops: ReturnType<typeof useAnnotationOps>;
  timeZone?: string;
  tabIndex: number;
  onFocus: () => void;
  onHot: (key: string, on: boolean) => void;
}) {
  const [open, setOpen] = useState(false);
  const list = c.marks.map((m) => m.annotation);
  const [a] = list;
  const Icon = kindIcon(a.kind);
  // one color when they agree, else neutral: a count of mixed kinds is nobody's color
  const color = list.every((x) => x.color === a.color) ? colorVar(a.color) : "var(--foreground)";
  const change = (o: boolean) => {
    setOpen(o);
    onHot(c.key, o);
  };
  return (
    <Popover open={open} onOpenChange={change}>
      <PopoverTrigger
        openOnHover
        delay={80}
        closeDelay={150}
        data-annotation={c.key}
        tabIndex={tabIndex}
        onFocus={onFocus}
        aria-label={
          list.length > 1
            ? t("ann.count", { n: list.length })
            : `${t(kindLabelKey(a.kind))}: ${plainText(a.text)}`
        }
        className={cn(
          "press absolute top-0.5 flex h-4 min-w-4 -translate-x-1/2 items-center justify-center rounded-full px-0.5 font-medium text-[10px] tabular-nums leading-none outline-none ring-1 ring-card after:absolute after:-inset-1 focus-visible:ring-2 focus-visible:ring-ring [--press:0.88]",
          popIn,
        )}
        style={{
          left: c.x,
          color,
          background: `color-mix(in oklab, ${color} ${open ? 32 : 18}%, var(--card))`,
        }}
      >
        {list.length > 1 ? list.length : <Icon aria-hidden className="size-2.5" />}
      </PopoverTrigger>
      <PopoverPopup side="top" sideOffset={6} className="w-72">
        <AnnotationCard
          list={list}
          here={here}
          ops={ops}
          timeZone={timeZone}
          onLeave={() => change(false)}
        />
      </PopoverPopup>
    </Popover>
  );
}
