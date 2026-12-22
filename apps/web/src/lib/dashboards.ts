// Saved dashboards (`dsh_`, `dashboards.*`, 02 §10.9): tiles in layout order on a 12-column grid, and dashboard
// variables every tile gets (the time range and interval; SQL tiles also their declared params).

import { isRange, type Range, rangeBounds } from "@/components/filter-bar";
import type { IconSpec } from "@/components/icons/entity-icon";
import { t } from "@/lib/i18n";
import type { InsightFilter, InsightQuery, Interval } from "@/lib/insights/types";

export type TileType =
  | "insight"
  | "stat"
  | "text"
  | "view"
  | "query"
  | "widget"
  | "action"
  | "external"
  | "trace_stats"
  | "trace_list"
  | "log_volume"
  | "log_stream"
  | "metric"
  | "web_vitals"
  | "node_status"
  | "top_processes"
  | "unsupported";

export type ActionParamType = "text" | "number" | "boolean" | "select" | "date" | "user" | "json";
export const ACTION_PARAM_TYPES: ActionParamType[] = [
  "text",
  "number",
  "boolean",
  "select",
  "date",
  "user",
  "json",
];

/** One field of an action tile's form; its value goes to the job's args under `name`. */
export interface ActionParam {
  name: string;
  label?: string;
  type: ActionParamType;
  required?: boolean;
  default?: unknown;
  /** a select's choices */
  options?: string[];
}

/** An action tile's button: runs `jobs.run:<job>` of deployed script `script` (`dashboards.run_action`). */
export interface TileAction {
  script: string;
  job: string;
  label?: string;
  /** a Lucide icon name of `ACTION_ICONS` */
  icon?: string;
  style?: "default" | "outline" | "destructive";
  /** ask before running; unset follows the environment's "Ask for confirmation" switch */
  confirm?: boolean;
  params?: ActionParam[];
}

export interface Tile {
  id: string;
  type: TileType;
  insight_id?: string;
  text?: string;
  /** a `query` tile's inline insight AST (15 §5.1) */
  query?: InsightQuery;
  /** a `widget` tile's catalog key (`dashboards.widgets`) and config; an `external` tile's connector query; an
   * observability tile's query (`obs.tile`) */
  widget?: string;
  config?: Record<string, unknown>;
  /** an `action` tile's button and form */
  action?: TileAction;
  /** pins the tile's range/interval over the dashboard variables */
  lock?: { range?: string; interval?: Interval };
  title?: string;
  /** width in twelfths of the grid */
  w: number;
  /** height in rows */
  h: number;
  viz?: Record<string, unknown>;
}

export interface DashboardVariables {
  range?: string;
  date_from?: string;
  date_to?: string;
  interval?: Interval;
  filters?: InsightFilter[];
  params?: Record<string, unknown>;
  /** where a param's values come from: a picker instead of free text (26 §16.2) */
  param_sources?: Record<string, ParamSource>;
}

export interface ParamSource {
  kind: "krm_monitor" | "krm_label" | "prom_label" | "loki_label" | "options";
  metric?: string;
  label?: string;
  /** prom_label, loki_label: the selector whose series or streams are asked, with `$name` of the other params */
  query?: string;
  /** options: the fixed values */
  options?: string[];
  multi?: boolean;
  /** the picker's label (a template param's label); the param name otherwise */
  title?: string;
}

export interface Dashboard {
  id: string;
  project_id: string;
  name: string;
  description: string | null;
  tiles: Tile[];
  variables: DashboardVariables;
  /** owner item 3n */
  icon?: IconSpec | null;
  /** visible to its creator only (15 §5.1) */
  private?: boolean;
  /** pinned in everyone's sidebar (15 §5.7) */
  sidebar?: { pinned?: boolean; position?: number } | null;
  /** live board (26 §16.1): streamed tiles every `live_step` s over the last `live_window_s` s */
  live?: boolean;
  live_step?: number;
  live_window_s?: number;
  created_by: string | null;
  created_at: string;
  updated_at: string;
}

/** The sizes a tile offers in its menu: width in twelfths × height in rows. */
export const SIZES = {
  s: { w: 3, h: 2 },
  m: { w: 6, h: 3 },
  l: { w: 8, h: 4 },
  full: { w: 12, h: 4 },
} as const;
export type Size = keyof typeof SIZES;

/** The named size closest to a tile's width (for the checked item of the size menu). */
export function sizeOf(tile: Pick<Tile, "w">): Size {
  return tile.w <= 3 ? "s" : tile.w <= 6 ? "m" : tile.w < 12 ? "l" : "full";
}

/** The dashboard's saved range, or 7 days. */
export const savedRange = (v: DashboardVariables): Range => (isRange(v.range) ? v.range : "7d");

/** The filters of a list that are filled in (a half-written filter row is not applied yet). */
export const readyFilters = (fs: InsightFilter[] | undefined): InsightFilter[] =>
  (fs ?? []).filter((f) => (f.scope === "cohort" ? !!f.value : !!f.prop));

/**
 * An AST insight run under the dashboard's range and interval (the range's bucket when none is set), with the
 * dashboard's filters added to its own.
 */
export function withVariables(
  q: InsightQuery,
  range: Range,
  interval?: Interval,
  filters?: InsightFilter[],
): InsightQuery {
  const next: InsightQuery = { ...q, date_range: { from: `-${range}` } };
  if (q.kind !== "paths" && q.kind !== "funnel_correlation")
    next.interval = interval ?? rangeBounds(range).interval;
  if (filters?.length) next.filters = [...(q.filters ?? []), ...filters];
  return next;
}

/** `insights.run` variables of a SQL tile: ISO bounds of the range, the interval and filters. */
export function sqlVariables(range: Range, v: DashboardVariables, now = Date.now()) {
  const b = rangeBounds(range, now);
  return {
    date_from: b.from,
    date_to: b.to,
    interval: v.interval ?? b.interval,
    ...(v.filters?.length ? { filters: v.filters } : {}),
  };
}

/** A title with the dashboard's params in Grafana's syntax (`$node`, `${node}`, `[[node]]`) filled in. */
export const fillTitle = (title: string, params: Record<string, unknown> | undefined) =>
  title.replace(
    /\$\{(\w+)(?::\w+)?\}|\$(\w+)|\[\[(\w+)\]\]/g,
    (whole, a?: string, b?: string, c?: string) => {
      const name = a ?? b ?? c ?? "";
      if (!params || !Object.hasOwn(params, name)) return whole;
      const v = params[name];
      return v == null || v === "" ? t("dash.param_all") : String(v).split("|").join(" + ");
    },
  );

/** Moves the tile at `from` by `by` places (clamped), for the keyboard reorder. */
export function move<T>(list: T[], from: number, by: number): T[] {
  const to = Math.max(0, Math.min(list.length - 1, from + by));
  if (to === from) return list;
  const next = [...list];
  const [x] = next.splice(from, 1);
  next.splice(to, 0, x);
  return next;
}

/** The `dashboards.layout_update` input of a tile list. */
export const layoutOf = (tiles: Tile[]) => tiles.map(({ id, w, h }) => ({ id, w, h }));
