// Chart annotations (22 §19, §22): the row of `annotations.*`, what each kind looks like, the `?annotations=` toggle,
// and where a chart draws them: moments and ranges on its x axis, and the icons of its lane grouped into clusters.
import {
  Activity,
  FileCode2,
  Flag,
  FlaskConical,
  type LucideIcon,
  Megaphone,
  MessageSquareText,
  Package,
  Rocket,
  Route,
  Server,
  Siren,
  Terminal,
} from "lucide-react";
import type { MessageKey } from "./i18n";

export interface Annotation {
  id: string;
  project_id: string;
  env_id: string | null;
  scope: "project" | "dashboard" | "insight";
  scope_id: string | null;
  starts_at: string;
  /** null: a moment; now for an open range */
  ends_at: string | null;
  open: boolean;
  text: string;
  kind: AnnotationKind;
  source: "member" | "api" | "sdk" | "script" | "cli" | "auto" | "grafana";
  source_ref: string | null;
  tags: string[];
  color: string;
  url: string | null;
  created_by: string | null;
  hidden: boolean;
  visible: boolean;
  grafana: { integration_id: string; url: string | null; deleted: boolean }[];
  created_at: string;
  updated_at: string;
}
export type AnnotationPage = { annotations: Annotation[]; next: string | null };

/** The kinds with a toggle in the settings come first (the server's `auto_kinds`). */
export const AUTO_KINDS = [
  "deploy",
  "release",
  "flag",
  "experiment",
  "incident",
  "broadcast",
  "script_deploy",
  "ai_routing",
  "infra",
] as const;
export const KINDS = ["manual", "api", ...AUTO_KINDS, "grafana"] as const;
export type AnnotationKind = (typeof KINDS)[number];

const ICONS: Record<AnnotationKind, LucideIcon> = {
  manual: MessageSquareText,
  api: Terminal,
  deploy: Rocket,
  release: Package,
  flag: Flag,
  experiment: FlaskConical,
  incident: Siren,
  broadcast: Megaphone,
  script_deploy: FileCode2,
  ai_routing: Route,
  infra: Server,
  // the integration's icon in components/brand-icons.tsx
  grafana: Activity,
};
export const kindIcon = (k: AnnotationKind): LucideIcon => ICONS[k] ?? MessageSquareText;
export const kindLabelKey = (k: AnnotationKind) => `ann.kind.${k}` as MessageKey;

export const COLORS = Array.from({ length: 8 }, (_, i) => `chart-${i + 1}`);
/** Colors come from the server's list; anything else must not reach a style attribute. */
export const colorVar = (c: string) => `var(--${COLORS.includes(c) ? c : "chart-1"})`;

/** Written by people and their tools: editable and deletable here. Automatic ones are only hidden. */
export const canEdit = (a: Annotation) => a.source !== "auto";
/** Grafana's own come back with the next pull: deleted there, hidden here. */
export const canDelete = (a: Annotation) => a.source !== "auto" && a.source !== "grafana";

/** The page of the env that tells more about an automatic annotation. */
export function entityPath(a: Annotation): string | null {
  const tag = (name: string) =>
    a.tags.find((t) => t.startsWith(`${name}:`))?.slice(name.length + 1) ?? null;
  const page = (path: string, key: string | null) =>
    key ? `${path}/${encodeURIComponent(key)}` : path;
  if (a.source !== "auto") return null;
  switch (a.kind) {
    case "deploy":
    case "release":
      return page("/releases", tag("release"));
    case "flag":
      return page("/flags", tag("flag"));
    case "experiment":
      return "/experiments";
    case "incident":
      return "/alerts";
    case "broadcast":
      return "/messaging/broadcasts";
    case "script_deploy":
      return "/scripts";
    case "ai_routing":
      return "/ai/routing";
    default:
      return null;
  }
}

// --- the toggle (`?annotations=`): absent shows every kind, "off" none, else the kinds named ------------------------

export type Shown = "all" | "off" | AnnotationKind[];

export function parseShown(v: unknown): Shown {
  if (v === "off" || v === false) return "off";
  if (typeof v !== "string") return "all";
  const kinds = KINDS.filter((k) => v.split(",").includes(k));
  return kinds.length ? kinds : "all";
}

/** The param's value; undefined leaves it out of the URL. */
export function shownParam(s: Shown): string | undefined {
  if (s === "all") return undefined;
  if (s === "off" || s.length === 0) return "off";
  return s.length === KINDS.length ? undefined : s.join(",");
}

export const shows = (s: Shown, k: AnnotationKind) => s === "all" || (s !== "off" && s.includes(k));

/** `s` with one kind turned on or off. */
export function toggleKind(s: Shown, k: AnnotationKind): Shown {
  const next = KINDS.filter((x) => (x === k ? !shows(s, k) : shows(s, x)));
  return next.length === 0 ? "off" : next.length === KINDS.length ? "all" : next;
}

/** The insight kinds that draw a time axis (SQL when its first column is a time). */
export const TIMED_INSIGHTS = ["trends", "lifecycle", "sql", "otel_metric"];

// --- where a chart draws them ---------------------------------------------------------------------------------------

/** Where a chart lets annotations in: the plot's box and its x scale (epoch seconds). */
export interface PlotGeometry {
  /** px from the left edge of the chart */
  left: number;
  width: number;
  height: number;
  /** px of the axis row under it */
  below: number;
  min: number;
  max: number;
}

export interface Mark {
  annotation: Annotation;
  /** px from the left edge of the plot */
  x: number;
  /** a range's end, clipped to the plot; absent for a moment */
  end?: number;
}

const seconds = (iso: string) => new Date(iso).getTime() / 1000;

/**
 * The annotations inside the plot, oldest first. A moment in the last bucket is later than the last point (a bucket
 * is drawn at its start), so `bucket` (seconds) keeps it: on the right edge.
 */
export function placeMarks(list: Annotation[], g: PlotGeometry, bucket = 0): Mark[] {
  const span = g.max - g.min;
  if (!(span > 0) || g.width <= 0) return [];
  const px = (s: number) =>
    Math.round(Math.max(0, Math.min(1, (s - g.min) / span)) * g.width * 10) / 10;
  return list
    .flatMap((annotation): Mark[] => {
      const from = seconds(annotation.starts_at);
      const to = annotation.ends_at ? seconds(annotation.ends_at) : null;
      if (from > g.max + bucket) return [];
      if ((to ?? from) < g.min) return [];
      return [{ annotation, x: px(from), ...(to === null ? {} : { end: px(to) }) }];
    })
    .sort((a, b) => a.x - b.x || a.annotation.id.localeCompare(b.annotation.id));
}

export interface Cluster {
  /** the first annotation's id: stable while its neighbours come and go */
  key: string;
  x: number;
  marks: Mark[];
}

/** Lane icons closer than `gap` px share one place: a cluster starts at its first mark and takes what is near it. */
export function clusterMarks(marks: Mark[], gap: number): Cluster[] {
  const out: Cluster[] = [];
  let first = 0;
  for (const m of marks) {
    const last = out[out.length - 1];
    if (last && m.x - first < gap) {
      last.marks.push(m);
      last.x = (first + m.x) / 2;
    } else {
      first = m.x;
      out.push({ key: m.annotation.id, x: m.x, marks: [m] });
    }
  }
  return out;
}

/** The bucket start of `xs` (ascending) nearest to `s`, so a mark drawn on a daily chart is on a day. */
export const snapTo = (xs: number[], s: number) =>
  xs.reduce((best, x) => (Math.abs(x - s) < Math.abs(best - s) ? x : best), xs[0] ?? s);

const HOUR = 3600;

/**
 * The range a chart asks for, widened to whole hours (days past two days), so the charts of a dashboard share one
 * request and a live chart does not ask again on every tick.
 */
export function queryRange(min: number, max: number, bucket: number): { from: string; to: string } {
  const step = max - min > 48 * HOUR ? 24 * HOUR : HOUR;
  const iso = (s: number) => new Date(s * 1000).toISOString();
  return {
    from: iso(Math.floor(min / step) * step),
    to: iso(Math.ceil((max + bucket) / step) * step),
  };
}

/** The bucket width of `xs` in seconds: the most recent step (0 for a single point). */
export const bucketWidth = (xs: number[]) =>
  xs.length > 1 ? xs[xs.length - 1] - xs[xs.length - 2] : 0;

/** `datetime-local` values of the browser's zone. */
export const toLocalInput = (iso: string) => {
  const d = new Date(iso);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
};
export const fromLocalInput = (v: string): string | null => {
  const d = new Date(v);
  return v && !Number.isNaN(d.getTime()) ? d.toISOString() : null;
};

const PRESETS = [
  ["1h", 1],
  ["24h", 24],
  ["7d", 168],
  ["30d", 720],
  ["90d", 2160],
] as const;

/** The dashboard range preset that still shows `a`: the shortest that reaches back to its start. */
export function presetFor(a: Annotation, now = Date.now()) {
  const h = (now - new Date(a.starts_at).getTime()) / 3_600_000;
  return (PRESETS.find(([, hours]) => h < hours * 0.95) ?? PRESETS[PRESETS.length - 1])[0];
}

/** Whole days around `a` for an insight: the mark in the middle, a week each side (more for a long range). */
export function rangeAround(a: Annotation, now = Date.now()): { from: string; to: string } {
  const start = new Date(a.starts_at).getTime();
  const end = a.ends_at ? new Date(a.ends_at).getTime() : start;
  const pad = Math.max(7 * 86_400_000, (end - start) / 2);
  const day = (ms: number) => new Date(ms).toISOString().slice(0, 10);
  return { from: day(start - pad), to: day(Math.min(now, end + pad)) };
}
