// The widget catalog's blocks (15 §5.1, `Ket.Insights.Widgets`; owner item 3o, #285): a `widget` tile of a view or
// dashboard draws one of these. Inside a view or dashboard their data comes from the tile's `dashboards.run`
// groups (`view-run.tsx`); the Overview's first blocks (KPIs of events and AI, top events, top issues, recent
// activity) still call their Ops themselves where there is no run (the read-only fallback, a failed run). Each
// block loads, fails and retries on its own; a block the member cannot read is left out (the server already drops
// it; `widgetAllowed` covers the read-only fallback layout). The area blocks live in `widgets-area.tsx`.
import { useQueryClient } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { type ReactNode, useCallback, useEffect, useRef, useState } from "react";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import type { Columns } from "@/components/charts/data";
import {
  fmtBucket,
  fmtDuration,
  fmtMicros,
  fmtMicrosCompact,
  fmtRatio,
} from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { type Column, DataGrid } from "@/components/data-grid";
import { type Range, useUrlFilter } from "@/components/filter-bar";
import { formatKpi, KpiCard, KpiStrip } from "@/components/kpi";
import { Panel } from "@/components/page";
import { ChartSkeleton, EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { useOpQuery } from "@/lib/api";
import type { Tile } from "@/lib/dashboards";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { groupsOf, type RunGroup } from "@/lib/views";
import { type GroupQuery, groupQuery, staleSince, type TileRun, useTileRun } from "./view-run";
import {
  is403,
  limitOf,
  periodGroups,
  sum,
  useBase,
  useBounds,
  useScope,
  ViewAll,
  WidgetPanel,
  WidgetState,
} from "./widget-parts";
import { AREA_WIDGETS, AreaWidget, areaAllowed } from "./widgets-area";

export { useBounds } from "./widget-parts";

interface VolumeRow {
  event: string;
  count: number;
  users: number;
  bucket?: string | null;
}
interface SpendRow {
  window_start?: string;
  requests?: number;
  tokens?: number;
  cost_micros?: number;
}
interface CacheRow {
  requests?: number;
  cache_hits?: number;
}
interface IssueRow {
  id: string;
  short_id?: string;
  title?: string;
  level?: string;
  status?: string;
  substatus?: string;
  times_seen?: number;
  last_seen_at?: string;
}
interface AuditRow {
  id: string;
  at?: string;
  op?: string;
  actor_id?: string;
  actor_kind?: string;
  resource_id?: string | null;
  via?: string | null;
}
interface WebOverview {
  visitors?: number;
  pageviews?: number;
  sessions?: number;
  bounce_rate?: number | null;
  avg_session_duration?: number | null;
}
interface WebPoint {
  ts: number;
  visitors?: number;
  pageviews?: number;
  sessions?: number;
}
export interface WebResult {
  interval?: string;
  timezone?: string;
  overview?: WebOverview & { goals?: Record<string, unknown>[] };
  series?: WebPoint[];
  tables?: Record<string, Record<string, string | number | null>[]>;
  vitals?: Record<string, unknown>;
  compare?: { overview?: WebOverview; series?: WebPoint[] } | null;
}
interface HealthRow {
  users?: number;
  crashed_users?: number;
  sessions?: number;
  crashed_sessions?: number;
}
interface FeedbackRow {
  rating?: number | null;
  rating_scale?: number | null;
  estimated_score?: number | null;
}
type RevenuePoint = Record<string, number | string | null> & { ts: number };

/** The KPIs a dashboard draws (15 §5.1), in the order the add-tile menu lists them. */
export const METRICS = [
  "events",
  "active_users",
  "visitors",
  "pageviews",
  "sessions",
  "bounce_rate",
  "session_duration",
  "ai_requests",
  "ai_spend",
  "ai_tokens",
  "ai_cache_hit",
  "crash_free_users",
  "crash_free_sessions",
  "open_issues",
  "new_issues",
  "regressions",
  "feedback_count",
  "feedback_score",
  "experiments_running",
  "mrr",
  "arr",
  "churn",
] as const;
export type Metric = (typeof METRICS)[number];

/** The permission a KPI's data needs (as `Ket.Insights.Widgets`). */
export const METRIC_PERM: Record<Metric, string> = {
  events: "events:read",
  active_users: "insights:read",
  visitors: "insights:read",
  pageviews: "insights:read",
  sessions: "insights:read",
  bounce_rate: "insights:read",
  session_duration: "insights:read",
  ai_requests: "ai:read",
  ai_spend: "ai:read",
  ai_tokens: "ai:read",
  ai_cache_hit: "ai:read",
  crash_free_users: "releases:read",
  crash_free_sessions: "releases:read",
  open_issues: "issues:read",
  new_issues: "issues:read",
  regressions: "issues:read",
  feedback_count: "feedback:read",
  feedback_score: "feedback:read",
  experiments_running: "experiments:read",
  mrr: "insights:read",
  arr: "insights:read",
  churn: "insights:read",
};

export const kpiLabel = (m: Metric) =>
  t(
    (m === "events" || m === "ai_requests" || m === "ai_spend"
      ? `overview.kpi_${m}`
      : `views.kpi.${m}`) as MessageKey,
  );

/** The widgets this dashboard draws, with their name in menus and tile headers. */
export const WIDGET_NAMES: Record<string, MessageKey> = {
  kpi_strip: "views.widget_kpi_strip",
  kpi: "views.widget_kpi",
  "events.top": "overview.top_events",
  "issues.top_unresolved": "overview.top_issues",
  "audit.recent": "overview.activity",
  ...AREA_WIDGETS,
};

const isMetric = (m: unknown): m is Metric => METRICS.includes(m as Metric);
const metricsOf = (tile: Tile): Metric[] => {
  const c = tile.config ?? {};
  if (tile.widget === "kpi") return isMetric(c.metric) ? [c.metric] : [];
  return Array.isArray(c.metrics)
    ? (c.metrics as unknown[]).filter(isMetric)
    : ["events", "ai_requests", "ai_spend"];
};

type Scope = { permissions: string[] };

/** Whether the member may read a widget tile's data (one of its permissions, as `Ket.Insights.Widgets`). */
export function widgetAllowed(tile: Tile, project: Scope, org: Scope): boolean {
  switch (tile.widget) {
    case "kpi_strip":
    case "kpi":
      return metricsOf(tile).some((m) => can(project, METRIC_PERM[m]));
    case "events.top":
      return can(project, "events:read");
    case "issues.top_unresolved":
      return can(project, "issues:read");
    case "audit.recent":
      return can(org, "audit:read");
    default:
      return areaAllowed(tile.widget ?? "", project);
  }
}

/** Sums of `value` per bucket start (epoch seconds), sorted; rows without a bucket are skipped. */
export function perBucket<R>(
  rows: R[],
  bucket: (r: R) => string | number | null | undefined,
  value: (r: R) => number | null | undefined,
): { xs: number[]; ys: number[] } {
  const m = new Map<number, number>();
  for (const r of rows) {
    const b = bucket(r);
    if (b == null || b === "") continue;
    // numbers are epoch seconds (or ms), strings ISO dates
    const x =
      typeof b === "number"
        ? Math.floor(b > 1e12 ? b / 1000 : b)
        : Math.floor(new Date(b).getTime() / 1000);
    if (Number.isNaN(x)) continue;
    m.set(x, (m.get(x) ?? 0) + (value(r) ?? 0));
  }
  const xs = [...m.keys()].sort((a, b) => a - b);
  return { xs, ys: xs.map((x) => m.get(x) as number) };
}

/** Whether the media query matches, following changes (the tile height applies from `lg`). */
export function useMedia(q: string): boolean {
  const [on, setOn] = useState(() => typeof matchMedia === "function" && matchMedia(q).matches);
  useEffect(() => {
    if (typeof matchMedia !== "function") return;
    const m = matchMedia(q);
    const sync = () => setOn(m.matches);
    sync();
    m.addEventListener("change", sync);
    return () => m.removeEventListener("change", sync);
  }, [q]);
  return on;
}

/** The Ops each self-fetching widget reads, refetched by a dashboard's refresh. */
const WIDGET_OPS: Record<string, string[]> = {
  kpi_strip: ["events.volume", "ai_spend.query"],
  kpi: ["events.volume", "ai_spend.query"],
  "events.top": ["events.volume"],
  "issues.top_unresolved": ["issues.list"],
  "audit.recent": ["audit.list"],
};

/** One widget tile's body, filling its grid cell (`height`: the cell's px from `lg`, else undefined). */
export function WidgetBody({
  tile,
  range,
  height,
  menu,
  refresh = 0,
}: {
  tile: Tile;
  range: Range;
  height?: number;
  /** a change refetches the widget's data (the dashboard's or the tile's refresh) */
  refresh?: number;
  /** the tile's menu: in the widget's header, or floating top right over a KPI block */
  menu?: ReactNode;
}): ReactNode {
  const qc = useQueryClient();
  const { ref, run: tileRun, inRun } = useTileRun(tile.id);
  // a failed run falls back to the widgets that can read their own data
  const run = tileRun && !tileRun.error ? tileRun : undefined;
  const first = useRef(refresh);
  useEffect(() => {
    if (refresh === first.current) return;
    if (inRun) void qc.invalidateQueries({ queryKey: ["dashboards.run"] });
    for (const op of WIDGET_OPS[tile.widget ?? ""] ?? [])
      void qc.invalidateQueries({ queryKey: [op] });
  }, [refresh, tile.widget, qc, inRun]);
  const name = WIDGET_NAMES[tile.widget ?? ""];
  const title = tile.title || (name ? t(name) : "");
  const floating = menu && <div className="absolute end-2 top-2 z-10">{menu}</div>;
  const own = !run && !(inRun && !tileRun?.error);
  const body = (() => {
    switch (tile.widget) {
      case "kpi_strip":
        return (
          <>
            {floating}
            <KpiStripWidget
              metrics={metricsOf(tile)}
              range={range}
              height={height}
              run={run}
              own={own}
            />
          </>
        );
      case "kpi":
        return (
          <>
            {floating}
            <KpiWidget metric={metricsOf(tile)[0] ?? "events"} range={range} run={run} own={own} />
          </>
        );
      case "events.top":
        return (
          <TopEvents
            title={title}
            range={range}
            limit={limitOf(tile, 10)}
            menu={menu}
            run={run}
            own={own}
          />
        );
      case "issues.top_unresolved":
        return <TopIssues title={title} limit={limitOf(tile, 5)} menu={menu} run={run} own={own} />;
      case "audit.recent":
        return (
          <RecentActivity title={title} limit={limitOf(tile, 8)} menu={menu} run={run} own={own} />
        );
      default:
        if (tile.widget && AREA_WIDGETS[tile.widget])
          return <AreaWidget tile={tile} title={title} menu={menu} run={tileRun} range={range} />;
        return (
          <Panel className="flex h-full items-center justify-center p-4">
            {floating}
            <EmptyState variant="error" title={t("views.widget_unknown")} />
          </Panel>
        );
    }
  })();
  // swr results are older than the cache window and are being refreshed: the tile shows its age (15 §5.8)
  const since = staleSince(run?.groups);
  return (
    <div ref={ref} className="relative h-full">
      {body}
      {since && (
        <time
          dateTime={since}
          title={formatDateTime(since)}
          className="pointer-events-none absolute end-2 bottom-1 text-muted-foreground text-xs"
        >
          {t("views.updated_ago", { ago: formatAgo(since) })}
        </time>
      )}
    </div>
  );
}

interface Kpi {
  id: Metric;
  label: string;
  q: { isPending: boolean; isError: boolean; error: unknown; refetch: () => unknown };
  value: number | undefined;
  previous: number | undefined;
  series: { xs: number[]; ys: number[] };
  prevSeries: { xs: number[]; ys: number[] };
  format: (n: number) => string;
  exact?: (n: number) => string;
  higherIsBetter?: boolean;
  /** a period to compare with exists for this KPI */
  compare: boolean;
  interval?: string;
}

const EMPTY = { xs: [] as number[], ys: [] as number[] };
const pctOf = (n: number) => fmtRatio(n);
type Q = GroupQuery<unknown>;
const AI_SPEND: Metric[] = ["ai_requests", "ai_spend", "ai_tokens"];
const merge = (...qs: (Q | undefined)[]): Kpi["q"] => {
  const list = qs.filter((q): q is Q => !!q);
  const failed = list.find((q) => q.isError);
  return {
    isPending: !failed && list.some((q) => q.isPending),
    isError: !!failed,
    error: failed?.error ?? null,
    refetch: () => {
      for (const q of list) q.refetch();
    },
  };
};

/** A tile's KPIs from its run's groups (15 §5.8): every family the catalog has. */
export function kpisFromRun(metrics: Metric[], run: TileRun): Kpi[] {
  const out: Kpi[] = [];
  const pair = (op: string, where?: (i: Record<string, unknown>) => boolean) => {
    const [cur, prev] = periodGroups(run, op, where);
    return [
      groupQuery<unknown>(run, cur),
      prev ? groupQuery<unknown>(run, prev) : undefined,
    ] as const;
  };
  const one = (op: string, where?: (i: Record<string, unknown>) => boolean) =>
    groupQuery<unknown>(run, groupsOf(run.groups, op, where)[0]);

  const [volCur, volPrev] = pair("events.volume", (i) => i.interval !== "total");
  const [spendCur, spendPrev] = pair("ai_spend.query", (i) => !i.group_by);
  const [cacheCur, cachePrev] = pair("ai_spend.cache", (i) => !i.group_by);
  const web = one("insights.web");
  const health = one("release_health.get", (i) => i.limit == null);
  const feedback = one("feedback.list", (i) => i.since != null);
  const experiments = one("experiments.list", (i) => i.status === "running");

  for (const m of metrics) {
    const base = { id: m, label: kpiLabel(m), prevSeries: EMPTY, compare: true };
    switch (m) {
      case "events": {
        const rows = (q?: Q) => ((q?.data as { rows?: VolumeRow[] })?.rows ?? []) as VolumeRow[];
        out.push({
          ...base,
          q: merge(volCur, volPrev),
          value: volCur.data ? sum(rows(volCur).map((r) => r.count ?? 0)) : undefined,
          previous: volPrev?.data ? sum(rows(volPrev).map((r) => r.count ?? 0)) : undefined,
          series: perBucket(
            rows(volCur),
            (r) => r.bucket,
            (r) => r.count,
          ),
          prevSeries: perBucket(
            rows(volPrev),
            (r) => r.bucket,
            (r) => r.count,
          ),
          format: formatKpi,
        });
        break;
      }
      case "ai_requests":
      case "ai_spend":
      case "ai_tokens": {
        const field =
          m === "ai_requests" ? "requests" : m === "ai_tokens" ? "tokens" : "cost_micros";
        const rows = (q?: Q) => ((q?.data as { rows?: SpendRow[] })?.rows ?? []) as SpendRow[];
        const s = perBucket(
          rows(spendCur),
          (r) => r.window_start,
          (r) => r[field],
        );
        const p = perBucket(
          rows(spendPrev),
          (r) => r.window_start,
          (r) => r[field],
        );
        out.push({
          ...base,
          q: merge(spendCur, spendPrev),
          value: spendCur.data ? sum(rows(spendCur).map((r) => r[field] ?? 0)) : undefined,
          previous: spendPrev?.data ? sum(rows(spendPrev).map((r) => r[field] ?? 0)) : undefined,
          series: s,
          prevSeries: p,
          format: m === "ai_spend" ? (n) => fmtMicros(n) : formatKpi,
          exact: m === "ai_spend" ? (n) => fmtMicros(n) : formatNumber,
        });
        break;
      }
      case "ai_cache_hit": {
        const rate = (q?: Q) => {
          const rows = ((q?.data as { rows?: CacheRow[] })?.rows ?? []) as CacheRow[];
          const req = sum(rows.map((r) => r.requests ?? 0));
          return q?.data && req > 0 ? sum(rows.map((r) => r.cache_hits ?? 0)) / req : undefined;
        };
        out.push({
          ...base,
          q: merge(cacheCur, cachePrev),
          value: rate(cacheCur),
          previous: rate(cachePrev),
          series: EMPTY,
          format: pctOf,
          exact: pctOf,
        });
        break;
      }
      case "active_users":
      case "visitors":
      case "pageviews":
      case "sessions":
      case "bounce_rate":
      case "session_duration": {
        const d = web.data as WebResult | undefined;
        const field = m === "active_users" ? "visitors" : m;
        const pick = (o?: WebOverview) =>
          o == null
            ? undefined
            : field === "session_duration"
              ? (o.avg_session_duration ?? undefined)
              : field === "bounce_rate"
                ? (o.bounce_rate ?? undefined)
                : o[field as "visitors"];
        const counts = field === "visitors" || field === "pageviews" || field === "sessions";
        const series = (pts?: WebPoint[]) =>
          counts
            ? perBucket(
                pts ?? [],
                (p) => p.ts,
                (p) => p[field as "visitors"],
              )
            : EMPTY;
        out.push({
          ...base,
          q: merge(web),
          value: pick(d?.overview),
          previous: pick(d?.compare?.overview),
          series: series(d?.series),
          prevSeries: series(d?.compare?.series),
          interval: d?.interval,
          format:
            field === "bounce_rate"
              ? pctOf
              : field === "session_duration"
                ? (n) => fmtDuration(n)
                : formatKpi,
          higherIsBetter: field !== "bounce_rate",
        });
        break;
      }
      case "crash_free_users":
      case "crash_free_sessions": {
        const rows = ((health.data as { releases?: HealthRow[] })?.releases ?? []) as HealthRow[];
        const users = m === "crash_free_users";
        const all = sum(rows.map((r) => (users ? r.users : r.sessions) ?? 0));
        const bad = sum(rows.map((r) => (users ? r.crashed_users : r.crashed_sessions) ?? 0));
        out.push({
          ...base,
          q: merge(health),
          value: health.data && all > 0 ? 1 - bad / all : undefined,
          previous: undefined,
          series: EMPTY,
          format: pctOf,
          exact: pctOf,
          compare: false,
        });
        break;
      }
      case "open_issues":
      case "new_issues":
      case "regressions": {
        const sub = m === "new_issues" ? "new" : m === "regressions" ? "regressed" : undefined;
        const q = one("issues.list", (i) => i.sort == null && i.substatus === sub);
        const d = q.data as { issues?: unknown[]; next?: string | null } | undefined;
        out.push({
          ...base,
          q: merge(q),
          value: d ? (d.issues ?? []).length : undefined,
          previous: undefined,
          series: EMPTY,
          // a full page reads "100+"
          format: (n) => (d?.next ? `${formatKpi(n)}+` : formatKpi(n)),
          higherIsBetter: false,
          compare: false,
        });
        break;
      }
      case "feedback_count":
      case "feedback_score": {
        const d = feedback.data as { feedback?: FeedbackRow[]; next?: string | null } | undefined;
        const rows = d?.feedback ?? [];
        const scores = rows.flatMap((r) =>
          r.rating != null && r.rating_scale
            ? [r.rating / r.rating_scale]
            : r.estimated_score != null
              ? [r.estimated_score]
              : [],
        );
        out.push({
          ...base,
          q: merge(feedback),
          value: d
            ? m === "feedback_count"
              ? rows.length
              : scores.length
                ? sum(scores) / scores.length
                : undefined
            : undefined,
          previous: undefined,
          series: EMPTY,
          format:
            m === "feedback_count" ? (n) => (d?.next ? `${formatKpi(n)}+` : formatKpi(n)) : pctOf,
          compare: false,
        });
        break;
      }
      case "experiments_running": {
        const d = experiments.data as { experiments?: unknown[] } | undefined;
        out.push({
          ...base,
          q: merge(experiments),
          value: d ? (d.experiments ?? []).length : undefined,
          previous: undefined,
          series: EMPTY,
          format: formatKpi,
          compare: false,
        });
        break;
      }
      case "mrr":
      case "arr":
      case "churn": {
        const q = one("revenue.query", (i) => i.metric === m);
        const d = q.data as
          | { interval?: string; series?: { breakdown: string | null; data: RevenuePoint[] }[] }
          | undefined;
        const pts = d?.series?.find((s) => s.breakdown == null)?.data ?? [];
        const field = m === "churn" ? "customer_churn_rate" : m;
        const num = (p?: RevenuePoint) =>
          typeof p?.[field] === "number" ? (p[field] as number) : undefined;
        out.push({
          ...base,
          q: merge(q),
          value: num(pts[pts.length - 1]),
          previous: pts.length > 1 ? num(pts[0]) : undefined,
          series: perBucket(
            pts,
            (p) => p.ts,
            (p) => num(p),
          ),
          interval: d?.interval,
          format: m === "churn" ? pctOf : (n) => fmtMicrosCompact(n),
          exact: m === "churn" ? pctOf : (n) => fmtMicros(n),
          higherIsBetter: m !== "churn",
        });
        break;
      }
    }
  }
  return out;
}

/** The Overview's KPIs (events, AI) from their own Op calls: where a tile has no run. */
function useOwnKpis(metrics: Metric[], range: Range, enabled: boolean): Kpi[] {
  const { project, env } = useScope();
  const b = useBounds(range);
  const events = enabled && metrics.includes("events") && can(project, "events:read");
  const ai = enabled && metrics.some((m) => AI_SPEND.includes(m)) && can(project, "ai:read");
  const live = { staleTime: 0 };
  const volume = (from: string, to: string) =>
    ({ env_id: env.id, interval: b.interval, from, to, limit: 10_000 }) as const;
  const cur = useOpQuery<{ rows: VolumeRow[] }>("events.volume", volume(b.from, b.to), {
    ...live,
    enabled: events,
  });
  const prev = useOpQuery<{ rows: VolumeRow[] }>("events.volume", volume(b.prevFrom, b.prevTo), {
    ...live,
    enabled: events,
  });
  const spendIn = (from: string, to: string) => ({ env_id: env.id, period: b.interval, from, to });
  const spend = useOpQuery<{ rows: SpendRow[] }>("ai_spend.query", spendIn(b.from, b.to), {
    ...live,
    enabled: ai,
  });
  const spendPrev = useOpQuery<{ rows: SpendRow[] }>(
    "ai_spend.query",
    spendIn(b.prevFrom, b.prevTo),
    { ...live, enabled: ai },
  );
  if (!enabled) return [];
  // the same groups a run would give, so one reading of them serves both
  const grp = (op: string, from: string, q: typeof cur | typeof spend): RunGroup => ({
    op,
    input: { from, interval: b.interval },
    status: q.data ? "done" : q.isError ? "failed" : "running",
    result: q.data,
    error: q.isError
      ? {
          code: is403(q.error) ? "forbidden" : "failed",
          message: (q.error as Error)?.message ?? "",
        }
      : undefined,
  });
  const groups: RunGroup[] = [
    ...(events ? [grp("events.volume", b.prevFrom, prev), grp("events.volume", b.from, cur)] : []),
    ...(ai
      ? [grp("ai_spend.query", b.prevFrom, spendPrev), grp("ai_spend.query", b.from, spend)]
      : []),
  ];
  const refetch = () => {
    for (const q of [cur, prev, spend, spendPrev]) void q.refetch();
  };
  return kpisFromRun(
    metrics.filter((m) => (m === "events" ? events : AI_SPEND.includes(m) && ai)),
    { groups, pending: false, error: null, refetch },
  );
}

/** The KPIs of `metrics` the member may read: from the tile's run, or from their own calls. */
function useKpis(metrics: Metric[], range: Range, run: TileRun | undefined, own: boolean) {
  const { project } = useScope();
  const b = useBounds(range);
  const allowed = metrics.filter((m) => can(project, METRIC_PERM[m]));
  const mine = useOwnKpis(allowed, range, own);
  // a KPI whose Op the member may not call (403) is left out, like the server's hidden widgets
  if (own) return { kpis: mine.filter((k) => !is403(k.q.error)), interval: b.interval as string };
  if (!run) {
    // the run has not been asked yet: every KPI loads
    const loading = { isPending: true, isError: false, error: null, refetch: () => {} };
    return {
      kpis: allowed.map(
        (m): Kpi => ({
          id: m,
          label: kpiLabel(m),
          q: loading,
          value: undefined,
          previous: undefined,
          series: EMPTY,
          prevSeries: EMPTY,
          format: formatKpi,
          compare: true,
        }),
      ),
      interval: b.interval as string,
    };
  }
  const kpis = kpisFromRun(allowed, run).filter((k) => !is403(k.q.error));
  return { kpis, interval: b.interval as string };
}

/**
 * The plot height that makes the chart fill its panel: the panel's inner height less what the chart frame adds
 * around the plot (title, legend, axis), measured, so fonts and wrapping never clip the axis. 240 without a fixed
 * tile height (below `lg`, the tile takes its content's height).
 */
function useFillHeight(fixed: boolean) {
  const panel = useRef<HTMLDivElement>(null);
  const [plot, setPlot] = useState(240);
  const fitPlot = useCallback(() => {
    const el = panel.current;
    const frame = el?.firstElementChild as HTMLElement | null | undefined;
    const canvas = frame?.querySelector("canvas");
    const inner = (el?.clientHeight ?? 0) - 32;
    // only a drawn chart tells the frame's chrome (frame minus canvas), which does not depend on the plot height
    if (!fixed || !frame || !canvas || inner <= 0) return;
    const next = Math.max(96, Math.floor(inner - (frame.offsetHeight - canvas.offsetHeight)));
    setPlot((h) => (Math.abs(next - h) > 1 ? next : h));
  }, [fixed]);
  // the panel resizes with the tile; the frame when the chart mounts or the legend wraps
  useEffect(() => {
    const el = panel.current;
    if (!el || typeof ResizeObserver !== "function") return;
    const ro = new ResizeObserver(fitPlot);
    ro.observe(el);
    for (const child of el.children) ro.observe(child);
    fitPlot();
    return () => ro.disconnect();
  });
  return { panel, plot: fixed ? plot : 240 };
}

function KpiStripWidget({
  metrics,
  range,
  height,
  run,
  own,
}: {
  metrics: Metric[];
  range: Range;
  height?: number;
  run: TileRun | undefined;
  own: boolean;
}) {
  const { project } = useScope();
  const base = useBase();
  const [metricParam, setMetric] = useUrlFilter("metric");
  const { kpis: shown, interval } = useKpis(metrics, range, run, own);
  const timeZone = project.timezone;
  // only KPIs with a series drive the chart
  const charted = shown.filter((k) => k.series.xs.length > 0 || k.q.isPending || k.q.isError);
  const selected = charted.find((k) => k.id === metricParam) ?? charted[0];
  const { panel, plot: chartPx } = useFillHeight(height !== undefined);
  if (shown.length === 0)
    return (
      <Panel className="flex h-full items-center justify-center">
        <NoAccess />
      </Panel>
    );

  const bucket = selected?.interval ?? interval;
  const fmtX = (x: number) => fmtBucket(x, bucket, timeZone);
  const cols: Columns | null = selected
    ? { xs: selected.series.xs, ys: [selected.series.ys], labels: [selected.label] }
    : null;
  const compare: Columns | null = selected
    ? {
        xs: selected.prevSeries.xs,
        ys: [selected.prevSeries.ys],
        labels: [t("overview.previous_period")],
      }
    : null;
  const tableRows = () =>
    cols && selected ? cols.xs.map((x, i) => [fmtX(x), selected.format(cols.ys[0][i] ?? 0)]) : [];

  return (
    <div className="flex h-full min-h-0 flex-col gap-4">
      <KpiStrip label={t("overview.kpis")}>
        {shown.map((k) => (
          <KpiCard
            key={k.id}
            label={k.label}
            value={k.value}
            previous={k.previous}
            series={k.series.ys}
            format={k.format}
            exact={k.exact ?? formatNumber}
            higherIsBetter={k.higherIsBetter}
            compare={k.compare}
            loading={k.q.isPending}
            error={k.q.isError}
            selected={k.id === selected?.id}
            onSelect={
              charted.length > 1 && charted.includes(k)
                ? () => setMetric(k.id === charted[0].id ? undefined : k.id)
                : undefined
            }
          />
        ))}
      </KpiStrip>
      {selected && cols && (
        <Panel ref={panel} className="min-h-0 flex-1 overflow-hidden p-4">
          {selected.q.isError ? (
            <QueryError error={selected.q.error} retry={() => selected.q.refetch()} className="" />
          ) : selected.q.isPending ? (
            <ChartSkeleton height={chartPx} />
          ) : cols.xs.length === 0 ? (
            <EmptyState
              variant="first-run"
              title={t("overview.no_data")}
              action={
                selected.id === "events" ? (
                  <Button
                    size="sm"
                    variant="outline"
                    render={<Link to={`${base}/settings/ingest` as "/"} />}
                  >
                    {t("overview.setup_ingest")}
                  </Button>
                ) : undefined
              }
            />
          ) : (
            <ChartFrame
              label={t("overview.chart", { metric: selected.label })}
              title={selected.label}
              timeZone={timeZone}
              summary={t("overview.chart_summary", {
                metric: selected.label,
                total: selected.format(sum(selected.series.ys)),
              })}
              csv={() => ({ columns: ["", selected.label], rows: tableRows() })}
              table={() => (
                <DataTable
                  caption={selected.label}
                  columns={["", selected.label]}
                  rows={tableRows()}
                />
              )}
            >
              {(describedBy) => (
                <TimeSeries
                  cols={cols}
                  compare={compare}
                  mode="area"
                  height={chartPx}
                  label={t("overview.chart", { metric: selected.label })}
                  describedBy={describedBy}
                  interval={bucket}
                  timeZone={timeZone}
                  format={selected.format}
                />
              )}
            </ChartFrame>
          )}
        </Panel>
      )}
    </div>
  );
}

function KpiWidget({
  metric,
  range,
  run,
  own,
}: {
  metric: Metric;
  range: Range;
  run: TileRun | undefined;
  own: boolean;
}) {
  const k = useKpis([metric], range, run, own).kpis[0];
  if (!k)
    return (
      <Panel className="flex h-full items-center justify-center">
        <NoAccess />
      </Panel>
    );
  return (
    <div className="h-full *:h-full">
      <KpiCard
        label={k.label}
        value={k.value}
        previous={k.previous}
        series={k.series.ys}
        format={k.format}
        exact={k.exact ?? formatNumber}
        higherIsBetter={k.higherIsBetter}
        compare={k.compare}
        loading={k.q.isPending}
        error={k.q.isError}
      />
    </div>
  );
}

type Own = { run: TileRun | undefined; own: boolean };

function TopEvents({
  title,
  range,
  limit,
  menu,
  run,
  own,
}: { title: string; range: Range; limit: number; menu?: ReactNode } & Own) {
  const { env } = useScope();
  const base = useBase();
  const b = useBounds(range);
  // live analytics: never stale (08 §2.6). The op's max limit, so the list ranks every name. 7 days is the
  // server's default window, so the default range asks without bounds.
  const self = useOpQuery<{ rows: VolumeRow[] }>(
    "events.volume",
    {
      env_id: env.id,
      interval: "total",
      limit: 10_000,
      ...(range === "7d" ? {} : { from: b.from, to: b.to }),
    },
    { staleTime: 0, enabled: own },
  );
  const fromRun = groupQuery<{ rows: VolumeRow[] }>(
    run,
    groupsOf(run?.groups ?? [], "events.volume", (i) => i.interval === "total")[0],
  );
  const q = own ? self : fromRun;
  // the KPI strip already says "no access" for events
  if (is403(q.error)) return null;
  const columns: Column<VolumeRow>[] = [
    {
      id: "event",
      header: t("overview.event"),
      cell: (r) => <span className="font-mono text-mono">{r.event}</span>,
      title: (r) => r.event,
    },
    { id: "count", header: t("overview.count"), numeric: true, cell: (r) => formatNumber(r.count) },
    { id: "users", header: t("overview.users"), numeric: true, cell: (r) => formatNumber(r.users) },
  ];
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/events/explore`} />}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="m-3" />
      ) : (
        <DataGrid
          id="overview-top-events"
          controls={false}
          label={title}
          columns={columns}
          rows={q.data ? (q.data.rows ?? []).slice(0, limit) : undefined}
          rowKey={(r) => r.event}
          loading={q.isPending}
          empty={<EmptyState variant="first-run" title={t("overview.no_events")} />}
          // the tile panel is the frame: no second border inside it
          className="[&_[data-slot=grid-scroll]]:rounded-none [&_[data-slot=grid-scroll]]:border-0 [&_[data-slot=grid-scroll]]:border-t"
        />
      )}
    </WidgetPanel>
  );
}

function TopIssues({
  title,
  limit,
  menu,
  run,
  own,
}: { title: string; limit: number; menu?: ReactNode } & Own) {
  const { env } = useScope();
  const base = useBase();
  const self = useOpQuery<{ issues?: IssueRow[] }>(
    "issues.list",
    { env_id: env.id, status: "unresolved", sort: "priority", limit },
    { enabled: own },
  );
  const fromRun = groupQuery<{ issues?: IssueRow[] }>(
    run,
    groupsOf(run?.groups ?? [], "issues.list", (i) => i.sort === "priority")[0],
  );
  const q = own ? self : fromRun;
  const issues = (q.data?.issues ?? []).slice(0, limit);
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/issues`} />}>
      <WidgetState
        q={q}
        rows={issues.length}
        empty={t("overview.no_issues")}
        skeleton={Math.min(limit, 5)}
      >
        <ul className="divide-y border-t">
          {issues.map((i) => (
            <li key={i.id}>
              <Link
                to={`${base}/issues/${i.id}` as "/"}
                className="flex min-w-0 items-center gap-3 px-4 py-2.5 outline-none hover:bg-muted focus-visible:bg-muted"
              >
                <span className="flex min-w-0 flex-1 flex-col">
                  <span className="truncate font-medium" title={i.title}>
                    {i.title ?? i.short_id}
                  </span>
                  <span className="flex items-center gap-2 text-meta text-muted-foreground">
                    <span className="font-mono">{i.short_id}</span>
                    {i.last_seen_at && (
                      <time dateTime={i.last_seen_at} title={formatDateTime(i.last_seen_at)}>
                        {formatAgo(i.last_seen_at)}
                      </time>
                    )}
                  </span>
                </span>
                <StatusBadge status={i.substatus ?? i.status} />
                <span
                  className="w-14 text-end text-meta tabular-nums"
                  title={formatNumber(i.times_seen ?? 0)}
                >
                  {formatKpi(i.times_seen ?? 0)}
                </span>
              </Link>
            </li>
          ))}
        </ul>
      </WidgetState>
    </WidgetPanel>
  );
}

function RecentActivity({
  title,
  limit,
  menu,
  run,
  own,
}: { title: string; limit: number; menu?: ReactNode } & Own) {
  const { org, project } = useScope();
  const self = useOpQuery<{ entries?: AuditRow[] }>(
    "audit.list",
    { org_id: org.id, project: project.id, limit },
    { enabled: own },
  );
  const fromRun = groupQuery<{ entries?: AuditRow[] }>(
    run,
    groupsOf(run?.groups ?? [], "audit.list")[0],
  );
  const q = own ? self : fromRun;
  const entries = q.data?.entries ?? [];
  return (
    <WidgetPanel title={title} menu={menu}>
      <WidgetState
        q={q}
        rows={entries.length}
        empty={t("overview.no_activity")}
        skeleton={Math.min(limit, 6)}
      >
        <ol className="divide-y border-t">
          {entries.map((e) => (
            <li key={e.id} className="flex min-w-0 items-center gap-3 px-4 py-2.5">
              <span className="min-w-0 flex-1 truncate">
                <span className="text-muted-foreground">
                  {e.actor_kind ?? t("overview.someone")}
                </span>{" "}
                <span className="font-mono text-mono">{e.op}</span>
                {e.resource_id && <span className="text-muted-foreground"> · {e.resource_id}</span>}
              </span>
              {e.at && (
                <time
                  dateTime={e.at}
                  title={formatDateTime(e.at)}
                  className="shrink-0 text-meta text-muted-foreground"
                >
                  {formatAgo(e.at)}
                </time>
              )}
            </li>
          ))}
        </ol>
      </WidgetState>
    </WidgetPanel>
  );
}
