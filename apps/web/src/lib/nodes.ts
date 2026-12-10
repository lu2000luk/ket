// Nodes (26 §26, #557): pure helpers of the KRM pages: monitor states, the live subscriptions of the list and the
// node page, the schema-driven config form (JSON Schema → field tree), patch paths, locks and the filter matcher
// that tests a collector's include/exclude lists against the node's inventory.
import type { Tone } from "@/components/status-badge";
import type { LiveSeries, LiveSub } from "@/lib/live";
import type { Out } from "@/lib/scripts";

export type Monitor = NonNullable<Out<"krm_monitors.list">["monitors"]>[number];
export type MonitorStatus = Out<"krm_monitors.status">;
export type KrmConfig = Out<"krm_config.get">;
export type Profile = NonNullable<Out<"krm_profiles.list">["profiles"]>[number];

export const STATES = ["online", "degraded", "offline", "pending", "disabled", "retired"] as const;
export type NodeState = (typeof STATES)[number];
export const STATE_TONE: Record<string, Tone> = {
  online: "success",
  degraded: "warning",
  offline: "error",
  pending: "info",
  disabled: "neutral",
  retired: "neutral",
};

export const OS_LABEL: Record<string, string> = {
  linux: "Linux",
  macos: "macOS",
  windows: "Windows",
  freebsd: "FreeBSD",
};
export const osText = (m: { os?: string | null; arch?: string | null }) =>
  [m.os ? (OS_LABEL[m.os] ?? m.os) : null, m.arch].filter(Boolean).join(" · ");

/** `[a-z0-9][a-z0-9._-]{0,62}` (krm_monitors.create) */
export const NAME_RE = /^[a-z0-9][a-z0-9._-]{0,62}$/;

// ---- live -----------------------------------------------------------------------------------------------------------

/** The Nodes list sparklines: CPU busy (1 − idle), memory and the fullest filesystem, per monitor. */
export const LIST_SUBS: LiveSub[] = [
  {
    id: "cpu",
    source: "krm",
    metric: "system.cpu.utilization",
    agg: "avg",
    by: ["monitor"],
    matchers: [["state", "=", "idle"]],
  },
  { id: "mem", source: "krm", metric: "system.memory.utilization", agg: "avg", by: ["monitor"] },
  {
    id: "disk",
    source: "krm",
    metric: "system.filesystem.utilization",
    agg: "max",
    by: ["monitor"],
  },
];

/** Per monitor id: the values of its series in time order (`invert` turns idle into busy). */
export function byMonitor(
  series: LiveSeries[] | undefined,
  invert = false,
): Map<string, (number | null)[]> {
  const out = new Map<string, (number | null)[]>();
  for (const s of series ?? []) {
    const id = s.labels.monitor;
    if (!id) continue;
    out.set(
      id,
      s.points.map(([, v]) => (v == null ? null : invert ? Math.max(0, 1 - v) : v)),
    );
  }
  return out;
}

export const lastValue = (vs: (number | null)[] | undefined) =>
  [...(vs ?? [])].reverse().find((v) => v != null) ?? null;

export interface ChartSpec {
  id: string;
  title: string;
  metric: string;
  agg: string;
  by?: string[];
  matchers?: [string, string, string][];
  /** 1 − value (idle → busy) */
  invert?: boolean;
  unit: "ratio" | "bytes" | "bytes_s" | "number" | "celsius" | "seconds";
  mode?: "line" | "area" | "stacked";
  /** the label that names a series in the legend */
  label?: string;
}

/** The subscriptions of `charts` narrowed to one monitor (ids are the chart ids). */
export const monitorSubs = (charts: ChartSpec[], monitorId: string): LiveSub[] =>
  charts.map((c) => ({
    id: c.id,
    source: "krm",
    metric: c.metric,
    agg: c.agg,
    ...(c.by?.length ? { by: c.by } : {}),
    matchers: [["monitor", "=", monitorId], ...(c.matchers ?? [])],
  }));

// ---- create alert ---------------------------------------------------------------------------------------------------

/** The alerts page with a new rule on a node metric (or `krm.offline` / `krm.check`) filled in. */
export function alertHref(
  base: string,
  a: {
    metric?: string;
    kind?: string;
    monitor: string;
    labels?: Record<string, string>;
    name?: string;
  },
): string {
  // the alerts page reads `new` (the rule metric), `f.<filter>` and `name` (OpsAlerts `seedOf`)
  const q = new URLSearchParams({ new: a.kind ?? "krm.metric" });
  if (a.metric) q.set("f.metric", a.metric);
  q.set("f.monitor", a.monitor);
  for (const [k, v] of Object.entries(a.labels ?? {})) q.set(`f.${k}`, v);
  if (a.name) q.set("name", a.name);
  return `${base}/alerts?${q}`;
}

// ---- config paths ---------------------------------------------------------------------------------------------------

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => !!v && typeof v === "object" && !Array.isArray(v);

export function getPath(o: unknown, path: string[]): unknown {
  let cur = o;
  for (const k of path) {
    if (!isObj(cur)) return undefined;
    cur = cur[k];
  }
  return cur;
}

/** A copy of `o` with `path` set to `v`; `undefined` removes the key and prunes the objects it empties. */
export function setPath(o: Obj, path: string[], v: unknown): Obj {
  const [k, ...rest] = path;
  const out = { ...o };
  if (rest.length === 0) {
    if (v === undefined) delete out[k];
    else out[k] = v;
    return out;
  }
  const child = setPath(isObj(o[k]) ? (o[k] as Obj) : {}, rest, v);
  if (Object.keys(child).length === 0) delete out[k];
  else out[k] = child;
  return out;
}

/** Deep-merge `patch` into `base` (krm_config.update semantics: null removes a key). */
export function applyPatch(base: unknown, patch: unknown): unknown {
  if (!isObj(patch)) return patch;
  const out: Obj = isObj(base) ? { ...base } : {};
  for (const [k, v] of Object.entries(patch)) {
    if (v === null) delete out[k];
    else out[k] = isObj(v) ? applyPatch(out[k], v) : v;
  }
  return out;
}

/** The patch that turns `from` into `to` (changed leaves; removed keys as null), or undefined when equal. */
export function diffPatch(from: unknown, to: unknown): unknown {
  if (isObj(from) && isObj(to)) {
    const out: Obj = {};
    for (const k of new Set([...Object.keys(from), ...Object.keys(to)])) {
      if (!(k in to)) out[k] = null;
      else {
        const d = diffPatch(from[k], to[k]);
        if (d !== undefined) out[k] = d;
      }
    }
    return Object.keys(out).length ? out : undefined;
  }
  return JSON.stringify(from) === JSON.stringify(to) ? undefined : to;
}

// ---- locks ------------------------------------------------------------------------------------------------------------

export type Lock = "none" | "all" | string[];

export const asLock = (v: unknown): Lock =>
  v === "all"
    ? "all"
    : Array.isArray(v)
      ? v.filter((x): x is string => typeof x === "string")
      : "none";

/** True when `path` (dotted) is locked: "all", the path itself or one of its parents. */
export function isLocked(lock: Lock, path: string): boolean {
  if (lock === "all") return true;
  if (lock === "none") return false;
  return lock.some((p) => path === p || path.startsWith(`${p}.`));
}

export function toggleLock(lock: Lock, path: string): Lock {
  const list = lock === "all" || lock === "none" ? [] : lock;
  const next = list.includes(path) ? list.filter((p) => p !== path) : [...list, path].sort();
  return next.length ? next : "none";
}

// ---- filters ----------------------------------------------------------------------------------------------------------

/** A glob (`*`, `?`, `[…]`) or a regex written `/…/` (26 §4.4) as a RegExp; throws on a bad regex. */
export function patternRegex(p: string): RegExp {
  if (p.length > 2 && p.startsWith("/") && p.endsWith("/")) return new RegExp(p.slice(1, -1));
  let re = "";
  for (const ch of p) {
    if (ch === "*") re += ".*";
    else if (ch === "?") re += ".";
    else if (ch === "[" || ch === "]") re += ch;
    else re += ch.replace(/[.+^${}()|\\]/g, "\\$&");
  }
  return new RegExp(`^${re}$`);
}

export function patternError(p: string): string | null {
  try {
    patternRegex(p);
    return null;
  } catch (e) {
    return e instanceof Error ? e.message : String(e);
  }
}

/** Whether a filter keeps `value`: `exclude` wins; an empty `include` keeps everything. */
export function filterKeeps(
  spec: { include?: string[] | null; exclude?: string[] | null },
  value: string,
): boolean {
  const hit = (list?: string[] | null) =>
    (list ?? []).some((p) => {
      try {
        return patternRegex(p).test(value);
      } catch {
        return false;
      }
    });
  if (hit(spec.exclude)) return false;
  return !(spec.include ?? []).length || hit(spec.include);
}

/** The names the inventory lists for a filter dimension (`mounts`, `interfaces`, …), if any. */
export function inventoryItems(inventory: unknown, dimension: string): string[] | null {
  const v = getPath(inventory, [dimension]);
  if (!Array.isArray(v)) return null;
  return v
    .map((x) =>
      typeof x === "string"
        ? x
        : isObj(x)
          ? String(x.name ?? x.mountpoint ?? x.device ?? x.id ?? "")
          : String(x),
    )
    .filter(Boolean);
}

// ---- schema form ------------------------------------------------------------------------------------------------------

export type FieldKind =
  | "boolean"
  | "enum"
  | "multi"
  | "duration"
  | "integer"
  | "number"
  | "string"
  | "list"
  | "map"
  | "filters"
  | "json";

export interface FormNode {
  /** the key path from the config root */
  path: string[];
  key: string;
  description?: string;
  default?: unknown;
  /** a group (an object with properties) or a field */
  kind: FieldKind | "group" | "lock";
  options?: string[];
  min?: number;
  max?: number;
  children?: FormNode[];
}

type Schema = Record<string, unknown>;

const DURATION = /\(ms\|s\|m\|h\|d\)/;

function deref(root: Schema, s: Schema): { s: Schema; ref?: string } {
  const ref = typeof s.$ref === "string" ? s.$ref : undefined;
  if (!ref) return { s };
  const name = ref.split("/").pop() as string;
  const defs = (root.$defs ?? root.definitions ?? {}) as Record<string, Schema>;
  const target = defs[name] ?? {};
  const { $ref: _r, ...own } = s;
  return { s: { ...target, ...own }, ref: name };
}

const enumOf = (s: Schema): string[] | null => {
  if (Array.isArray(s.enum)) return s.enum.map(String);
  if (typeof s.const === "string") return [s.const];
  return null;
};

function node(root: Schema, raw: Schema, path: string[]): FormNode {
  const { s, ref } = deref(root, raw);
  const base = {
    path,
    key: path[path.length - 1] ?? "",
    description: typeof s.description === "string" ? s.description : undefined,
    default: s.default,
  };
  if (ref === "Lock") return { ...base, kind: "lock" };
  // nullable wrappers: anyOf/oneOf of X and null
  const alts = (s.anyOf ?? s.oneOf) as Schema[] | undefined;
  if (alts) {
    const real = alts.filter((a) => a.type !== "null");
    const enums = real.map((a) => enumOf(deref(root, a).s));
    if (real.length && enums.every(Boolean))
      return { ...base, kind: "enum", options: enums.flat() as string[] };
    if (real.some((a) => typeof a.pattern === "string" && DURATION.test(a.pattern)))
      return { ...base, kind: "duration" };
    if (real.length === 1) {
      const inner = node(root, real[0], path);
      return { ...inner, description: base.description ?? inner.description, default: s.default };
    }
    return { ...base, kind: "json" };
  }
  const enums = enumOf(s);
  if (enums) return { ...base, kind: "enum", options: enums };
  const type = Array.isArray(s.type) ? s.type.find((x) => x !== "null") : s.type;
  if (type === "boolean") return { ...base, kind: "boolean" };
  if (type === "integer" || type === "number")
    return {
      ...base,
      kind: type,
      min: typeof s.minimum === "number" ? s.minimum : undefined,
      max: typeof s.maximum === "number" ? s.maximum : undefined,
    };
  if (type === "string") return { ...base, kind: "string" };
  if (type === "array") {
    const items = deref(root, (s.items ?? {}) as Schema).s;
    const opts =
      enumOf(items) ??
      (items.oneOf ? (items.oneOf as Schema[]).flatMap((a) => enumOf(a) ?? []) : null);
    if (opts?.length) return { ...base, kind: "multi", options: opts };
    return { ...base, kind: items.type === "string" ? "list" : "json" };
  }
  if (type === "object" || s.properties || s.additionalProperties) {
    if (s.properties) {
      const props = Object.entries(s.properties as Record<string, Schema>);
      const children = props.map(([k, v]) => node(root, v, [...path, k]));
      // fields first, then nested groups, each alphabetical (the schema's own order)
      children.sort((a, b) => Number(a.kind === "group") - Number(b.kind === "group"));
      return { ...base, kind: "group", children };
    }
    const ap = s.additionalProperties as Schema | boolean | undefined;
    if (ap && typeof ap === "object") {
      const inner = deref(root, ap);
      if (inner.s.type === "string") return { ...base, kind: "map" };
      if (inner.ref === "FilterSpec") return { ...base, kind: "filters" };
    }
    return { ...base, kind: "json" };
  }
  return { ...base, kind: "json" };
}

/** The config JSON Schema (krm_config.schema) as a form tree: the root group's children. */
export function formTree(schema: unknown): FormNode[] {
  if (!isObj(schema)) return [];
  const root = node(schema, schema, []);
  return root.children ?? [];
}

/** Every field (not group) below `nodes`, depth first. */
export const fieldsOf = (nodes: FormNode[]): FormNode[] =>
  nodes.flatMap((n) => (n.kind === "group" ? fieldsOf(n.children ?? []) : [n]));

// schema keys whose capitalized form is not a name (collectors, transport, retention tiers)
const KEY_LABEL: Record<string, string> = {
  cpu: "CPU",
  fds: "Open files",
  self: "Agent",
  otlp: "OTLP",
  raw: "Raw samples",
  "1m": "Per-minute rollups",
  "1h": "Hourly rollups",
  "1d": "Daily rollups",
};

/** "flush_interval" → "Flush interval"; "cpu" → "CPU". */
export const keyLabel = (k: string) =>
  KEY_LABEL[k] ?? (k.length ? (k[0].toUpperCase() + k.slice(1)).replace(/_/g, " ") : k);

/** A duration as the agent takes it: "100ms", "10s", "5m", "1h", "30d" or whole milliseconds. */
export const DURATION_RE = /^[0-9]+(ms|s|m|h|d)?$/;

/** The interval presets of the editor (26 §26: 100 ms..1 h). */
export const INTERVAL_PRESETS = [
  "100ms",
  "500ms",
  "1s",
  "5s",
  "10s",
  "15s",
  "30s",
  "1m",
  "5m",
  "15m",
  "1h",
];

/** Where a key's value comes from: the dotted path's own source, else its nearest parent's. */
export function sourceOf(
  sources: Record<string, string> | undefined,
  path: string[],
): string | null {
  if (!sources) return null;
  for (let i = path.length; i > 0; i--) {
    const s = sources[path.slice(0, i).join(".")];
    if (s) return s;
  }
  return null;
}

/** Whether any key at or below `path` is set at the monitor level. */
export function monitorSets(sources: Record<string, string> | undefined, path: string[]): boolean {
  const p = path.join(".");
  return Object.entries(sources ?? {}).some(
    ([k, v]) => v === "monitor" && (k === p || k.startsWith(`${p}.`)),
  );
}

/** A metric's value formatter key from its catalog unit. */
export function unitKind(unit: string | undefined, name = ""): ChartSpec["unit"] {
  if (unit === "By") return "bytes";
  if (unit === "1") return "ratio";
  if (unit === "Cel") return "celsius";
  if (unit === "s") return "seconds";
  if (!unit && /memory|bytes|\.size$|\.usage$/.test(name)) return "bytes";
  if (!unit && /utilization|ratio/.test(name)) return "ratio";
  return "number";
}
