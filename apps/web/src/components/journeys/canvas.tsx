// The journey builder's free canvas (05 §11.9, R-28) on @xyflow/react: nodes sit where members put them (positions
// saved per node as `canvas: {x, y}`), ports are wired by hand, the palette grows from the "+" button, from `/` or
// from an edge dragged into empty space, and "Tidy up" lays the graph out once, as one undoable step. Validation
// issues sit on the nodes and ports they concern (unwired ports are drawn open); live stats and a test run's trace
// overlay the nodes. Keyboard (when the canvas has focus): arrows move the selection, Enter opens its settings,
// Delete removes, Mod+C/V/D copy, paste and duplicate, Mod+Z / Mod+Shift+Z undo and redo, Mod+A selects all,
// `/` opens the palette and F fits the view.
import {
  Background,
  BackgroundVariant,
  type Edge,
  Handle,
  type Node,
  type NodeChange,
  type NodeProps,
  type OnConnectEnd,
  Position,
  ReactFlow,
  ReactFlowProvider,
  useReactFlow,
} from "@xyflow/react";
import "@xyflow/react/dist/base.css";
import "./canvas.css";
import {
  BarChart3,
  CircleAlert,
  Maximize,
  Minus,
  Play,
  Plus,
  Redo2,
  Undo2,
  Workflow,
} from "lucide-react";
import { createContext, memo, useCallback, useContext, useMemo, useRef, useState } from "react";
import type { CustomNodeType } from "@/components/journeys/custom-node-form";
import type { TraceEntry } from "@/components/journeys/execution-view";
import {
  DRAG_TYPE,
  Palette,
  type PaletteItem,
  TypeIcon,
  typeName,
} from "@/components/journeys/palette";
import { Button } from "@/components/ui/button";
import { Popover, PopoverPopup } from "@/components/ui/popover";
import { Tip } from "@/components/ui/tooltip";
import { formatNumber, t } from "@/lib/i18n";
import {
  addNode,
  connect,
  copyNodes,
  customDef,
  edgesOf,
  freeSpot,
  type Issue,
  issuePort,
  type JNode,
  type JourneyGraph,
  moveNodes,
  type NodeStats,
  type NodeTypeDef,
  nodeSize,
  type Port,
  pasteNodes,
  portsOf,
  removeNodes,
  type Stats,
  summary,
  TRIGGER,
  targetOf,
  tidy,
  triggerSummary,
} from "@/lib/journeys";
import { cn } from "@/lib/utils";

/** What a canvas edit does to history: a new undo step, a live change (drag), or a checkpoint before a drag. */
export type ChangeKind = "step" | "live";

export interface CanvasProps {
  graph: JourneyGraph;
  defs: NodeTypeDef[];
  readOnly?: boolean;
  onChange: (next: JourneyGraph, kind?: ChangeKind) => void;
  /** pushes the current graph as an undo step without changing it (a drag starts) */
  onCheckpoint: () => void;
  onUndo: () => void;
  onRedo: () => void;
  canUndo: boolean;
  canRedo: boolean;
  selected: string[];
  onSelect: (ids: string[]) => void;
  /** open a node's settings (the trigger card is `$trigger`) */
  onOpen: (id: string) => void;
  errors?: Issue[];
  warnings?: Issue[];
  stats?: Stats | null;
  showStats?: boolean;
  onToggleStats?: () => void;
  /** a test run's node runs (execution highlight) */
  trace?: TraceEntry[] | null;
}

interface CardData extends Record<string, unknown> {
  id: string;
  node: JNode | null;
  title: string;
  line: string;
  def?: CustomNodeType;
  ports: Port[];
  wired: Set<string>;
  badPorts: Set<string>;
  issues: Issue[];
  warnings: Issue[];
  stats?: NodeStats;
  runs?: TraceEntry[];
}

type Card = Node<CardData, "card">;

// survives navigating between journeys (paste into another journey)
let clipboard: Record<string, JNode> | null = null;

const Ctx = createContext<{ showStats: boolean }>({ showStats: false });

export function JourneyCanvas(props: CanvasProps) {
  return (
    <ReactFlowProvider>
      <Inner {...props} />
    </ReactFlowProvider>
  );
}

const nodeTypes = { card: memo(CardNode) };

function Inner(p: CanvasProps) {
  const { graph: g, defs } = p;
  const rf = useReactFlow();
  const wrap = useRef<HTMLDivElement>(null);
  const plus = useRef<HTMLButtonElement>(null);
  const [palette, setPalette] = useState<{
    at?: { x: number; y: number };
    screen?: { x: number; y: number };
    from?: { node: string; port: string };
  } | null>(null);
  const [edgeSel, setEdgeSel] = useState<string[]>([]);
  // handed back with each rebuilt node: React Flow hides a card without its size, so every selection would blink
  const [sizes, setSizes] = useState<Record<string, { width: number; height: number }>>({});
  const selected = useMemo(() => new Set(p.selected), [p.selected]);

  const errorsBy = useMemo(() => group(p.errors), [p.errors]);
  const warningsBy = useMemo(() => group(p.warnings), [p.warnings]);
  const runsBy = useMemo(() => {
    const m = new Map<string, TraceEntry[]>();
    for (const r of p.trace ?? []) m.set(r.node, [...(m.get(r.node) ?? []), r]);
    return m;
  }, [p.trace]);

  const edges = useMemo(() => edgesOf(g, defs), [g, defs]);
  const nodes = useMemo<Card[]>(() => {
    const wired = new Map<string, Set<string>>();
    for (const e of edges)
      wired.set(e.source, (wired.get(e.source) ?? new Set()).add(e.sourceHandle));
    const bad = (id: string, n: JNode | null) =>
      new Set(
        (errorsBy.get(id) ?? [])
          .map((i) => issuePort(n, i.field, defs))
          .filter((x): x is string => !!x),
      );
    const triggerTitle = t(
      `journeys.trigger_${String(g.trigger?.type ?? "api")}` as "journeys.trigger_api",
    );
    const trig: Card = {
      id: TRIGGER,
      type: "card",
      ariaLabel: triggerTitle,
      position: g.canvas?.trigger ?? { x: 0, y: 0 },
      measured: sizes[TRIGGER],
      selected: selected.has(TRIGGER),
      deletable: false,
      data: {
        id: TRIGGER,
        node: null,
        title: triggerTitle,
        line: triggerSummary(g.trigger),
        ports: [{ id: "start", label: null, stat: null }],
        wired: wired.get(TRIGGER) ?? new Set(),
        badPorts: bad(TRIGGER, null),
        issues: errorsBy.get(TRIGGER) ?? [],
        warnings: warningsBy.get(TRIGGER) ?? [],
      },
    };
    return [
      trig,
      ...Object.entries(g.nodes).map(([id, n], i) => ({
        id,
        type: "card" as const,
        ariaLabel: `${typeName(n.type, defs, n.node)} ${id}`,
        position: n.canvas ?? { x: 320 * (i + 1), y: 0 },
        measured: sizes[id],
        selected: selected.has(id),
        data: {
          id,
          node: n,
          title: typeName(n.type, defs, n.node),
          line: summary(n, defs),
          def: customDef(n, defs),
          ports: portsOf(n, defs),
          wired: wired.get(id) ?? new Set<string>(),
          badPorts: bad(id, n),
          issues: errorsBy.get(id) ?? [],
          warnings: warningsBy.get(id) ?? [],
          stats: p.stats?.nodes?.[id],
          runs: runsBy.get(id),
        },
      })),
    ];
  }, [g, defs, edges, selected, sizes, errorsBy, warningsBy, runsBy, p.stats]);

  const rfEdges = useMemo<Edge[]>(
    () =>
      edges.map((e) => ({
        ...e,
        selected: edgeSel.includes(e.id),
        className: cn(
          "journey-edge",
          p.trace && runsBy.has(e.source) && runsBy.has(e.target) && "journey-edge-ran",
        ),
      })),
    [edges, edgeSel, p.trace, runsBy],
  );

  const onNodesChange = useCallback(
    (changes: NodeChange<Card>[]) => {
      const at: Record<string, { x: number; y: number }> = {};
      const measured: typeof sizes = {};
      let sel: Set<string> | null = null;
      for (const c of changes) {
        if (c.type === "dimensions" && c.dimensions) measured[c.id] = c.dimensions;
        if (c.type === "position" && c.position && !p.readOnly) at[c.id] = c.position;
        if (c.type === "select") {
          sel ??= new Set(p.selected);
          if (c.selected) sel.add(c.id);
          else sel.delete(c.id);
        }
      }
      if (Object.keys(measured).length) setSizes((prev) => ({ ...prev, ...measured }));
      if (Object.keys(at).length) p.onChange(moveNodes(g, at), "live");
      if (sel) p.onSelect([...sel]);
    },
    [g, p],
  );

  const add = useCallback(
    (item: PaletteItem) => {
      if (p.readOnly) return;
      const where = palette?.at ?? centerOrBeside();
      const from = palette?.from ?? besideFrom();
      const { graph, id } = addNode(g, item.type, where, item.def, from);
      p.onChange(graph);
      p.onSelect([id]);
      setPalette(null);
      wrap.current?.focus();

      // right of the one selected node, wired from its first open port; else the viewport center
      function besideFrom() {
        if (palette || p.selected.length !== 1) return undefined;
        const src = p.selected[0];
        const n = src === TRIGGER ? null : g.nodes[src];
        if (src === TRIGGER) return g.start ? undefined : { node: TRIGGER, port: "start" };
        const open = n && portsOf(n, defs).find((q) => !targetOf(n, q.id));
        return open ? { node: src, port: open.id } : undefined;
      }
      function centerOrBeside() {
        if (p.selected.length === 1) {
          const src = p.selected[0];
          const pos = src === TRIGGER ? g.canvas?.trigger : g.nodes[src]?.canvas;
          if (pos) return { x: pos.x + 320, y: pos.y };
        }
        const r = wrap.current?.getBoundingClientRect();
        if (!r) return freeSpot(g);
        const c = rf.screenToFlowPosition({ x: r.left + r.width / 2, y: r.top + r.height / 2 });
        return { x: c.x - 124, y: c.y - 32 };
      }
    },
    [g, p, palette, rf, defs],
  );

  const onConnectEnd: OnConnectEnd = useCallback(
    (e, s) => {
      if (p.readOnly || s.isValid || s.toNode || !s.fromNode || s.fromHandle?.type !== "source")
        return;
      const pt = "changedTouches" in e ? e.changedTouches[0] : e;
      setPalette({
        screen: { x: pt.clientX, y: pt.clientY },
        at: rf.screenToFlowPosition({ x: pt.clientX, y: pt.clientY }),
        from: { node: s.fromNode.id, port: s.fromHandle.id ?? "next" },
      });
    },
    [p.readOnly, rf],
  );

  const removeSelected = () => {
    if (p.readOnly) return;
    let next = removeNodes(g, p.selected, defs);
    for (const id of edgeSel) {
      const e = edges.find((x) => x.id === id);
      if (e) next = connect(next, e.source, e.sourceHandle, null);
    }
    if (next !== g) p.onChange(next);
    p.onSelect([]);
    setEdgeSel([]);
  };
  const paste = (offset: { x: number; y: number }, clip = clipboard) => {
    if (!clip || p.readOnly) return;
    const r = pasteNodes(g, clip, offset, defs);
    p.onChange(r.graph);
    p.onSelect(r.ids);
  };
  const move = (dx: number, dy: number) => {
    const at: Record<string, { x: number; y: number }> = {};
    for (const id of p.selected) {
      const pos = id === TRIGGER ? g.canvas?.trigger : g.nodes[id]?.canvas;
      if (pos) at[id] = { x: pos.x + dx, y: pos.y + dy };
    }
    if (Object.keys(at).length) p.onChange(moveNodes(g, at));
  };

  const onKeyDown = (e: React.KeyboardEvent) => {
    const el = e.target as HTMLElement;
    if (el.closest("input,textarea,select,[contenteditable=true]")) return;
    const mod = e.metaKey || e.ctrlKey;
    const k = e.key.toLowerCase();
    const run = (f: () => void) => {
      e.preventDefault();
      e.stopPropagation();
      f();
    };
    if (mod && k === "z") return run(e.shiftKey ? p.onRedo : p.onUndo);
    if (mod && k === "y") return run(p.onRedo);
    if (mod && k === "a") return run(() => p.onSelect([TRIGGER, ...Object.keys(g.nodes)]));
    if (mod && k === "c" && p.selected.length)
      return run(() => {
        clipboard = copyNodes(g, p.selected, defs);
      });
    if (mod && k === "v" && clipboard) return run(() => paste({ x: 40, y: 40 }));
    if (mod && k === "d" && p.selected.length)
      return run(() => paste({ x: 40, y: 40 }, copyNodes(g, p.selected, defs)));
    if (mod || e.altKey) return;
    if (e.key === "Delete" || e.key === "Backspace") return run(removeSelected);
    if (e.key === "Enter" && p.selected.length === 1) return run(() => p.onOpen(p.selected[0]));
    if (e.key === "/" && !p.readOnly) return run(() => setPalette({}));
    if (k === "f") return run(() => rf.fitView({ padding: 0.2, duration: 0 }));
    const step = e.shiftKey ? 40 : 8;
    const arrows: Record<string, [number, number]> = {
      ArrowLeft: [-step, 0],
      ArrowRight: [step, 0],
      ArrowUp: [0, -step],
      ArrowDown: [0, step],
    };
    if (arrows[e.key] && p.selected.length && !p.readOnly) return run(() => move(...arrows[e.key]));
  };

  const nErrors = p.errors?.length ?? 0;
  const anchor = palette?.screen
    ? {
        getBoundingClientRect: () =>
          DOMRect.fromRect({ x: palette.screen?.x, y: palette.screen?.y, width: 0, height: 0 }),
      }
    : plus;

  return (
    <Ctx.Provider value={{ showStats: !!p.showStats && !!p.stats }}>
      <div
        ref={wrap}
        // biome-ignore lint/a11y/noNoninteractiveTabindex: the canvas takes focus so its shortcuts apply only there
        tabIndex={0}
        role="application"
        aria-label={t("journeys.canvas")}
        aria-roledescription={t("journeys.canvas")}
        onKeyDownCapture={onKeyDown}
        onDragOver={(e) => {
          if (e.dataTransfer.types.includes(DRAG_TYPE)) {
            e.preventDefault();
            e.dataTransfer.dropEffect = "copy";
          }
        }}
        onDrop={(e) => {
          const v = e.dataTransfer.getData(DRAG_TYPE);
          if (!v || p.readOnly) return;
          e.preventDefault();
          const type = v.startsWith("custom:") ? "custom" : v;
          const def = defs.find(
            (d): d is CustomNodeType => d.custom === true && `custom:${d.node}` === v,
          );
          const at = rf.screenToFlowPosition({ x: e.clientX, y: e.clientY });
          const { graph, id } = addNode(g, type, { x: at.x - 124, y: at.y - 20 }, def);
          p.onChange(graph);
          p.onSelect([id]);
        }}
        className="journey-canvas relative size-full min-h-0 outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
      >
        <ReactFlow<Card, Edge>
          nodes={nodes}
          edges={rfEdges}
          nodeTypes={nodeTypes}
          onNodesChange={onNodesChange}
          onEdgesChange={(cs) => {
            const sel = new Set(edgeSel);
            for (const c of cs)
              if (c.type === "select") c.selected ? sel.add(c.id) : sel.delete(c.id);
            setEdgeSel([...sel]);
          }}
          onConnect={(c) =>
            !p.readOnly &&
            c.sourceHandle &&
            p.onChange(connect(g, c.source, c.sourceHandle, c.target))
          }
          onConnectEnd={onConnectEnd}
          isValidConnection={(c) => c.source !== c.target && c.target !== TRIGGER}
          onNodeDragStart={() => p.onCheckpoint()}
          onNodeDoubleClick={(_e, n) => p.onOpen(n.id)}
          onPaneClick={() => {
            p.onSelect([]);
            setEdgeSel([]);
          }}
          nodesDraggable={!p.readOnly}
          nodesConnectable={!p.readOnly}
          edgesReconnectable={false}
          deleteKeyCode={null}
          selectionKeyCode="Shift"
          multiSelectionKeyCode={["Meta", "Control"]}
          disableKeyboardA11y
          fitView
          fitViewOptions={{ padding: 0.2, maxZoom: 1, minZoom: 0.7 }}
          minZoom={0.2}
          maxZoom={2}
          proOptions={{ hideAttribution: true }}
        >
          <Background variant={BackgroundVariant.Dots} gap={16} size={1} />
        </ReactFlow>

        <div
          role="toolbar"
          aria-label={t("journeys.toolbar")}
          className="absolute start-3 top-3 z-10 flex items-center gap-0.5 rounded-lg border border-popover-border bg-popover p-1"
        >
          {!p.readOnly && (
            <Button
              ref={plus}
              size="icon-sm"
              variant="ghost"
              aria-label={t("journeys.add_node")}
              shortcut="journey:palette"
              onClick={() => setPalette({})}
            >
              <Plus />
            </Button>
          )}
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("journeys.undo")}
            shortcut="journey:undo"
            disabled={!p.canUndo || p.readOnly}
            onClick={p.onUndo}
          >
            <Undo2 />
          </Button>
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("journeys.redo")}
            shortcut="journey:redo"
            disabled={!p.canRedo || p.readOnly}
            onClick={p.onRedo}
          >
            <Redo2 />
          </Button>
          {!p.readOnly && (
            <Button
              size="sm"
              variant="ghost"
              className="px-2"
              onClick={() => {
                p.onChange(tidy(g, defs));
                requestAnimationFrame(() => rf.fitView({ padding: 0.2, duration: 0 }));
              }}
            >
              <Workflow aria-hidden />
              {t("journeys.tidy")}
            </Button>
          )}
          {p.onToggleStats && (
            <Button
              size="icon-sm"
              variant="ghost"
              aria-label={t("journeys.stats_overlay")}
              aria-pressed={!!p.showStats}
              className={cn(p.showStats && "bg-accent text-foreground")}
              onClick={p.onToggleStats}
            >
              <BarChart3 />
            </Button>
          )}
        </div>

        <div className="absolute end-3 top-3 z-10 flex items-center gap-0.5 rounded-lg border border-popover-border bg-popover p-1">
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("journeys.zoom_out")}
            onClick={() => rf.zoomOut({ duration: 0 })}
          >
            <Minus />
          </Button>
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("journeys.zoom_in")}
            onClick={() => rf.zoomIn({ duration: 0 })}
          >
            <Plus />
          </Button>
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("journeys.fit")}
            shortcut="journey:fit"
            onClick={() => rf.fitView({ padding: 0.2, duration: 0 })}
          >
            <Maximize />
          </Button>
        </div>

        {nErrors > 0 && (
          <Problems
            errors={p.errors ?? []}
            onPick={(id) => {
              p.onSelect([id]);
              const pos = id === TRIGGER ? g.canvas?.trigger : g.nodes[id]?.canvas;
              if (pos) rf.setCenter(pos.x + 124, pos.y + 40, { zoom: rf.getZoom(), duration: 0 });
            }}
          />
        )}

        <Popover open={!!palette} onOpenChange={(o) => !o && setPalette(null)}>
          <PopoverPopup
            anchor={anchor}
            side="bottom"
            align="start"
            className="[--viewport-inline-padding:--spacing(2)] [&_[data-slot=popover-viewport]]:py-2"
          >
            <Palette defs={defs} onPick={add} />
          </PopoverPopup>
        </Popover>
      </div>
    </Ctx.Provider>
  );
}

function group(list: Issue[] | undefined) {
  const out = new Map<string, Issue[]>();
  for (const i of list ?? []) {
    const k = i.node ?? TRIGGER;
    out.set(k, [...(out.get(k) ?? []), i]);
  }
  return out;
}

/** The validation problems pill: count, then the list; picking one selects and centers its node. */
function Problems({ errors, onPick }: { errors: Issue[]; onPick: (node: string) => void }) {
  const [open, setOpen] = useState(false);
  const btn = useRef<HTMLButtonElement>(null);
  return (
    <>
      <Button
        ref={btn}
        size="sm"
        variant="outline"
        className="absolute start-3 bottom-3 z-10 bg-popover text-destructive-foreground"
        onClick={() => setOpen(true)}
      >
        <CircleAlert aria-hidden />
        {t(errors.length === 1 ? "journeys.problems_one" : "journeys.problems", {
          n: errors.length,
        })}
      </Button>
      <Popover open={open} onOpenChange={setOpen}>
        <PopoverPopup anchor={btn} side="top" align="start" className="w-96">
          <ul aria-label={t("journeys.problems_list")} className="-mx-2 flex flex-col">
            {errors.map((e, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: issues are positional
              <li key={i}>
                <button
                  type="button"
                  className="flex w-full min-w-0 items-baseline gap-2 rounded-md px-2 py-1 text-start text-body hover:bg-accent"
                  onClick={() => {
                    setOpen(false);
                    onPick(e.node ?? TRIGGER);
                  }}
                >
                  <span className="shrink-0 font-mono text-meta text-muted-foreground">
                    {e.node ?? t("journeys.journey_level")}
                  </span>
                  <span className="min-w-0 flex-1">
                    {e.field && <span className="font-mono text-meta">{e.field}: </span>}
                    {e.message}
                  </span>
                </button>
              </li>
            ))}
          </ul>
        </PopoverPopup>
      </Popover>
    </>
  );
}

function CardNode({ data: d, selected }: NodeProps<Card>) {
  const { showStats } = useContext(Ctx);
  const trigger = d.id === TRIGGER;
  const size = nodeSize(d.node, d.def ? [d.def] : []);
  const single = d.ports.length === 1 && d.ports[0].label === null;
  const err = d.issues.length > 0;
  const lastRun = d.runs?.at(-1);
  const st = d.stats;
  return (
    <div
      data-node={d.id}
      style={{ width: size.width }}
      className={cn(
        "journey-card relative flex flex-col rounded-lg border bg-background text-body",
        selected && "border-foreground/60 ring-1 ring-foreground/60",
        err && "border-destructive/70",
        err && selected && "ring-destructive/70",
        lastRun?.status === "error" && "border-destructive/70",
      )}
    >
      {showStats && st && (
        <div className="absolute -top-6 start-0 flex items-center gap-2 font-mono text-meta text-muted-foreground tabular-nums">
          <span title={t("journeys.stat_entered")}>{formatNumber(st.entered ?? 0)}</span>
          {!!st.active && (
            <span title={t("journeys.stat_active")}>
              · {formatNumber(st.active)} {t("journeys.stat_here")}
            </span>
          )}
          {!!st.errors && (
            <span className="text-destructive-foreground">
              ·{" "}
              {t(st.errors === 1 ? "journeys.stat_errors_one" : "journeys.stat_errors", {
                n: formatNumber(st.errors),
              })}
            </span>
          )}
        </div>
      )}
      {!trigger && (
        <Handle
          type="target"
          position={Position.Left}
          className="journey-handle journey-handle-in"
          style={{ top: 20 }}
        />
      )}
      <div className="flex h-10 items-center gap-2 px-3">
        {trigger ? (
          <Play aria-hidden className="size-4 shrink-0 text-muted-foreground" />
        ) : (
          <TypeIcon type={d.node?.type ?? ""} def={d.def} />
        )}
        <span className="min-w-0 flex-1 truncate font-medium">{d.title}</span>
        {!trigger && <span className="font-mono text-meta text-muted-foreground">{d.id}</span>}
        {err && (
          <Tip label={d.issues.map((i) => i.message).join("\n")}>
            <CircleAlert
              role="img"
              aria-label={t(
                d.issues.length === 1 ? "journeys.node_errors_one" : "journeys.node_errors",
                {
                  n: d.issues.length,
                },
              )}
              className="size-4 shrink-0 text-destructive-foreground"
            />
          </Tip>
        )}
        {lastRun && (
          <span
            role="img"
            aria-label={t("journeys.ran", { status: lastRun.status ?? "ok" })}
            className={cn(
              "size-2 shrink-0 rounded-full",
              lastRun.status === "error" ? "bg-destructive" : "bg-success",
            )}
          />
        )}
      </div>
      <div className="-mt-1 h-6 truncate px-3 font-mono text-meta text-muted-foreground">
        {d.line || " "}
      </div>
      {single ? (
        <Handle
          type="source"
          id={d.ports[0].id}
          position={Position.Right}
          className={cn(
            "journey-handle",
            !d.wired.has(d.ports[0].id) && "journey-handle-open",
            d.badPorts.has(d.ports[0].id) && "journey-handle-bad",
          )}
          style={{ top: 20 }}
        />
      ) : (
        d.ports.length > 0 && (
          <div className="flex flex-col border-t py-0.5">
            {d.ports.map((port) => (
              <div
                key={port.id}
                className="relative flex h-6 items-center justify-end gap-2 pe-3 ps-3"
              >
                {showStats && st?.ports && port.stat && (
                  <span className="me-auto font-mono text-meta text-muted-foreground tabular-nums">
                    {formatNumber(st.ports[port.stat] ?? 0)}
                  </span>
                )}
                <span
                  className={cn(
                    "min-w-0 truncate font-mono text-meta",
                    d.badPorts.has(port.id)
                      ? "text-destructive-foreground"
                      : "text-muted-foreground",
                  )}
                >
                  {port.label}
                </span>
                <Handle
                  type="source"
                  id={port.id}
                  position={Position.Right}
                  aria-label={t("journeys.port", { port: port.label ?? port.id })}
                  className={cn(
                    "journey-handle",
                    !d.wired.has(port.id) && "journey-handle-open",
                    d.badPorts.has(port.id) && "journey-handle-bad",
                  )}
                />
              </div>
            ))}
          </div>
        )
      )}
    </div>
  );
}
