// The widget catalog's blocks (15 §5.1, `Ket.Insights.Widgets`; owner item 3o): a `widget` tile of a view or
// dashboard draws one of these from the Ops its permissions guard. The Overview's blocks: the KPI strip whose
// selected KPI drives one large chart (`?metric=`, previous period dashed), one KPI, the top events, the top
// unresolved issues and the project's recent activity. Each loads, fails and retries on its own; a block the member
// cannot read is left out (the server already drops it; `widgetAllowed` covers the read-only fallback layout).
import { useQueryClient } from "@tanstack/react-query";
import { Link, useRouteContext } from "@tanstack/react-router";
import { type ReactNode, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import type { Columns } from "@/components/charts/data";
import { fmtBucket, fmtMicros } from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { type Column, DataGrid } from "@/components/data-grid";
import { type Range, rangeBounds, useUrlFilter } from "@/components/filter-bar";
import { formatKpi, KpiCard, KpiStrip } from "@/components/kpi";
import { Panel } from "@/components/page";
import { ChartSkeleton, EmptyState, ListSkeleton, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { ApiError, useOpQuery } from "@/lib/api";
import type { Tile } from "@/lib/dashboards";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

interface VolumeRow {
  event: string;
  count: number;
  users: number;
  bucket?: string | null;
}
interface SpendRow {
  window_start?: string;
  requests?: number;
  cost_micros?: number;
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

/** The widgets this dashboard draws, with their name in menus and tile headers. */
export const WIDGET_NAMES: Record<string, MessageKey> = {
  kpi_strip: "views.widget_kpi_strip",
  kpi: "views.widget_kpi",
  "events.top": "overview.top_events",
  "issues.top_unresolved": "overview.top_issues",
  "audit.recent": "overview.activity",
};

export type Metric = "events" | "ai_requests" | "ai_spend";
export const METRICS: Metric[] = ["events", "ai_requests", "ai_spend"];
const METRIC_PERM: Record<Metric, string> = {
  events: "events:read",
  ai_requests: "ai:read",
  ai_spend: "ai:read",
};
const metricsOf = (tile: Tile): Metric[] => {
  const c = tile.config ?? {};
  if (tile.widget === "kpi") return METRICS.filter((m) => m === c.metric);
  return Array.isArray(c.metrics)
    ? METRICS.filter((m) => (c.metrics as string[]).includes(m))
    : METRICS;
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
      return false;
  }
}

/** Sums of `value` per bucket start (epoch seconds), sorted; rows without a bucket are skipped. */
export function perBucket<R>(
  rows: R[],
  bucket: (r: R) => string | null | undefined,
  value: (r: R) => number | undefined,
): { xs: number[]; ys: number[] } {
  const m = new Map<number, number>();
  for (const r of rows) {
    const b = bucket(r);
    if (!b) continue;
    const x = Math.floor(new Date(b).getTime() / 1000);
    if (Number.isNaN(x)) continue;
    m.set(x, (m.get(x) ?? 0) + (value(r) ?? 0));
  }
  const xs = [...m.keys()].sort((a, b) => a - b);
  return { xs, ys: xs.map((x) => m.get(x) as number) };
}

const nowMinute = () => Math.floor(Date.now() / 60_000) * 60_000;

/** The range's bounds at the current minute, moving with the clock so an open tab stays live. */
function useBounds(range: Range) {
  const [minute, setMinute] = useState(nowMinute);
  useEffect(() => {
    const id = setInterval(() => setMinute(nowMinute()), 60_000);
    return () => clearInterval(id);
  }, []);
  // minute-rounded: the query keys stay put across renders
  return useMemo(() => rangeBounds(range, minute), [range, minute]);
}

const useScope = () => useRouteContext({ from: "/$org/$project/$env" });
const sum = (ys: number[]) => ys.reduce((a, b) => a + b, 0);
const is403 = (e: unknown) => e instanceof ApiError && e.status === 403;

/** The Ops each widget reads, refetched by a dashboard's refresh. */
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
  const first = useRef(refresh);
  useEffect(() => {
    if (refresh === first.current) return;
    for (const op of WIDGET_OPS[tile.widget ?? ""] ?? [])
      void qc.invalidateQueries({ queryKey: [op] });
  }, [refresh, tile.widget, qc]);
  const name = WIDGET_NAMES[tile.widget ?? ""];
  const title = tile.title || (name ? t(name) : "");
  const floating = menu && <div className="absolute end-2 top-2 z-10">{menu}</div>;
  switch (tile.widget) {
    case "kpi_strip":
      return (
        <>
          {floating}
          <KpiStripWidget metrics={metricsOf(tile)} range={range} height={height} />
        </>
      );
    case "kpi":
      return (
        <>
          {floating}
          <KpiWidget metric={metricsOf(tile)[0] ?? "events"} range={range} />
        </>
      );
    case "events.top":
      return <TopEvents title={title} range={range} limit={limitOf(tile, 10)} menu={menu} />;
    case "issues.top_unresolved":
      return <TopIssues title={title} limit={limitOf(tile, 5)} menu={menu} />;
    case "audit.recent":
      return <RecentActivity title={title} limit={limitOf(tile, 8)} menu={menu} />;
    default:
      return (
        <Panel className="flex h-full items-center justify-center p-4">
          {floating}
          <EmptyState variant="error" title={t("views.widget_unknown")} />
        </Panel>
      );
  }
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

const limitOf = (tile: Tile, d: number) =>
  typeof tile.config?.limit === "number" ? tile.config.limit : d;

/** A widget's frame: the tile panel with its 44 header (title, then actions right) and a scrolling body. */
function WidgetPanel({
  title,
  actions,
  menu,
  children,
}: {
  title: string;
  actions?: ReactNode;
  menu?: ReactNode;
  children: ReactNode;
}) {
  return (
    <Panel className="flex h-full min-h-0 flex-col overflow-hidden">
      <header className="flex h-11 shrink-0 items-center gap-2 ps-4 pe-2">
        <h2 className="min-w-0 truncate text-section" title={title}>
          {title}
        </h2>
        <div className="ms-auto flex shrink-0 items-center gap-1">
          {actions}
          {menu}
        </div>
      </header>
      <div className="flex min-h-0 flex-1 flex-col overflow-auto">{children}</div>
    </Panel>
  );
}

function ViewAll({ to }: { to: string }) {
  return (
    <Button size="xs" variant="ghost" render={<Link to={to as "/"} />}>
      {t("overview.view_all")}
    </Button>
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
}

/** The KPIs of `metrics` the member may read, over the range and the previous one. */
function useKpis(metrics: Metric[], range: Range) {
  const { project, env } = useScope();
  const b = useBounds(range);
  const events = metrics.includes("events") && can(project, "events:read");
  const ai = metrics.some((m) => m !== "events") && can(project, "ai:read");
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

  const series = <R,>(
    rows: R[] | undefined,
    bucket: (r: R) => string | null | undefined,
    value: (r: R) => number | undefined,
  ) => perBucket(rows ?? [], bucket, value);
  const ev = series(
    cur.data?.rows,
    (r) => r.bucket,
    (r) => r.count,
  );
  const evPrev = series(
    prev.data?.rows,
    (r) => r.bucket,
    (r) => r.count,
  );
  const req = series(
    spend.data?.rows,
    (r) => r.window_start,
    (r) => r.requests,
  );
  const reqPrev = series(
    spendPrev.data?.rows,
    (r) => r.window_start,
    (r) => r.requests,
  );
  const cost = series(
    spend.data?.rows,
    (r) => r.window_start,
    (r) => r.cost_micros,
  );
  const costPrev = series(
    spendPrev.data?.rows,
    (r) => r.window_start,
    (r) => r.cost_micros,
  );
  const total = (rows: VolumeRow[] | undefined) => sum((rows ?? []).map((r) => r.count ?? 0));

  // a 403 on the events side drops its KPI; the widget says "no access" once when nothing is left
  const eventsOk = events && !is403(cur.error) && !is403(prev.error);
  const all: (Kpi & { on: boolean })[] = [
    {
      id: "events",
      label: t("overview.kpi_events"),
      on: eventsOk,
      q: cur,
      // the whole window, bucketed or not (a server without buckets still totals)
      value: cur.data ? total(cur.data.rows) : undefined,
      previous: prev.data ? total(prev.data.rows) : undefined,
      series: ev,
      prevSeries: evPrev,
      format: formatKpi,
    },
    {
      id: "ai_requests",
      label: t("overview.kpi_ai_requests"),
      on: ai,
      q: spend,
      value: spend.data ? sum(req.ys) : undefined,
      previous: spendPrev.data ? sum(reqPrev.ys) : undefined,
      series: req,
      prevSeries: reqPrev,
      format: formatKpi,
    },
    {
      id: "ai_spend",
      label: t("overview.kpi_ai_spend"),
      on: ai,
      q: spend,
      value: spend.data ? sum(cost.ys) : undefined,
      previous: spendPrev.data ? sum(costPrev.ys) : undefined,
      series: cost,
      prevSeries: costPrev,
      format: (n) => fmtMicros(n),
    },
  ];
  return { kpis: all.filter((k) => k.on && metrics.includes(k.id)), bounds: b };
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
}: {
  metrics: Metric[];
  range: Range;
  height?: number;
}) {
  const { org, project, env } = useScope();
  const [metricParam, setMetric] = useUrlFilter("metric");
  const { kpis: shown, bounds: b } = useKpis(metrics, range);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const timeZone = project.timezone;
  const selected = shown.find((k) => k.id === metricParam) ?? shown[0];
  const { panel, plot: chartPx } = useFillHeight(height !== undefined);
  if (!selected)
    return (
      <Panel className="flex h-full items-center justify-center">
        <NoAccess />
      </Panel>
    );

  const cols: Columns = {
    xs: selected.series.xs,
    ys: [selected.series.ys],
    labels: [selected.label],
  };
  const compare: Columns = {
    xs: selected.prevSeries.xs,
    ys: [selected.prevSeries.ys],
    labels: [t("overview.previous_period")],
  };
  const fmtX = (x: number) => fmtBucket(x, b.interval, timeZone);
  const tableRows = () => cols.xs.map((x, i) => [fmtX(x), selected.format(cols.ys[0][i] ?? 0)]);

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
            exact={k.id === "ai_spend" ? (n) => fmtMicros(n) : formatNumber}
            loading={k.q.isPending}
            error={k.q.isError}
            selected={k.id === selected.id}
            onSelect={
              shown.length > 1
                ? () => setMetric(k.id === shown[0].id ? undefined : k.id)
                : undefined
            }
          />
        ))}
      </KpiStrip>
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
                interval={b.interval}
                timeZone={timeZone}
                format={selected.format}
              />
            )}
          </ChartFrame>
        )}
      </Panel>
    </div>
  );
}

function KpiWidget({ metric, range }: { metric: Metric; range: Range }) {
  const k = useKpis([metric], range).kpis[0];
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
        exact={k.id === "ai_spend" ? (n) => fmtMicros(n) : formatNumber}
        loading={k.q.isPending}
        error={k.q.isError}
      />
    </div>
  );
}

function TopEvents({
  title,
  range,
  limit,
  menu,
}: {
  title: string;
  range: Range;
  limit: number;
  menu?: ReactNode;
}) {
  const { org, project, env } = useScope();
  const b = useBounds(range);
  // live analytics: never stale (08 §2.6). The op's max limit, so the list ranks every name. 7 days is the
  // server's default window, so the default range asks without bounds.
  const q = useOpQuery<{ rows: VolumeRow[] }>(
    "events.volume",
    {
      env_id: env.id,
      interval: "total",
      limit: 10_000,
      ...(range === "7d" ? {} : { from: b.from, to: b.to }),
    },
    { staleTime: 0 },
  );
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
    <WidgetPanel
      title={title}
      menu={menu}
      actions={<ViewAll to={`/${org.slug}/${project.slug}/${env.slug}/events/explore`} />}
    >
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

function TopIssues({ title, limit, menu }: { title: string; limit: number; menu?: ReactNode }) {
  const { org, project, env } = useScope();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const q = useOpQuery<{ issues?: IssueRow[] }>("issues.list", {
    env_id: env.id,
    status: "unresolved",
    sort: "priority",
    limit,
  });
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/issues`} />}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="m-3" />
      ) : q.isPending ? (
        <div className="px-4 pb-4">
          <ListSkeleton rows={Math.min(limit, 5)} />
        </div>
      ) : (q.data?.issues ?? []).length === 0 ? (
        <div className="flex flex-1 items-center justify-center">
          <EmptyState variant="no-results" title={t("overview.no_issues")} />
        </div>
      ) : (
        <ul className="divide-y border-t">
          {(q.data?.issues ?? []).map((i) => (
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
      )}
    </WidgetPanel>
  );
}

function RecentActivity({
  title,
  limit,
  menu,
}: {
  title: string;
  limit: number;
  menu?: ReactNode;
}) {
  const { org, project } = useScope();
  const q = useOpQuery<{ entries?: AuditRow[] }>("audit.list", {
    org_id: org.id,
    project: project.id,
    limit,
  });
  return (
    <WidgetPanel title={title} menu={menu}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="m-3" />
      ) : q.isPending ? (
        <div className="px-4 pb-4">
          <ListSkeleton rows={Math.min(limit, 6)} />
        </div>
      ) : (q.data?.entries ?? []).length === 0 ? (
        <div className="flex flex-1 items-center justify-center">
          <EmptyState variant="no-results" title={t("overview.no_activity")} />
        </div>
      ) : (
        <ol className="divide-y border-t">
          {(q.data?.entries ?? []).map((e) => (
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
      )}
    </WidgetPanel>
  );
}
