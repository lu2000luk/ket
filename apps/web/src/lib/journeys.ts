// The journey graph as the builder edits it (05 §11.1, §11.9): node ports and their targets, adding, wiring, moving,
// copying and removing nodes, the "Tidy up" layout (@dagrejs/dagre, on demand only), the undo history, and the
// mapping of `journeys.validate` issues and `journeys.stats` counts onto nodes and ports. Pure functions: the canvas
// (components/journeys/canvas.tsx) renders what these return.
import { Graph as DagreGraph, layout } from "@dagrejs/dagre";
import type { CustomNodeType, Settings } from "@/components/journeys/custom-node-form";

export type JNode = {
  type: string;
  next?: string | null;
  canvas?: { x: number; y: number };
  [k: string]: unknown;
};

export interface JourneyGraph {
  schema: 1;
  trigger?: Record<string, unknown>;
  entry?: Record<string, unknown>;
  exit_on?: { event: string }[];
  goal?: { event: string; within_ms?: number | null; exit?: boolean } | null;
  on_error?: "fail" | "exit";
  start?: string | null;
  nodes: Record<string, JNode>;
  /** builder-only layout (the trigger card's position); ignored by the engine */
  canvas?: { trigger?: { x: number; y: number } };
  [k: string]: unknown;
}

export interface Journey {
  id: string;
  env_id: string;
  key: string;
  name: string;
  description?: string | null;
  kind: "triggered" | "broadcast";
  status: "draft" | "live" | "paused" | "archived";
  live_version: number | null;
  draft: JourneyGraph;
  draft_rev: number;
  created_at: string;
  updated_at: string;
}

export interface Issue {
  node: string | null;
  field: string;
  message: string;
}

export interface Validation {
  valid: boolean;
  errors: Issue[];
  warnings: Issue[];
}

export interface NodeStats {
  entered?: number;
  errors?: number;
  ports?: Record<string, number>;
  active?: number;
  waiting?: number;
  sends?: Record<string, number>;
}

export interface Stats {
  nodes: Record<string, NodeStats>;
  totals?: { enrolled?: number; by_state?: Record<string, number>; goal_reached?: number };
}

/** A built-in node type of `journeys.node_types`. */
export interface BuiltinType {
  type: string;
  name: string;
  icon?: string;
  fields?: string[];
  outputs?: string[];
  custom?: false;
}

export type NodeTypeDef = BuiltinType | CustomNodeType;

/** The trigger card's id on the canvas (not a graph node; its one port is `start`). */
export const TRIGGER = "$trigger";

export const BUILTIN_TYPES = [
  "wait",
  "wait_until",
  "branch",
  "split",
  "send",
  "in_app",
  "action",
  "grant_offer",
  "exit",
] as const;

export const ACTIONS = ["kv.set", "kv.delete", "flag.override", "event.track", "webhook"] as const;
export const TRIGGERS = ["event", "cohort_entered", "cohort_exited", "api", "broadcast"] as const;

const SPLIT_TOTAL = 100_000;

export interface Port {
  /** the handle id: the node field the target is stored at (`next`, `cases.0`, `arms.1`, `ports.hot`, ...) */
  id: string;
  /** the shown name; null for the single `next` port */
  label: string | null;
  /** the `journeys.stats` ports key */
  stat: string | null;
}

/** The custom node definition a `custom` node uses, if the env has it. */
export const customDef = (n: JNode, defs: NodeTypeDef[]): CustomNodeType | undefined =>
  n.type === "custom"
    ? (defs.find((d) => d.custom === true && d.node === n.node) as CustomNodeType | undefined)
    : undefined;

/** The outgoing ports of a node (a custom node: its definition's ports, else the ones it has wired). */
export function portsOf(n: JNode, defs: NodeTypeDef[] = []): Port[] {
  switch (n.type) {
    case "exit":
      return [];
    case "wait_until":
      return [
        { id: "next", label: "event", stat: "event" },
        { id: "timeout_next", label: "timeout", stat: "timeout" },
      ];
    case "branch": {
      const cases = Array.isArray(n.cases) ? (n.cases as { if?: string }[]) : [];
      return [
        ...cases.map((c, i) => ({
          id: `cases.${i}`,
          label: c.if || `case ${i + 1}`,
          stat: `case_${i}`,
        })),
        { id: "else", label: "else", stat: "else" },
      ];
    }
    case "split": {
      const arms = Array.isArray(n.arms) ? (n.arms as { key?: string; weight?: number }[]) : [];
      return arms.map((a, i) => ({
        id: `arms.${i}`,
        label: `${a.key || `arm ${i + 1}`} · ${pct(a.weight)}`,
        stat: a.key ?? null,
      }));
    }
    case "custom": {
      const ports =
        customDef(n, defs)?.outputs ?? Object.keys((n.ports as Record<string, unknown>) ?? {});
      return ports.map((p) => ({ id: `ports.${p}`, label: p, stat: p }));
    }
    default:
      return [{ id: "next", label: null, stat: null }];
  }
}

const pct = (w: unknown) =>
  typeof w === "number" ? `${Math.round((w / SPLIT_TOTAL) * 1000) / 10}%` : "—";

/** Where a port points (null: unwired / ends the enrollment). */
export function targetOf(n: JNode, port: string): string | null {
  const [head, idx] = port.split(".");
  if (head === "cases" || head === "arms") {
    const list = n[head] as { next?: string | null }[] | undefined;
    return list?.[Number(idx)]?.next ?? null;
  }
  if (head === "ports")
    return (n.ports as Record<string, string | null> | undefined)?.[idx] ?? null;
  return (n[head] as string | null | undefined) ?? null;
}

/** The node with `port` pointing at `target` (null unwires). */
export function setTarget(n: JNode, port: string, target: string | null): JNode {
  const [head, idx] = port.split(".");
  if (head === "cases" || head === "arms") {
    const list = [...((n[head] as Record<string, unknown>[]) ?? [])];
    list[Number(idx)] = { ...list[Number(idx)], next: target };
    return { ...n, [head]: list };
  }
  if (head === "ports") return { ...n, ports: { ...((n.ports as object) ?? {}), [idx]: target } };
  return { ...n, [head]: target };
}

/** Every edge of the graph: trigger → start, then each wired port. */
export function edgesOf(g: JourneyGraph, defs: NodeTypeDef[] = []) {
  const out: { id: string; source: string; sourceHandle: string; target: string }[] = [];
  if (g.start && g.nodes[g.start])
    out.push({ id: `${TRIGGER}:start`, source: TRIGGER, sourceHandle: "start", target: g.start });
  for (const [id, n] of Object.entries(g.nodes))
    for (const p of portsOf(n, defs)) {
      const t = targetOf(n, p.id);
      if (t && g.nodes[t])
        out.push({ id: `${id}:${p.id}`, source: id, sourceHandle: p.id, target: t });
    }
  return out;
}

/** A new node's starting fields. */
export function starter(type: string, def?: CustomNodeType): JNode {
  switch (type) {
    case "wait":
      return { type, duration_ms: 86_400_000, next: null };
    case "wait_until":
      return { type, event: "", timeout_ms: 86_400_000, next: null, timeout_next: null };
    case "branch":
      return { type, cases: [{ if: "", next: null }], else: null };
    case "split":
      return {
        type,
        arms: [
          { key: "a", weight: SPLIT_TOTAL / 2, next: null },
          { key: "b", weight: SPLIT_TOTAL / 2, next: null },
        ],
      };
    case "send":
      return { type, channel: "email", template: "", next: null };
    case "in_app":
      return { type, message: "", next: null };
    case "action":
      return { type, action: "kv.set", key: "", value: "", next: null };
    case "grant_offer":
      return { type, offer: "", next: null };
    case "exit":
      return { type };
    case "custom": {
      const settings: Settings = {};
      for (const [k, s] of Object.entries(def?.input?.properties ?? {}))
        if (s.default !== undefined) settings[k] = s.default;
      return {
        type,
        node: def?.node ?? "",
        settings,
        ports: Object.fromEntries((def?.outputs ?? ["next"]).map((p) => [p, null])),
      };
    }
    default:
      return { type, next: null };
  }
}

/** The next free node id (`n1`, `n2`, ...). */
export function freeId(g: JourneyGraph, taken: Set<string> = new Set()): string {
  for (let i = 1; ; i++) {
    const id = `n${i}`;
    if (!g.nodes[id] && !taken.has(id)) return id;
  }
}

export const emptyGraph = (): JourneyGraph => ({
  schema: 1,
  trigger: { type: "api" },
  entry: { reentry: "never" },
  start: null,
  nodes: {},
  canvas: { trigger: { x: 0, y: 0 } },
});

/** Adds a node of `type` at `at`; `from` wires that port to it (a dragged-out edge or "+" on a port). */
export function addNode(
  g: JourneyGraph,
  type: string,
  at: { x: number; y: number },
  def?: CustomNodeType,
  from?: { node: string; port: string },
): { graph: JourneyGraph; id: string } {
  const id = freeId(g);
  let next: JourneyGraph = {
    ...g,
    nodes: { ...g.nodes, [id]: { ...starter(type, def), canvas: round(at) } },
  };
  if (from) next = connect(next, from.node, from.port, id);
  else if (!g.start || !g.nodes[g.start]) next = { ...next, start: id };
  return { graph: next, id };
}

const round = (p: { x: number; y: number }) => ({ x: Math.round(p.x), y: Math.round(p.y) });

/** Wires `source`'s `port` to `target` (the trigger's port sets `start`); a self-loop is refused. */
export function connect(
  g: JourneyGraph,
  source: string,
  port: string,
  target: string | null,
): JourneyGraph {
  if (source === target) return g;
  if (source === TRIGGER) return { ...g, start: target };
  const n = g.nodes[source];
  if (!n) return g;
  return { ...g, nodes: { ...g.nodes, [source]: setTarget(n, port, target) } };
}

/** Removes nodes and every port (and `start`) that pointed at them. */
export function removeNodes(g: JourneyGraph, ids: Iterable<string>, defs: NodeTypeDef[] = []) {
  const gone = new Set(ids);
  gone.delete(TRIGGER);
  if (gone.size === 0) return g;
  const nodes: Record<string, JNode> = {};
  for (const [id, n] of Object.entries(g.nodes)) {
    if (gone.has(id)) continue;
    let m = n;
    for (const p of portsOf(n, defs)) {
      const t = targetOf(m, p.id);
      if (t && gone.has(t)) m = setTarget(m, p.id, null);
    }
    nodes[id] = m;
  }
  return { ...g, nodes, start: g.start && gone.has(g.start) ? null : (g.start ?? null) };
}

/** Moves nodes (and the trigger card) to new positions. */
export function moveNodes(g: JourneyGraph, at: Record<string, { x: number; y: number }>) {
  const nodes = { ...g.nodes };
  let canvas = g.canvas;
  for (const [id, p] of Object.entries(at)) {
    if (id === TRIGGER) canvas = { ...canvas, trigger: round(p) };
    else if (nodes[id]) nodes[id] = { ...nodes[id], canvas: round(p) };
  }
  return { ...g, nodes, canvas };
}

/** Copies of `ids` (for the clipboard): their fields, with refs to nodes outside the set dropped. */
export function copyNodes(g: JourneyGraph, ids: Iterable<string>, defs: NodeTypeDef[] = []) {
  const set = new Set([...ids].filter((id) => g.nodes[id]));
  const out: Record<string, JNode> = {};
  for (const id of set) {
    let n = structuredClone(g.nodes[id]);
    for (const p of portsOf(n, defs)) {
      const t = targetOf(n, p.id);
      if (t && !set.has(t)) n = setTarget(n, p.id, null);
    }
    out[id] = n;
  }
  return out;
}

/** Pastes copied nodes with fresh ids, shifted by `offset`; refs between them follow the new ids. */
export function pasteNodes(
  g: JourneyGraph,
  clip: Record<string, JNode>,
  offset: { x: number; y: number },
  defs: NodeTypeDef[] = [],
): { graph: JourneyGraph; ids: string[] } {
  const taken = new Set<string>();
  const rename = new Map<string, string>();
  for (const old of Object.keys(clip)) {
    const id = freeId(g, taken);
    taken.add(id);
    rename.set(old, id);
  }
  const nodes = { ...g.nodes };
  for (const [old, src] of Object.entries(clip)) {
    let n = structuredClone(src);
    for (const p of portsOf(n, defs)) {
      const t = targetOf(n, p.id);
      if (t) n = setTarget(n, p.id, rename.get(t) ?? null);
    }
    const c = src.canvas ?? { x: 0, y: 0 };
    nodes[rename.get(old) as string] = {
      ...n,
      canvas: round({ x: c.x + offset.x, y: c.y + offset.y }),
    };
  }
  return { graph: { ...g, nodes }, ids: [...rename.values()] };
}

/** The card size the canvas draws (layout input): 248 wide, 64 plus 24 per labelled port. */
export function nodeSize(n: JNode | null, defs: NodeTypeDef[] = []) {
  const ports = n ? portsOf(n, defs).filter((p) => p.label !== null).length : 0;
  return { width: 248, height: 64 + ports * 24 };
}

/**
 * "Tidy up" (05 §11.9): one left-to-right layered layout of every node and the trigger card, run once on demand.
 * Unreachable nodes are laid out too.
 */
export function tidy(g: JourneyGraph, defs: NodeTypeDef[] = []): JourneyGraph {
  const d = new DagreGraph({ multigraph: true });
  d.setGraph({ rankdir: "LR", nodesep: 32, ranksep: 72, marginx: 0, marginy: 0 });
  d.setDefaultEdgeLabel(() => ({}));
  d.setNode(TRIGGER, nodeSize(null));
  for (const [id, n] of Object.entries(g.nodes)) d.setNode(id, nodeSize(n, defs));
  for (const e of edgesOf(g, defs)) d.setEdge(e.source, e.target, {}, e.id);
  layout(d);
  const at: Record<string, { x: number; y: number }> = {};
  for (const id of [TRIGGER, ...Object.keys(g.nodes)]) {
    const p = d.node(id) as { x: number; y: number; width: number; height: number };
    at[id] = { x: p.x - p.width / 2, y: p.y - p.height / 2 };
  }
  return moveNodes(g, at);
}

/** Where a new node goes when nothing says: right of the rightmost card. */
export function freeSpot(g: JourneyGraph): { x: number; y: number } {
  const xs = Object.values(g.nodes).map((n) => n.canvas?.x ?? 0);
  const x = Math.max(g.canvas?.trigger?.x ?? 0, ...xs) + 320;
  return { x, y: g.canvas?.trigger?.y ?? 0 };
}

// --- issues and stats ----------------------------------------------------------------------------------------------

/** Issues by node id (journey-level ones under the trigger card). */
export function issuesByNode(issues: Issue[] | undefined) {
  const out = new Map<string, Issue[]>();
  for (const i of issues ?? []) {
    const k = i.node ?? TRIGGER;
    out.set(k, [...(out.get(k) ?? []), i]);
  }
  return out;
}

/** The port an issue concerns (`next`, `cases.0` of `cases.0.if`, `ports.hot`), if any. */
export function issuePort(n: JNode | null, field: string, defs: NodeTypeDef[] = []): string | null {
  if (!n) return field === "start" ? "start" : null;
  const ids = portsOf(n, defs).map((p) => p.id);
  return ids.find((id) => field === id || field.startsWith(`${id}.`)) ?? null;
}

/** The field-name → message map a settings form shows (`settings.plan` → `plan` for custom nodes). */
export function fieldErrors(issues: Issue[] | undefined, prefix = ""): Record<string, string> {
  const out: Record<string, string> = {};
  for (const i of issues ?? []) {
    if (!i.field.startsWith(prefix)) continue;
    const k = i.field.slice(prefix.length);
    out[k] ??= i.message;
  }
  return out;
}

// --- undo history --------------------------------------------------------------------------------------------------

export interface History<T> {
  past: T[];
  present: T;
  future: T[];
}

const MAX_HISTORY = 100;

export const history = <T>(present: T): History<T> => ({ past: [], present, future: [] });

/** A new present; `record: false` replaces it without an undo step (live drag moves). */
export function commit<T>(h: History<T>, next: T, record = true): History<T> {
  if (next === h.present) return h;
  if (!record) return { ...h, present: next };
  return { past: [...h.past, h.present].slice(-MAX_HISTORY), present: next, future: [] };
}

export function undo<T>(h: History<T>): History<T> {
  const prev = h.past.at(-1);
  if (prev === undefined) return h;
  return { past: h.past.slice(0, -1), present: prev, future: [h.present, ...h.future] };
}

export function redo<T>(h: History<T>): History<T> {
  const [next, ...rest] = h.future;
  if (next === undefined) return h;
  return { past: [...h.past, h.present], present: next, future: rest };
}

// --- display -------------------------------------------------------------------------------------------------------

/** "1 d", "3 h", "15 min", "30 s". */
export function duration(ms: unknown): string {
  if (typeof ms !== "number" || !Number.isFinite(ms)) return "—";
  const units: [number, string][] = [
    [86_400_000, "d"],
    [3_600_000, "h"],
    [60_000, "min"],
    [1000, "s"],
  ];
  for (const [u, s] of units) if (ms >= u && ms % u === 0) return `${ms / u} ${s}`;
  for (const [u, s] of units) if (ms >= u) return `${Math.round((ms / u) * 10) / 10} ${s}`;
  return `${ms} ms`;
}

/** One line of what a node does (the card's second line). */
export function summary(n: JNode, defs: NodeTypeDef[] = []): string {
  const s = (v: unknown) => (typeof v === "string" && v ? v : "");
  switch (n.type) {
    case "wait":
      return n.until_local_time ? `until ${s(n.until_local_time)}` : duration(n.duration_ms);
    case "wait_until":
      return [s(n.event), duration(n.timeout_ms)].filter(Boolean).join(" · ");
    case "send":
      return [s(n.template), s(n.channel)].filter(Boolean).join(" · ");
    case "in_app":
      return s(n.message) || s(n.survey);
    case "action":
      return [s(n.action), s(n.key) || s(n.flag) || s(n.event)].filter(Boolean).join(" · ");
    case "grant_offer":
      return s(n.offer);
    case "custom":
      return customDef(n, defs)?.node ?? s(n.node);
    default:
      return "";
  }
}

/** The trigger card's line. */
export function triggerSummary(tr: Record<string, unknown> | undefined): string {
  if (!tr) return "";
  if (tr.type === "event") return String(tr.event ?? "");
  if (tr.type === "cohort_entered" || tr.type === "cohort_exited")
    return String(tr.cohort_key ?? tr.cohort ?? "");
  return "";
}
