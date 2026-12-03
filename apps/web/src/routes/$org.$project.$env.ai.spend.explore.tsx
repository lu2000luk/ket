// AI spend explorer (`/ai/spend/explore`; #285 made `/ai/spend` a view, this is its "Explore"; 04 §10, 08 §2.5 `/ai` spend dashboards, #79/#165): live counters for this hour, day, week
// and month (ai_spend.current), one large chart over the range (ai_spend.query) of cost, requests or tokens — the
// total with the previous period dashed, or stacked by key / user / alias / model / provider / app (top 5 + other) —
// and the ranked breakdown of the same grouping, with prompt-cache hits and savings per alias / provider / model
// (ai_spend.cache, owner item 3i). `?group=`, `?metric=` and `?range=` live in the URL.
import { createFileRoute, Link } from "@tanstack/react-router";
import {
  Activity,
  AppWindow,
  Bot,
  CircleDollarSign,
  Hash,
  KeyRound,
  type LucideIcon,
  Server,
  Sigma,
  Tag,
  User,
} from "lucide-react";
import { aiBase, Cost, Mono, QLink, ShareBar, useBounds } from "@/components/ai-obs/parts";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import type { Columns } from "@/components/charts/data";
import { fmtBucket } from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { TimeRangePicker, useUrlFilter } from "@/components/filter-bar";
import { formatKpi, KpiCard, KpiStrip } from "@/components/kpi";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import {
  type CacheRow,
  fmtCost,
  fmtCostExact,
  groupColumns,
  groupTotals,
  type SpendRow,
  type SpendWindow,
  tokenHitRatio,
} from "@/lib/ai-obs";
import { useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/ai/spend/explore")({
  component: SpendPage,
});

const GROUPS = ["none", "alias", "model", "provider", "key", "user", "app"] as const;
type Group = (typeof GROUPS)[number];
const METRICS = ["cost", "requests", "tokens"] as const;
type Metric = (typeof METRICS)[number];
const METRIC_ICON: Record<Metric, LucideIcon> = {
  cost: CircleDollarSign,
  requests: Activity,
  tokens: Hash,
};
const GROUP_ICON: Record<Group, LucideIcon> = {
  none: Sigma,
  alias: Tag,
  model: Bot,
  provider: Server,
  key: KeyRound,
  user: User,
  app: AppWindow,
};
const icon = (I: LucideIcon) => <I aria-hidden />;

const metricValue = (m: Metric) => (r: SpendRow | SpendWindow) =>
  m === "cost" ? (r.cost_micros ?? 0) : m === "requests" ? (r.requests ?? 0) : (r.tokens ?? 0);
const fmtOf = (m: Metric) => (m === "cost" ? (n: number) => fmtCost(n) : formatKpi);
/** Groups ai_spend.cache reports prompt-cache hits for. */
const CACHE_GROUPS: Group[] = ["alias", "provider", "model"];
const pct = (n: number | null) => (n == null ? "–" : `${Math.round(n * 100)}%`);
/** ai_spend.query returns at most this many rows; a full page means totals are partial. */
const SPEND_ROW_CAP = 10_000;

/** The request-log scope a spend group links to (null when the log has no such filter). */
const logScope: Partial<Record<Group, string>> = {
  key: "key_id",
  user: "user_id",
  app: "app",
  model: "upstream_model",
};

function SpendPage() {
  const { org, project, env } = Route.useRouteContext();
  const base = aiBase(org, project, env);
  const b = useBounds("7d");
  const [groupParam, setGroup] = useUrlFilter("group");
  const [metricParam, setMetric] = useUrlFilter("metric");
  const group: Group = GROUPS.includes(groupParam as Group) ? (groupParam as Group) : "model";
  const metric: Metric = METRICS.includes(metricParam as Metric) ? (metricParam as Metric) : "cost";
  const live = { staleTime: 0 };

  const current = useOpQuery<{ windows?: Record<string, SpendWindow>; timezone?: string }>(
    "ai_spend.current",
    { env_id: env.id },
    { ...live, refetchInterval: 30_000 },
  );
  const grouped = group === "none" ? {} : { group_by: group };
  const q = useOpQuery<{ rows?: SpendRow[]; timezone?: string }>(
    "ai_spend.query",
    { env_id: env.id, period: b.interval, from: b.from, to: b.to, ...grouped },
    live,
  );
  const prev = useOpQuery<{ rows?: SpendRow[] }>(
    "ai_spend.query",
    { env_id: env.id, period: b.interval, from: b.prevFrom, to: b.prevTo },
    { ...live, enabled: group === "none" },
  );

  const cacheOn = CACHE_GROUPS.includes(group);
  const cache = useOpQuery<{ rows?: CacheRow[] }>(
    "ai_spend.cache",
    { env_id: env.id, group_by: group, from: b.from, to: b.to },
    { ...live, enabled: cacheOn },
  );
  const cacheOf = new Map((cache.data?.rows ?? []).map((r) => [r.group ?? "", r]));

  const tz = q.data?.timezone ?? current.data?.timezone ?? project.timezone;
  const rows = q.data?.rows ?? [];
  const v = metricValue(metric);
  const fmt = fmtOf(metric);
  const metricLabel = t(`aio.metric_${metric}` as MessageKey);
  const labels = { other: t("aio.other"), none: t("aio.none_group") };
  const cols: Columns =
    group === "none" ? groupColumns(rows, v, 1, labels) : groupColumns(rows, v, 5, labels);
  if (group === "none") cols.labels = [metricLabel];
  const prevCols: Columns | null =
    group === "none" && prev.data
      ? { ...groupColumns(prev.data.rows ?? [], v, 1, labels), labels: [t("aio.previous_period")] }
      : null;
  const totals = groupTotals(rows, labels.none);
  const grand = totals.reduce(
    (a, g) => a + (metric === "cost" ? g.cost : metric === "requests" ? g.requests : g.tokens),
    0,
  );
  const fmtX = (x: number) => fmtBucket(x, b.interval, tz);
  const tableRows = () => cols.xs.map((x, i) => [fmtX(x), ...cols.ys.map((ys) => fmt(ys[i] ?? 0))]);

  const windows = current.data?.windows ?? {};
  const kpis: { id: string; label: string }[] = [
    { id: "hour", label: t("aio.this_hour") },
    { id: "day", label: t("aio.today") },
    { id: "week", label: t("aio.this_week") },
    { id: "month", label: t("aio.this_month") },
  ];

  const columns: Column<(typeof totals)[number]>[] = [
    {
      id: "group",
      header: t(`aio.group_${group}` as MessageKey),
      cell: (g) => {
        const scope = logScope[group];
        return scope && g.group !== labels.none ? (
          <QLink
            href={`${base}/requests?${scope}=${encodeURIComponent(g.group)}`}
            className="truncate underline-offset-4 hover:underline"
          >
            {group === "key" || group === "user" ? <Mono copy={false}>{g.group}</Mono> : g.group}
          </QLink>
        ) : (
          g.group
        );
      },
      title: (g) => g.group,
    },
    {
      id: "share",
      header: t("aio.share"),
      cell: (g) => {
        const val = metric === "cost" ? g.cost : metric === "requests" ? g.requests : g.tokens;
        return (
          <span className="flex items-center gap-2">
            <ShareBar share={grand ? val / grand : 0} className="w-24" />
            <span className="text-meta text-muted-foreground tabular-nums">
              {grand ? `${Math.round((val / grand) * 100)}%` : "–"}
            </span>
          </span>
        );
      },
      className: "w-44",
    },
    {
      id: "requests",
      header: t("aio.metric_requests"),
      numeric: true,
      cell: (g) => formatNumber(g.requests),
    },
    {
      id: "tokens",
      header: t("aio.metric_tokens"),
      numeric: true,
      cell: (g) => formatKpi(g.tokens),
    },
    {
      id: "cost",
      header: t("aio.metric_cost"),
      numeric: true,
      unit: "USD",
      cell: (g) => <Cost micros={g.cost} />,
    },
    ...(cacheOn
      ? ([
          {
            id: "cache_hits",
            header: t("aio.cache_hits"),
            numeric: true,
            cell: (g) => {
              const c = cacheOf.get(g.group);
              return c?.requests ? pct((c.cache_hits ?? 0) / c.requests) : "–";
            },
          },
          {
            id: "cache_tokens",
            header: t("aio.token_hit_ratio"),
            numeric: true,
            cell: (g) => {
              const c = cacheOf.get(g.group);
              return c ? pct(tokenHitRatio(c)) : "–";
            },
          },
          {
            id: "cache_saved",
            header: t("aio.cache_saved"),
            numeric: true,
            unit: "USD",
            cell: (g) => <Cost micros={cacheOf.get(g.group)?.savings_micros ?? null} />,
          },
        ] satisfies Column<(typeof totals)[number]>[])
      : []),
  ];

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          {
            label: t("aio.spend_title"),
            href: `/${org.slug}/${project.slug}/${env.slug}/ai/spend`,
          },
          { label: t("views.explore") },
        ]}
        title={t("views.explore")}
        actions={<TimeRangePicker />}
      />
      <Section>
        {current.isError ? (
          <QueryError error={current.error} retry={() => current.refetch()} className="" />
        ) : (
          <KpiStrip label={t("aio.spend_now")} className="grid-cols-2 lg:grid-cols-4">
            {kpis.map((k) => (
              <KpiCard
                key={k.id}
                label={k.label}
                value={windows[k.id]?.cost_micros ?? (current.data ? 0 : undefined)}
                format={(n) => fmtCost(n)}
                exact={(n) => fmtCostExact(n)}
                loading={current.isPending}
                compare={false}
                footer={
                  <span className="text-meta text-muted-foreground tabular-nums">
                    {t("aio.requests_tokens", {
                      requests: formatKpi(windows[k.id]?.requests ?? 0),
                      tokens: formatKpi(windows[k.id]?.tokens ?? 0),
                    })}
                  </span>
                }
              />
            ))}
          </KpiStrip>
        )}
      </Section>
      <Panel className="flex flex-col gap-4 p-4">
        <div className="flex flex-wrap items-center gap-2">
          <Choice
            label={t("aio.metric")}
            value={metric}
            options={METRICS.map((m) => ({
              value: m,
              label: t(`aio.metric_${m}` as MessageKey),
              icon: icon(METRIC_ICON[m]),
            }))}
            onChange={(m) => setMetric(m === "cost" ? undefined : m)}
          />
          <Choice
            label={t("aio.group_by")}
            value={group}
            options={GROUPS.map((g) => ({
              value: g,
              icon: icon(GROUP_ICON[g]),
              label:
                g === "none"
                  ? t("aio.group_total")
                  : t("aio.by", { what: t(`aio.group_${g}` as MessageKey) }),
            }))}
            onChange={(g) => setGroup(g === "model" ? undefined : g)}
          />
        </div>
        {rows.length >= SPEND_ROW_CAP && (
          <Alert variant="warning">
            <AlertTitle>{t("aio.spend_partial")}</AlertTitle>
            <AlertDescription>
              {t("aio.spend_partial_body", { n: formatNumber(SPEND_ROW_CAP) })}
            </AlertDescription>
          </Alert>
        )}
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : q.isPending ? (
          <ChartSkeleton height={280} />
        ) : cols.xs.length === 0 ? (
          <EmptyState
            title={t("aio.spend_empty")}
            description={t("aio.spend_empty_body")}
            action={
              <Button size="sm" variant="outline" render={<Link to={`${base}/requests` as "/"} />}>
                {t("aio.open_log")}
              </Button>
            }
          />
        ) : (
          <ChartFrame
            label={t("aio.spend_chart", { metric: metricLabel })}
            title={metricLabel}
            description={
              group === "none"
                ? t("aio.spend_chart_total")
                : t("aio.spend_chart_grouped", { group: t(`aio.group_${group}` as MessageKey) })
            }
            timeZone={tz}
            summary={t("aio.spend_summary", { metric: metricLabel, total: fmt(grand) })}
            csv={() => ({ columns: ["", ...cols.labels], rows: tableRows() })}
            table={() => (
              <DataTable caption={metricLabel} columns={["", ...cols.labels]} rows={tableRows()} />
            )}
          >
            {(describedBy) => (
              <TimeSeries
                cols={cols}
                compare={prevCols}
                mode={group === "none" ? "area" : "stacked"}
                height={280}
                label={t("aio.spend_chart", { metric: metricLabel })}
                describedBy={describedBy}
                interval={b.interval}
                timeZone={tz}
                format={fmt}
              />
            )}
          </ChartFrame>
        )}
      </Panel>
      {group !== "none" && (
        <Section
          title={t("aio.breakdown", { group: t(`aio.group_${group}` as MessageKey) })}
          description={t("aio.breakdown_body")}
        >
          <DataGrid
            id="ai-spend-groups"
            controls={false}
            label={t("aio.breakdown", { group: t(`aio.group_${group}` as MessageKey) })}
            columns={columns}
            rows={q.data ? totals : undefined}
            rowKey={(g) => g.group}
            loading={q.isPending}
          />
        </Section>
      )}
    </Page>
  );
}
