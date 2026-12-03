// Builder state = the insight AST itself (02 §10.2); these helpers make a fresh one per kind, drop what the UI leaves
// empty before it is sent (the server schema has additionalProperties: false), check what the server would refuse,
// carry it in the URL (`?q=`), and pick the "auto" interval from the chart width (08 §2.2 rule 1).
import { viewerLocale, viewerZone, weekInfo } from "./time-heatmap";
import type { DateRange, InsightKind, InsightQuery, Interval } from "./types";

export const KINDS: InsightKind[] = [
  "trends",
  "funnel",
  "retention",
  "paths",
  "stickiness",
  "lifecycle",
  "funnel_correlation",
  "time_heatmap",
];

export const MATHS = [
  "total",
  "unique_users",
  "dau",
  "wau",
  "mau",
  "unique_sessions",
  "first_time",
  "sum",
  "avg",
  "min",
  "max",
  "median",
  "p75",
  "p90",
  "p95",
  "p99",
  "per_user_avg",
  "per_user_min",
  "per_user_max",
  "per_user_median",
  "per_user_p90",
  "per_user_p95",
  "per_user_p99",
] as const;

/** Maths that read a numeric `prop` (required), and the per-user ones where it is optional. */
export const PROP_MATHS = new Set([
  "sum",
  "avg",
  "min",
  "max",
  "median",
  "p75",
  "p90",
  "p95",
  "p99",
]);
export const needsProp = (math?: string) => !!math && PROP_MATHS.has(math);
export const takesProp = (math?: string) => needsProp(math) || !!math?.startsWith("per_user_");

export const OPS = [
  "eq",
  "neq",
  "in",
  "nin",
  "contains",
  "not_contains",
  "regex",
  "gt",
  "gte",
  "lt",
  "lte",
  "is_set",
  "is_not_set",
  "between",
  "before",
  "after",
] as const;
export const LIST_OPS = new Set(["in", "nin", "between"]);
export const NO_VALUE_OPS = new Set(["is_set", "is_not_set"]);

export const SCOPES = ["event", "user", "session", "group", "cohort", "kv"] as const;
export const INTERVALS: Interval[] = ["minute", "hour", "day", "week", "month", "year"];

export const DATE_PRESETS = [
  "-24h",
  "-7d",
  "-14d",
  "-28d",
  "-30d",
  "-90d",
  "-180d",
  "-1y",
] as const;

const KINDS_WITH_COMPARE = new Set(["trends", "funnel", "stickiness", "lifecycle"]);
export const takesCompare = (kind: InsightKind) => KINDS_WITH_COMPARE.has(kind);
const KINDS_WITH_BREAKDOWN = new Set([
  "trends",
  "funnel",
  "retention",
  "stickiness",
  "lifecycle",
  "funnel_correlation",
]);
export const takesBreakdown = (kind: InsightKind) => KINDS_WITH_BREAKDOWN.has(kind);
export const takesInterval = (kind: InsightKind) =>
  kind !== "paths" && kind !== "funnel_correlation" && kind !== "time_heatmap";

/** A new insight of `kind` with the defaults the builder starts from. */
export function defaultQuery(kind: InsightKind): InsightQuery {
  const date_range = { from: "-30d" };
  switch (kind) {
    case "trends":
      return {
        kind,
        date_range,
        interval: "day",
        series: [{ event: "$pageview", math: "total" }],
      };
    case "funnel":
      return {
        kind,
        date_range,
        series: [{ event: "$pageview" }, { event: "" }],
        funnel: { order: "ordered", window: { value: 14, unit: "day" }, viz: "steps" },
      };
    case "funnel_correlation":
      return {
        kind,
        date_range,
        series: [{ event: "$pageview" }, { event: "" }],
        funnel: { order: "ordered", window: { value: 14, unit: "day" } },
        correlation: { type: "events" },
      };
    case "retention":
      return {
        kind,
        date_range,
        interval: "day",
        series: [{ event: "$pageview" }, { event: "$pageview" }],
        retention: { type: "first_time", periods: 8 },
      };
    case "paths":
      return { kind, date_range, paths: { steps: 5, edge_limit: 20 } };
    case "stickiness":
      return { kind, date_range, interval: "day", series: [{ event: "$pageview" }] };
    case "lifecycle":
      return {
        kind,
        date_range: { from: "-8w" },
        interval: "week",
        series: [{ event: "$pageview" }],
      };
    case "time_heatmap":
      return {
        kind,
        date_range: { from: "-28d" },
        series: [{ event: "$any", math: "total" }],
        time_heatmap: { axes: "weekday_hour", aggregate: "sum" },
      };
  }
}

/** Switching kind keeps what carries over (range, filters, series events). */
export function switchKind(q: InsightQuery, kind: InsightKind): InsightQuery {
  const next = defaultQuery(kind);
  const series = q.series?.filter((s) => s.event);
  return {
    ...next,
    date_range: q.date_range,
    filters: q.filters,
    exclude_bots: q.exclude_bots,
    ...(next.series && series?.length
      ? {
          series:
            kind === "lifecycle" || kind === "stickiness"
              ? series.slice(0, 1).map((s) => ({ event: s.event }))
              : kind === "time_heatmap"
                ? series.slice(0, 1).map((s) => ({
                    event: s.event,
                    math: TH_MATHS.has(s.math ?? "total") ? (s.math ?? "total") : "total",
                    ...(s.prop ? { prop: s.prop } : {}),
                  }))
                : kind === "retention"
                  ? [series[0], series[1] ?? series[0]].map((s) => ({ event: s.event }))
                  : series.map((s) => ({
                      event: s.event,
                      ...(kind === "trends" ? { math: s.math } : {}),
                    })),
        }
      : {}),
  };
}

const blank = (v: unknown) =>
  v === undefined ||
  v === null ||
  v === "" ||
  (Array.isArray(v) && v.length === 0) ||
  (typeof v === "object" && !Array.isArray(v) && Object.keys(v as object).length === 0);

/** Deep copy without empty strings, empty arrays/objects and null (all optional in the AST). */
function prune(v: unknown): unknown {
  if (Array.isArray(v)) return v.map(prune);
  if (v && typeof v === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, x] of Object.entries(v)) {
      // a filter value may legitimately be "" or false; keep those
      const p = k === "value" ? x : prune(x);
      if (k === "value" ? p !== undefined : !blank(p)) out[k] = p;
    }
    return out;
  }
  return v;
}

/** The AST to send: UI-empty fields removed, kind-irrelevant options dropped, series without an event removed. */
export function normalize(q: InsightQuery): InsightQuery {
  const out = prune(q) as InsightQuery;
  const k = out.kind;
  if (out.series) {
    out.series = out.series.filter((s) => s.event?.trim());
    if (out.series.length === 0) delete out.series;
  }
  if (out.breakdown && !out.breakdown.prop) delete out.breakdown;
  if (!takesBreakdown(k)) delete out.breakdown;
  if (k !== "trends") {
    delete out.formula;
    delete out.trends;
  }
  if (k !== "funnel" && k !== "funnel_correlation" && !(k === "paths" && out.paths?.funnel_step))
    delete out.funnel;
  if (k !== "retention") delete out.retention;
  if (k !== "paths") delete out.paths;
  if (k !== "funnel_correlation") delete out.correlation;
  if (k !== "time_heatmap") delete out.time_heatmap;
  if (k === "paths" && !out.paths?.funnel_step) delete out.series;
  if (!takesInterval(k)) delete out.interval;
  if (!takesCompare(k)) {
    delete out.compare;
    delete out.compare_to;
  }
  if (out.compare_to) delete out.compare;
  return out;
}

/** What the server would refuse, as message keys for the builder; empty when the query can run. */
export function problems(q: InsightQuery): string[] {
  const n = normalize(q);
  const series = n.series ?? [];
  const out: string[] = [];
  if (!n.date_range?.from) out.push("insights.problem.range");
  if (n.kind === "paths") {
    if (n.paths?.funnel_step && series.length < 2) out.push("insights.problem.funnel_steps");
  } else if (series.length === 0) out.push("insights.problem.series");
  if ((n.kind === "funnel" || n.kind === "funnel_correlation") && series.length < 2)
    out.push("insights.problem.funnel_steps");
  if (n.kind === "lifecycle" && series.length !== 1) out.push("insights.problem.lifecycle");
  if (n.kind === "time_heatmap") {
    if (series.length > 1) out.push("th.problem.series");
    if (series.some((s) => !TH_MATHS.has(s.math ?? "total"))) out.push("th.problem.math");
    const axes = n.time_heatmap?.axes;
    const limit = axes === "date_hour" ? 92 : axes === "calendar" ? 1096 : null;
    const len = n.date_range?.from ? rangeSeconds(n.date_range) : null;
    if (limit && len !== null && len > limit * 86_400)
      out.push(axes === "date_hour" ? "th.problem.range_92" : "th.problem.range_3y");
  }
  if (n.kind === "retention" && series.length > 2) out.push("insights.problem.retention");
  if (series.some((s) => needsProp(s.math) && !s.prop)) out.push("insights.problem.prop");
  return out;
}

/** Maths a time heatmap cell takes (15 §3.2); the rest have no meaning per cell. */
export const TH_MATHS = new Set(["total", "unique_users", "unique_sessions", ...PROP_MATHS]);

/**
 * What the viewer adds at send time, never saved (15 §3.1, §3.4): the browser's zone as `date_range.timezone` when the
 * heatmap asks for the viewer's, and the locale's weekend for the summary rules when it differs from Sat/Sun.
 */
export function withViewer(
  q: InsightQuery,
  zone = viewerZone(),
  weekend = weekInfo(viewerLocale()).weekend,
): InsightQuery {
  if (q.kind !== "time_heatmap") return q;
  const th = q.time_heatmap ?? {};
  const isoWeekend = weekend.length !== 2 || weekend[0] !== 6 || weekend[1] !== 7;
  return {
    ...q,
    ...(th.timezone === "viewer" && zone
      ? { date_range: { ...q.date_range, timezone: zone } }
      : {}),
    ...(isoWeekend && !th.weekend ? { time_heatmap: { ...th, weekend } } : {}),
  };
}

/** Builder state ↔ `?q=` (JSON). A broken or foreign value falls back to the kind's defaults. */
export const encodeQuery = (q: InsightQuery) => JSON.stringify(normalize(q));

export function decodeQuery(raw: unknown, kind?: string): InsightQuery {
  const k = (KINDS as string[]).includes(kind ?? "") ? (kind as InsightKind) : "trends";
  if (typeof raw === "string" && raw) {
    try {
      const v = JSON.parse(raw) as InsightQuery;
      if (v && typeof v === "object" && KINDS.includes(v.kind) && v.date_range?.from) return v;
    } catch {
      // fall through to the defaults
    }
  } else if (raw && typeof raw === "object" && KINDS.includes((raw as InsightQuery).kind))
    return raw as InsightQuery;
  return defaultQuery(k);
}

const UNIT_S: Record<string, number> = {
  m: 60,
  h: 3600,
  d: 86_400,
  w: 7 * 86_400,
  M: 30 * 86_400,
  y: 365 * 86_400,
};
const INTERVAL_S: Record<Interval, number> = {
  minute: 60,
  hour: 3600,
  day: 86_400,
  week: 7 * 86_400,
  month: 30 * 86_400,
  year: 365 * 86_400,
};

/** Seconds since the epoch of a date range bound (relative `-30d`, a date or a datetime); `null` = now. */
export function boundSeconds(v: string | null | undefined, now = Date.now()): number | null {
  if (!v) return Math.floor(now / 1000);
  const rel = /^-(\d+)([mhdwMy])$/.exec(v);
  if (rel) return Math.floor(now / 1000) - Number(rel[1]) * UNIT_S[rel[2]];
  const t = Date.parse(v);
  return Number.isNaN(t) ? null : Math.floor(t / 1000);
}

/** Range length in seconds, or null when a bound cannot be read. */
export function rangeSeconds(r: DateRange, now = Date.now()): number | null {
  const from = boundSeconds(r.from, now);
  const to = boundSeconds(r.to, now);
  return from === null || to === null ? null : Math.max(to - from, 0);
}

/**
 * 08 §2.2 rule 1: the smallest human interval whose bucket count fits the chart (`buckets <= width_px`); minute only
 * for ranges up to 24 h (02 §10.2). Falls back to `day` when the range cannot be read.
 */
export function autoInterval(r: DateRange, widthPx: number, now = Date.now()): Interval {
  const len = rangeSeconds(r, now);
  if (len === null) return "day";
  for (const i of INTERVALS) {
    if (i === "minute" && len > 86_400) continue;
    if (len / INTERVAL_S[i] <= Math.max(widthPx, 1)) return i;
  }
  return "year";
}

/** A short text of a range for labels: `-30d` → "Last 30 days" keys are in the messages; dates stay as they are. */
export function isRelative(v: string | null | undefined) {
  return !!v && /^-(\d+)([mhdwMy])$/.test(v);
}
