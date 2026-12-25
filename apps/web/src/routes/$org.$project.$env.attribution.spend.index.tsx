// Ad spend report (22 §10.1-§10.4, R-41b, #423): spend joined with Ket's attribution, per model, into cost per
// conversion, revenue and ROAS next to the platforms' reported numbers, with unattributed spend and unpaid conversions.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { CircleDollarSign, Target, TriangleAlert } from "lucide-react";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { TimeSeries } from "@/components/charts/time-series";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
import {
  count,
  kpiLabel,
  kpiValue,
  money,
  parseSpendSearch,
  platformName,
  roas,
  SPEND_GROUPS,
  SPEND_MODELS,
  SPEND_RANGES,
  SPEND_SPLITS,
  type SpendMetrics,
  type SpendReport,
  type SpendRow,
  type SpendSearch,
  spendCrumbs,
  spendTabs,
} from "@/components/marketing/ad-spend";
import { ReadinessPanel, ReadyChip, useDiagnosis } from "@/components/marketing/ad-spend-readiness";
import { label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader, Panel } from "@/components/page";
import {
  ChartPanelSkeleton,
  EmptyState,
  KpiStripSkeleton,
  NoAccess,
  QueryError,
} from "@/components/states";
import { Alert, AlertAction, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ApiError, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/attribution/spend/")({
  head: () => ({ meta: [{ title: `${t("mk.ad_spend")} · Ket` }] }),
  validateSearch: parseSpendSearch,
  component: SpendReportPage,
});

const day = (d: string) => Date.parse(`${d}T00:00:00Z`) / 1000;

function SpendReportPage() {
  const { org, project, env } = useScope();
  const search = Route.useSearch();
  const navigate = useNavigate();
  const set = (patch: Partial<SpendSearch>) =>
    navigate({
      to: ".",
      search: ((s: SpendSearch) => ({ ...s, ...patch })) as never,
      replace: true,
    });
  const allowed = can(project, "ad_spend:read") && can(project, "insights:read");
  const days = Number.parseInt(search.range ?? "30d", 10);
  const q = useOpQuery<SpendReport>(
    "ad_spend.report",
    {
      env_id: env.id,
      date_range: { from: `-${days}d`, timezone: project.timezone },
      model: search.model ?? "last_non_direct",
      group_by: search.by ?? "campaign",
      split_by: search.split ?? "none",
      compare: search.compare ?? "none",
      ...(search.tests === "include" ? { filter_test_accounts: false } : {}),
    },
    { enabled: allowed },
  );
  const diagnosis = useDiagnosis(days);
  if (!allowed) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const r = q.data;
  const noGoals =
    q.error instanceof ApiError &&
    (q.error.details as { reason?: string } | undefined)?.reason === "no_goals";
  const lowCoverage = r?.coverage != null && r.coverage < r.coverage_target;

  return (
    <Page>
      <PageHeader
        loading={q.isPending}
        title={t("mk.ad_spend")}
        tabs={spendTabs(base)}
        breadcrumb={spendCrumbs(base)}
        actions={<ReadyChip d={diagnosis.data} />}
        description={r?.currency}
      />
      <div className="flex flex-wrap items-end gap-2">
        <Choice
          label={t("mk.range")}
          size="sm"
          value={search.range ?? "30d"}
          onChange={(v) => set({ range: v as SpendSearch["range"] })}
          options={SPEND_RANGES.map((x) => ({ value: x, label: label("range", x) }))}
        />
        <Choice
          label={t("mk.model")}
          size="sm"
          value={search.model ?? "last_non_direct"}
          onChange={(v) => set({ model: v as SpendSearch["model"] })}
          options={SPEND_MODELS.map((m) => ({ value: m, label: label("model", m) }))}
        />
        <Choice
          label={t("mk.group_by")}
          size="sm"
          value={search.by ?? "campaign"}
          onChange={(v) => set({ by: v as SpendSearch["by"] })}
          options={SPEND_GROUPS.map((g) => ({ value: g, label: label("spend_by", g) }))}
        />
        <Choice
          label={t("mk.split_by")}
          size="sm"
          value={search.split ?? "none"}
          onChange={(v) => set({ split: v as SpendSearch["split"] })}
          options={SPEND_SPLITS.map((s) => ({ value: s, label: label("spend_split", s) }))}
        />
        <Choice
          label={t("mk.compare")}
          size="sm"
          value={search.compare ?? "none"}
          onChange={(v) => set({ compare: v === "previous" ? "previous" : undefined })}
          options={[
            { value: "none", label: t("mk.compare_none") },
            { value: "previous", label: t("mk.compare_previous") },
          ]}
        />
        <Choice
          label={t("mk.test_accounts")}
          size="sm"
          value={search.tests ?? "exclude"}
          onChange={(v) => set({ tests: v === "include" ? "include" : undefined })}
          options={[
            { value: "exclude", label: t("mk.test_accounts_exclude") },
            { value: "include", label: t("mk.test_accounts_include") },
          ]}
        />
      </div>
      <div className="empty:hidden">
        {diagnosis.isLoading && <div aria-busy="true" />}
        <ReadinessPanel d={diagnosis.data} />
      </div>
      {noGoals ? (
        <EmptyState
          icon={<Target aria-hidden />}
          title={t("mk.spend_no_goals")}
          action={
            <Button render={<Link to={`${base}/attribution/spend/settings` as "/"} />}>
              {t("mk.spend_set_goals")}
            </Button>
          }
        />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <>
          {/* the checklist's coverage item says the same once it loads */}
          {lowCoverage && r && !diagnosis.data && (
            <Alert variant="warning">
              <TriangleAlert aria-hidden />
              <AlertDescription>
                {t("mk.spend_low_coverage", {
                  coverage: Math.round((r.coverage ?? 0) * 100),
                  target: Math.round(r.coverage_target * 100),
                })}
              </AlertDescription>
              <AlertAction>
                <Button
                  size="sm"
                  variant="outline"
                  render={<Link to={`${base}/attribution/spend/mapping` as "/"} />}
                >
                  {t("mk.spend_review_mapping")}
                </Button>
              </AlertAction>
            </Alert>
          )}
          {q.isPending ? <KpiStripSkeleton count={6} /> : <Kpis report={r} />}
          {q.isPending && <ChartPanelSkeleton height={260} />}
          {r && r.series.length > 0 && <SpendChart report={r} />}
          <SpendGrid report={r} loading={q.isPending} />
        </>
      )}
    </Page>
  );
}

function Kpis({ report: r }: { report: SpendReport | undefined }) {
  const keys = r?.kpis ?? ["spend", "revenue", "roas"];
  const goals = r?.goals ?? [];
  const series = (key: string) => {
    if (r?.split_by !== "none") return undefined;
    const cust = goals.find((g) => g.customer)?.key;
    const vals = r.series.map(
      (p) =>
        kpiValue(
          key,
          {
            ...p,
            cost_per_customer: cust ? (p.goals[cust]?.cost_per_conversion ?? null) : null,
          },
          r.currency,
        ).value,
    );
    // KPIs the daily points do not carry (the platforms' reported numbers) get no sparkline
    return vals.some((v) => v != null) ? vals : undefined;
  };
  return (
    // 5 or 6 tiles as rows of 3, not 4 and an orphan
    <KpiStrip label={t("mk.spend_kpis")} className={keys.length > 4 ? "lg:grid-cols-3" : undefined}>
      {keys.map((k) => {
        const v = kpiValue(k, r?.totals, r?.currency ?? "USD");
        const prev = r?.totals.previous
          ? kpiValue(k, r.totals.previous, r.currency).value
          : undefined;
        return (
          <KpiCard
            key={k}
            label={kpiLabel(k, goals)}
            value={v.value}
            previous={prev}
            compare={!!r?.totals.previous}
            format={v.format}
            exact={v.format}
            higherIsBetter={v.higher}
            series={series(k)}
          />
        );
      })}
    </KpiStrip>
  );
}

function SpendChart({ report: r }: { report: SpendReport }) {
  const dates = [...new Set(r.series.map((p) => p.date))].sort();
  const xs = dates.map(day);
  const split = r.split_by !== "none";
  const splits = split ? [...new Set(r.series.map((p) => p.split ?? "—"))] : [];
  const at = (d: string, s?: string) =>
    r.series.find((p) => p.date === d && (s === undefined || (p.split ?? "—") === s));
  const cols = split
    ? {
        xs,
        ys: splits.map((s) => dates.map((d) => at(d, s)?.spend ?? 0)),
        labels: splits.map((s) => (r.split_by === "platform" ? platformName(s) : s)),
      }
    : {
        xs,
        ys: [dates.map((d) => at(d)?.spend ?? 0), dates.map((d) => at(d)?.revenue ?? null)],
        labels: [t("mk.kpi_spend"), t("mk.revenue")],
      };
  const title = split ? t("mk.spend_by_split") : t("mk.spend_and_revenue");
  return (
    <Panel className="p-4">
      <ChartFrame
        label={title}
        title={title}
        summary={t("mk.spend_chart_summary", { n: dates.length })}
        timeZone={r.timezone}
        table={() => (
          <DataTable
            caption={title}
            columns={["", ...cols.labels]}
            rows={dates.map((d, i) => [d, ...cols.ys.map((y) => money(y[i], r.currency))])}
          />
        )}
      >
        {(describedBy) => (
          <TimeSeries
            cols={cols}
            mode={split ? "stacked" : "line"}
            height={220}
            label={title}
            describedBy={describedBy}
            interval={r.series.length > 1 ? "day" : null}
            timeZone="UTC"
            format={(n) => money(n, r.currency)}
          />
        )}
      </ChartFrame>
    </Panel>
  );
}

/** A header with the "Platform" badge: the platform's own number, next to Ket's. */
function Reported({ children }: { children: string }) {
  return (
    <span className="inline-flex items-center gap-1.5">
      {children}
      <Badge size="sm" variant="secondary">
        {t("mk.reported_badge")}
      </Badge>
    </span>
  );
}

type GridRow = SpendRow & { side?: "unattributed" | "unpaid" };

function SpendGrid({ report: r, loading }: { report: SpendReport | undefined; loading: boolean }) {
  const cur = r?.currency ?? "USD";
  const goals = r?.goals ?? [];
  const rev = goals.find((g) => g.revenue);
  const cust = goals.find((g) => g.customer);
  const delta = (row: GridRow, key: keyof SpendMetrics) => {
    const c = row.change?.[key];
    return typeof c === "number" ? (
      <span className="text-meta text-muted-foreground">
        {`${c > 0 ? "+" : "−"}${Math.abs(Math.round(c * 100))}%`}
      </span>
    ) : null;
  };
  const stacked = (main: string, row: GridRow, key: keyof SpendMetrics) => (
    <span className="flex flex-col items-end">
      <span>{main}</span>
      {delta(row, key)}
    </span>
  );
  const columns: Column<GridRow>[] = [
    {
      id: "label",
      header: label("spend_by", r?.group_by ?? "campaign"),
      title: (x) => x.label,
      cell: (x) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{x.side ? t(`mk.spend_${x.side}`) : x.label}</span>
          {x.platform && !x.side && r?.group_by !== "platform" && (
            <span className="truncate text-meta text-muted-foreground">
              {platformName(x.platform)}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "spend",
      header: t("mk.kpi_spend"),
      numeric: true,
      cell: (x) => stacked(money(x.spend, cur), x, "spend"),
    },
    {
      id: "impressions",
      header: t("mk.kpi_impressions"),
      numeric: true,
      defaultHidden: true,
      cell: (x) => count(x.impressions),
    },
    {
      id: "clicks",
      header: t("mk.kpi_clicks"),
      numeric: true,
      cell: (x) => count(x.clicks),
    },
    // one column per goal (up to 10): conversions over the cost per conversion, so the grid stays panel-wide
    ...goals.map(
      (g): Column<GridRow> => ({
        id: `conv:${g.key}`,
        header: g.name,
        label: g.name,
        numeric: true,
        cell: (x) => (
          <span className="flex flex-col items-end">
            <span>{count(x.goals[g.key]?.conversions)}</span>
            {x.goals[g.key]?.cost_per_conversion != null && (
              <span
                className="text-meta text-muted-foreground"
                title={t("mk.kpi_cost_per_conversion", { goal: g.name })}
              >
                {money(x.goals[g.key]?.cost_per_conversion, cur)}
              </span>
            )}
          </span>
        ),
      }),
    ),
    ...(rev
      ? ([
          {
            id: "revenue",
            header: t("mk.revenue"),
            numeric: true,
            cell: (x) => stacked(money(x.revenue, cur), x, "revenue"),
          },
          {
            id: "roas",
            header: t("mk.kpi_roas"),
            numeric: true,
            // unattributed spend has no revenue to divide: no ROAS, not 0×
            cell: (x) => (x.side === "unattributed" ? "—" : stacked(roas(x.roas), x, "roas")),
          },
        ] as Column<GridRow>[])
      : []),
    ...(cust
      ? ([
          {
            id: "cpc",
            header: t("mk.kpi_cost_per_customer"),
            numeric: true,
            cell: (x) => money(x.cost_per_customer, cur),
          },
        ] as Column<GridRow>[])
      : []),
    {
      id: "reported_conversions",
      header: <Reported>{t("mk.kpi_reported_conversions")}</Reported>,
      label: t("mk.kpi_reported_conversions"),
      numeric: true,
      cell: (x) =>
        x.reported_conversions == null ? "—" : formatNumber(Math.round(x.reported_conversions)),
    },
    {
      id: "reported_roas",
      header: <Reported>{t("mk.kpi_reported_roas")}</Reported>,
      label: t("mk.kpi_reported_roas"),
      numeric: true,
      // shown from the columns menu: by default the grid fits the panel at 1280 with two goals
      defaultHidden: true,
      cell: (x) => roas(x.reported_roas),
    },
    {
      id: "reported_cpa",
      header: <Reported>{t("mk.kpi_reported_cost_per_conversion")}</Reported>,
      label: t("mk.kpi_reported_cost_per_conversion"),
      numeric: true,
      defaultHidden: true,
      cell: (x) => money(x.reported_cost_per_conversion, cur),
    },
  ];
  const side = (name: "unattributed" | "unpaid"): GridRow[] => {
    const m = r?.[name];
    return m ? [{ ...m, key: `side:${name}`, label: t(`mk.spend_${name}`), side: name }] : [];
  };
  const rows = r ? [...r.rows, ...side("unattributed"), ...side("unpaid")] : undefined;
  return (
    <DataGrid
      id="mk-ad-spend"
      lines={2}
      label={t("mk.ad_spend")}
      columns={columns}
      rows={rows}
      rowKey={(x) => x.key}
      loading={loading}
      empty={<EmptyState icon={<CircleDollarSign aria-hidden />} title={t("mk.spend_no_rows")} />}
    />
  );
}
