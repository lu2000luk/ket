// Env overview (08 §2.5 "/", DESIGN.md "Overview pages"): a KPI strip (events, AI requests, AI spend; value, delta
// vs the previous period, sparkline) whose selected tile drives one large chart with the previous period dashed,
// then the top events, the top unresolved issues and the project's recent activity. The range sits top right
// (`?range=`), the selected KPI in `?metric=`. Widgets the member cannot read are left out; each fails on its own.
import { createFileRoute, Link } from "@tanstack/react-router";
import { useEffect, useMemo, useState } from "react";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import type { Columns } from "@/components/charts/data";
import { fmtBucket, fmtMicros } from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { type Column, DataGrid } from "@/components/data-grid";
import { rangeBounds, TimeRangePicker, useRange, useUrlFilter } from "@/components/filter-bar";
import { formatKpi, KpiCard, KpiStrip } from "@/components/kpi";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { ChartSkeleton, EmptyState, ListSkeleton, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { ApiError, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/")({ component: Overview });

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

/** The current time rounded down to the minute, ticking every minute. */
function useMinute() {
  const [minute, setMinute] = useState(nowMinute);
  useEffect(() => {
    const id = setInterval(() => setMinute(nowMinute()), 60_000);
    return () => clearInterval(id);
  }, []);
  return minute;
}

const sum = (ys: number[]) => ys.reduce((a, b) => a + b, 0);
const is403 = (e: unknown) => e instanceof ApiError && e.status === 403;

type Metric = "events" | "ai_requests" | "ai_spend";

function Overview() {
  const { org, project, env } = Route.useRouteContext();
  const [range] = useRange("7d");
  // minute-rounded: the query keys stay put across renders, and move with the clock so an open tab stays live
  const minute = useMinute();
  const b = useMemo(() => rangeBounds(range, minute), [range, minute]);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const events = can(project, "events:read");
  const ai = can(project, "ai:read");

  return (
    <Page>
      <PageHeader
        title={t("overview.title", { env: env.name })}
        description={project.name}
        actions={<TimeRangePicker />}
      />
      {events || ai ? (
        <Metrics
          envId={env.id}
          bounds={b}
          events={events}
          ai={ai}
          timeZone={project.timezone}
          base={base}
        />
      ) : (
        <NoAccess />
      )}
      <div className="grid min-w-0 gap-6 lg:grid-cols-2">
        {events && <TopEvents envId={env.id} bounds={b} range={range} base={base} />}
        {can(project, "issues:read") && <TopIssues envId={env.id} base={base} />}
        {can(org, "audit:read") && (
          <div className="min-w-0 lg:col-span-2">
            <RecentActivity orgId={org.id} projectId={project.id} />
          </div>
        )}
      </div>
    </Page>
  );
}

function Metrics({
  envId,
  bounds: b,
  events,
  ai,
  timeZone,
  base,
}: {
  envId: string;
  bounds: ReturnType<typeof rangeBounds>;
  events: boolean;
  ai: boolean;
  timeZone: string;
  base: string;
}) {
  const [metricParam, setMetric] = useUrlFilter("metric");
  const live = { staleTime: 0 };
  const cur = useOpQuery<{ rows: VolumeRow[] }>(
    "events.volume",
    { env_id: envId, interval: b.interval, from: b.from, to: b.to, limit: 10_000 },
    { ...live, enabled: events },
  );
  const prev = useOpQuery<{ rows: VolumeRow[] }>(
    "events.volume",
    { env_id: envId, interval: b.interval, from: b.prevFrom, to: b.prevTo, limit: 10_000 },
    { ...live, enabled: events },
  );
  const spend = useOpQuery<{ rows: SpendRow[] }>(
    "ai_spend.query",
    { env_id: envId, period: b.interval, from: b.from, to: b.to },
    { ...live, enabled: ai },
  );
  const spendPrev = useOpQuery<{ rows: SpendRow[] }>(
    "ai_spend.query",
    { env_id: envId, period: b.interval, from: b.prevFrom, to: b.prevTo },
    { ...live, enabled: ai },
  );

  const ev = perBucket(
    cur.data?.rows ?? [],
    (r) => r.bucket,
    (r) => r.count,
  );
  const evPrev = perBucket(
    prev.data?.rows ?? [],
    (r) => r.bucket,
    (r) => r.count,
  );
  const req = perBucket(
    spend.data?.rows ?? [],
    (r) => r.window_start,
    (r) => r.requests,
  );
  const reqPrev = perBucket(
    spendPrev.data?.rows ?? [],
    (r) => r.window_start,
    (r) => r.requests,
  );
  const cost = perBucket(
    spend.data?.rows ?? [],
    (r) => r.window_start,
    (r) => r.cost_micros,
  );
  const costPrev = perBucket(
    spendPrev.data?.rows ?? [],
    (r) => r.window_start,
    (r) => r.cost_micros,
  );

  // a 403 on the events side drops its tile; the area says "no access" once when nothing is left
  const eventsOk = events && !is403(cur.error) && !is403(prev.error);

  const tiles: {
    id: Metric;
    label: string;
    on: boolean;
    q: typeof cur | typeof spend;
    value: number | undefined;
    previous: number | undefined;
    series: { xs: number[]; ys: number[] };
    prevSeries: { xs: number[]; ys: number[] };
    format: (n: number) => string;
  }[] = [
    {
      id: "events",
      label: t("overview.kpi_events"),
      on: eventsOk,
      q: cur,
      // the whole window, bucketed or not (a server without buckets still totals)
      value: cur.data ? sum((cur.data.rows ?? []).map((r) => r.count ?? 0)) : undefined,
      previous: prev.data ? sum((prev.data.rows ?? []).map((r) => r.count ?? 0)) : undefined,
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
  const shown = tiles.filter((k) => k.on);
  const selected = shown.find((k) => k.id === metricParam) ?? shown[0];
  if (!selected) return <NoAccess />;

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
    <Section>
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
      <Panel className="p-4">
        {selected.q.isError ? (
          <QueryError error={selected.q.error} retry={() => selected.q.refetch()} className="" />
        ) : selected.q.isPending ? (
          <ChartSkeleton height={240} />
        ) : cols.xs.length === 0 ? (
          <EmptyState
            variant="first-run"
            title={t("overview.no_data")}
            description={t("overview.no_data_body")}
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
            description={t("overview.chart_body")}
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
                height={240}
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
    </Section>
  );
}

function TopEvents({
  envId,
  bounds: b,
  range,
  base,
}: {
  envId: string;
  bounds: ReturnType<typeof rangeBounds>;
  range: string;
  base: string;
}) {
  // live analytics: never stale (08 §2.6). The op's max limit, so the list ranks every name. 7 days is the
  // server's default window, so the default range asks without bounds.
  const q = useOpQuery<{ rows: VolumeRow[] }>(
    "events.volume",
    {
      env_id: envId,
      interval: "total",
      limit: 10_000,
      ...(range === "7d" ? {} : { from: b.from, to: b.to }),
    },
    { staleTime: 0 },
  );
  // the KPI area already says "no access" for events
  if (is403(q.error)) return null;
  const columns: Column<VolumeRow>[] = [
    {
      id: "event",
      header: t("overview.event"),
      cell: (r) => <span className="font-mono text-mono">{r.event}</span>,
      title: (r) => r.event,
    },
    {
      id: "count",
      header: t("overview.count"),
      numeric: true,
      cell: (r) => formatNumber(r.count),
    },
    {
      id: "users",
      header: t("overview.users"),
      numeric: true,
      cell: (r) => formatNumber(r.users),
    },
  ];
  return (
    <Section
      title={t("overview.top_events")}
      description={t("overview.top_events_body")}
      actions={
        <Button size="xs" variant="ghost" render={<Link to={`${base}/events/explore` as "/"} />}>
          {t("overview.view_all")}
        </Button>
      }
    >
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="overview-top-events"
          controls={false}
          label={t("overview.top_events")}
          columns={columns}
          rows={q.data ? (q.data.rows ?? []).slice(0, 10) : undefined}
          rowKey={(r) => r.event}
          loading={q.isPending}
          empty={
            <EmptyState
              variant="first-run"
              title={t("overview.no_events")}
              description={t("overview.no_events_body")}
            />
          }
        />
      )}
    </Section>
  );
}

function TopIssues({ envId, base }: { envId: string; base: string }) {
  const q = useOpQuery<{ issues?: IssueRow[] }>("issues.list", {
    env_id: envId,
    status: "unresolved",
    sort: "priority",
    limit: 5,
  });
  return (
    <Section
      title={t("overview.top_issues")}
      description={t("overview.top_issues_body")}
      actions={
        <Button size="xs" variant="ghost" render={<Link to={`${base}/issues` as "/"} />}>
          {t("overview.view_all")}
        </Button>
      }
    >
      <Panel>
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="m-3" />
        ) : q.isPending ? (
          <div className="p-4">
            <ListSkeleton rows={5} />
          </div>
        ) : (q.data?.issues ?? []).length === 0 ? (
          <EmptyState variant="no-results" title={t("overview.no_issues")} />
        ) : (
          <ul className="divide-y">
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
      </Panel>
    </Section>
  );
}

function RecentActivity({ orgId, projectId }: { orgId: string; projectId: string }) {
  const q = useOpQuery<{ entries?: AuditRow[] }>("audit.list", {
    org_id: orgId,
    project: projectId,
    limit: 8,
  });
  return (
    <Section title={t("overview.activity")} description={t("overview.activity_body")}>
      <Panel>
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="m-3" />
        ) : q.isPending ? (
          <div className="p-4">
            <ListSkeleton rows={6} />
          </div>
        ) : (q.data?.entries ?? []).length === 0 ? (
          <EmptyState variant="no-results" title={t("overview.no_activity")} />
        ) : (
          <ol className="divide-y">
            {(q.data?.entries ?? []).map((e) => (
              <li key={e.id} className="flex min-w-0 items-center gap-3 px-4 py-2.5">
                <span className="min-w-0 flex-1 truncate">
                  <span className="text-muted-foreground">
                    {e.actor_kind ?? t("overview.someone")}
                  </span>{" "}
                  <span className="font-mono text-mono">{e.op}</span>
                  {e.resource_id && (
                    <span className="text-muted-foreground"> · {e.resource_id}</span>
                  )}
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
      </Panel>
    </Section>
  );
}
