// `/revenue/explore` (#285 made `/revenue` a view, this is its "Explore"; 01 §1 revenue analytics, 02 §7.8): `revenue.query` metrics — MRR and its movements, cash revenue,
// trial conversion, LTV cohorts, revenue per Ket cohort and the combined dashboard — with a measure picker, a
// breakdown, user/cohort filters and amounts in the env's reporting currency (`revenue_settings.get`).

import { createFileRoute } from "@tanstack/react-router";
import { useMemo, useState } from "react";
import { type BarSeries, Bars } from "@/components/charts/bars";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { summarize, toColumns } from "@/components/charts/data";
import { fmtBucket, fmtMicros, fmtNumber, fmtRatio } from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { CacheInfo } from "@/components/insights/cache";
import { ChoiceField, NumberField } from "@/components/insights/fields";
import { FilterList } from "@/components/insights/filters";
import { DateRangeField } from "@/components/insights/options";
import { useVocab } from "@/components/insights/vocab";
import { Page, PageHeader } from "@/components/page";
import { NoAccess, QueryError } from "@/components/states";
import { Card, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Picker } from "@/components/ui/picker";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import type { DateRange, InsightFilter, QueryMeta } from "@/lib/insights/types";
import { can } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/revenue/explore")({ component: Revenue });

const METRICS = [
  "dashboard",
  "mrr",
  "revenue",
  "trial_conversion",
  "ltv",
  "cohort_revenue",
] as const;
type Metric = (typeof METRICS)[number];
const BREAKDOWNS = [
  "none",
  "product",
  "plan",
  "interval",
  "country",
  "platform",
  "provider",
  "currency",
  "source_id",
] as const;
const INTERVALS = ["day", "week", "month", "year"] as const;

const MEASURES: Record<"mrr" | "revenue" | "trial_conversion", string[]> = {
  mrr: [
    "mrr",
    "arr",
    "subscriptions",
    "trials",
    "customers",
    "net_new",
    "new_customers",
    "churned_customers",
    "customer_churn_rate",
    "gross_mrr_churn_rate",
    "net_mrr_churn_rate",
    "arpa",
    "quick_ratio",
  ],
  revenue: [
    "net",
    "gross",
    "refunds",
    "chargebacks",
    "payments",
    "payers",
    "refund_rate",
    "arppu",
    "arpu",
  ],
  trial_conversion: ["conversion_rate", "started", "converted"],
};
const MONEY = new Set([
  "mrr",
  "arr",
  "net_new",
  "new",
  "expansion",
  "contraction",
  "churned",
  "reactivation",
  "arpa",
  "net",
  "gross",
  "refunds",
  "chargebacks",
  "arppu",
  "arpu",
  "revenue",
  "cumulative",
  "ltv",
  "revenue_per_member",
]);
const MOVES = ["new", "expansion", "reactivation", "contraction", "churned"] as const;

type Pt = Record<string, number | string | null> & { ts: number };
interface Series {
  breakdown: string | null;
  data: Pt[];
  [k: string]: unknown;
}
interface RevenueResult {
  metric: string;
  interval: string;
  series?: Series[];
  mrr?: { series: Series[] };
  revenue?: { series: Series[] };
  trial_conversion?: { series: Series[] };
  cohorts?: {
    cohort?: string;
    cohort_id?: string;
    ts?: number;
    size?: number;
    members?: number;
    revenue?: number;
    payers?: number;
    revenue_per_member?: number | null;
    arppu?: number | null;
    data: Record<string, number | string | null>[];
  }[];
  estimate?: number | null;
  arpa?: number | null;
  mean_customer_churn_rate?: number | null;
  meta: QueryMeta;
}

function useFormat(currency: string) {
  return (measure: string) => (n: number) =>
    MONEY.has(measure)
      ? fmtMicros(n, currency)
      : measure.endsWith("_rate")
        ? fmtRatio(n)
        : fmtNumber(n);
}

function MeasureChart({
  title,
  series,
  measure,
  setMeasure,
  measures,
  fmt,
  interval,
  tz,
}: {
  title: string;
  series: Series[];
  measure: string;
  setMeasure: (m: string) => void;
  measures: string[];
  fmt: (m: string) => (n: number) => string;
  interval: string;
  tz: string;
}) {
  const cols = useMemo(
    () =>
      toColumns(
        series.map((s) => ({
          label: s.breakdown ?? t(`revenue.measure.${measure}` as MessageKey),
          data: s.data.map((p) => ({
            ts: p.ts,
            value: typeof p[measure] === "number" ? (p[measure] as number) : null,
          })),
        })),
      ),
    [series, measure],
  );
  const f = fmt(measure);
  return (
    <section className="flex flex-col gap-2" aria-label={title}>
      <div className="flex items-end justify-between gap-2">
        <h2 className="font-semibold text-lg">{title}</h2>
        <ChoiceField
          label={t("revenue.measure")}
          value={measure}
          options={measures.map((m) => ({
            value: m,
            label: t(`revenue.measure.${m}` as MessageKey),
          }))}
          onChange={setMeasure}
          className="w-52"
        />
      </div>
      {cols.xs.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("insights.no_data")}</p>
      ) : (
        <ChartFrame
          label={title}
          summary={summarize(cols, f)}
          table={() => (
            <DataTable
              caption={title}
              columns={[t("chart.bucket"), ...cols.labels]}
              rows={cols.xs.map((x, i) => [
                fmtBucket(x, interval, tz),
                ...cols.ys.map((ys) => (ys[i] == null ? null : f(ys[i] as number))),
              ])}
            />
          )}
        >
          {(id) => (
            <TimeSeries
              cols={cols}
              label={title}
              describedBy={id}
              format={f}
              interval={interval}
              timeZone={tz}
            />
          )}
        </ChartFrame>
      )}
    </section>
  );
}

function Movements({
  series,
  currency,
  interval,
  tz,
}: {
  series: Series[];
  currency: string;
  interval: string;
  tz: string;
}) {
  const s = series[0];
  if (!s?.data.length) return null;
  const bars: BarSeries[] = MOVES.map((m, k) => ({
    label: t(`revenue.measure.${m}` as MessageKey),
    values: s.data.map((p) => (typeof p[m] === "number" ? (p[m] as number) : null)),
    color: k,
  }));
  const categories = s.data.map((p) => fmtBucket(p.ts, interval, tz));
  const fmt = (n: number) => fmtMicros(n, currency);
  return (
    <section className="flex flex-col gap-2" aria-label={t("revenue.movements")}>
      <h2 className="font-semibold text-lg">{t("revenue.movements")}</h2>
      <ChartFrame
        label={t("revenue.movements")}
        summary={bars
          .map((b) => `${b.label}: ${fmt(b.values.reduce<number>((a, v) => a + (v ?? 0), 0))}`)
          .join("; ")}
        table={() => (
          <DataTable
            caption={t("revenue.movements")}
            columns={[t("chart.bucket"), ...bars.map((b) => b.label)]}
            rows={categories.map((c, i) => [
              c,
              ...bars.map((b) => (b.values[i] == null ? null : fmt(b.values[i] as number))),
            ])}
          />
        )}
      >
        {(id) => (
          <Bars
            categories={categories}
            series={bars}
            stacked
            label={t("revenue.movements")}
            describedBy={id}
            format={fmt}
          />
        )}
      </ChartFrame>
    </section>
  );
}

function Revenue() {
  const { org, project, env } = Route.useRouteContext();
  const vocab = useVocab(project, env);
  const [metric, setMetric] = useState<Metric>("dashboard");
  const [range, setRange] = useState<DateRange>({ from: "-12M" });
  const [interval, setBucket] = useState<(typeof INTERVALS)[number]>("month");
  const [breakdown, setBreakdown] = useState<(typeof BREAKDOWNS)[number]>("none");
  const [filters, setFilters] = useState<InsightFilter[]>([]);
  const [cohortBy, setCohortBy] = useState<"first_payment" | "signup">("first_payment");
  const [periods, setPeriods] = useState<number | undefined>(12);
  const [cohortIds, setCohortIds] = useState<string[]>([]);
  const [measures, setMeasures] = useState({
    mrr: "mrr",
    revenue: "net",
    trial_conversion: "conversion_rate",
  });
  const readable = can(project, "insights:read");
  const settings = useOpQuery<{ reporting_currency?: string }>(
    "revenue_settings.get",
    { env_id: env.id },
    { enabled: can(project, "config:read") },
  );
  const currency = settings.data?.reporting_currency ?? "USD";
  const fmt = useFormat(currency);
  const tz = range.timezone ?? project.timezone;

  const needsCohorts = metric === "cohort_revenue" && cohortIds.length === 0;
  // typed fields (custom range, timezone, filter values) send once they settle, not per keystroke
  const input = useDebounced({
    env_id: env.id,
    metric,
    date_range: range,
    interval,
    ...(breakdown !== "none" && ["mrr", "revenue", "trial_conversion", "dashboard"].includes(metric)
      ? { breakdown }
      : {}),
    ...(filters.length ? { filters } : {}),
    ...(metric === "ltv" ? { cohort_by: cohortBy, ...(periods ? { periods } : {}) } : {}),
    ...(metric === "cohort_revenue" ? { cohort_ids: cohortIds } : {}),
  });
  const q = useOpQuery<RevenueResult>("revenue.query", input, {
    staleTime: 0,
    enabled: readable && !needsCohorts,
  });

  if (!readable) return <NoAccess />;
  const d = q.data;
  const part = (k: "mrr" | "revenue" | "trial_conversion") =>
    d
      ? d.metric === "dashboard"
        ? d[k]?.series
        : d.metric === k
          ? d.series
          : undefined
      : undefined;
  const chart = (k: "mrr" | "revenue" | "trial_conversion") => {
    const series = part(k);
    if (!series || !d) return null;
    return (
      <MeasureChart
        key={k}
        title={t(`revenue.metric.${k}` as MessageKey)}
        series={series}
        measure={measures[k]}
        setMeasure={(m) => setMeasures({ ...measures, [k]: m })}
        measures={MEASURES[k]}
        fmt={fmt}
        interval={d.interval}
        tz={tz}
      />
    );
  };
  const mrr = part("mrr");
  // headline numbers are totals: with a breakdown the first series is one segment, so no KPI row
  const last = mrr?.[0]?.breakdown == null ? mrr?.[0]?.data[mrr[0].data.length - 1] : undefined;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("revenue.title"), href: `/${org.slug}/${project.slug}/${env.slug}/revenue` },
          { label: t("views.explore") },
        ]}
        title={t("views.explore")}
        description={t("revenue.in_currency", { currency })}
      />

      <section className="flex flex-col gap-3" aria-label={t("web.controls")}>
        <div className="flex flex-wrap items-end gap-3">
          <ChoiceField
            label={t("revenue.metric")}
            value={metric}
            options={METRICS.map((m) => ({
              value: m,
              label: t(`revenue.metric.${m}` as MessageKey),
            }))}
            onChange={setMetric}
            className="w-48"
          />
          <DateRangeField value={range} onChange={setRange} />
          <ChoiceField
            label={t("insights.interval")}
            value={interval}
            options={INTERVALS.map((i) => ({ value: i, label: t(`interval.${i}` as MessageKey) }))}
            onChange={setBucket}
            className="w-28"
          />
          {["mrr", "revenue", "trial_conversion", "dashboard"].includes(metric) && (
            <ChoiceField
              label={t("insights.section.breakdown")}
              value={breakdown}
              options={BREAKDOWNS.map((b) => ({
                value: b,
                label: t(`revenue.breakdown.${b}` as MessageKey),
              }))}
              onChange={setBreakdown}
              className="w-40"
            />
          )}
          {metric === "ltv" && (
            <>
              <ChoiceField
                label={t("revenue.cohort_by")}
                value={cohortBy}
                options={(["first_payment", "signup"] as const).map((c) => ({
                  value: c,
                  label: t(`revenue.cohort_by.${c}` as MessageKey),
                }))}
                onChange={setCohortBy}
                className="w-40"
              />
              <NumberField
                label={t("revenue.periods")}
                value={periods}
                min={1}
                max={36}
                onChange={setPeriods}
                className="w-24"
              />
            </>
          )}
        </div>
        {metric === "cohort_revenue" && (
          <Field className="max-w-sm">
            <FieldLabel>{t("revenue.cohorts")}</FieldLabel>
            {vocab.cohorts.length === 0 ? (
              <p className="text-muted-foreground text-sm">{t("revenue.no_cohorts")}</p>
            ) : (
              // at most 10 cohorts per query
              <Picker
                multiple
                max={10}
                label={t("revenue.cohorts")}
                placeholder={t("revenue.cohorts")}
                options={vocab.cohorts.map((c) => ({ value: c.id, label: c.name }))}
                value={cohortIds}
                onChange={setCohortIds}
              />
            )}
          </Field>
        )}
        <FilterList
          label={t("insights.filters")}
          filters={filters}
          vocab={vocab}
          onChange={setFilters}
        />
      </section>

      {q.isError && <QueryError error={q.error} retry={() => q.refetch()} />}
      {needsCohorts && <p className="text-muted-foreground text-sm">{t("revenue.pick_cohorts")}</p>}
      {q.isPending && !needsCohorts && <Skeleton className="h-72 w-full" />}

      {d && (
        <>
          <CacheInfo meta={d.meta} />
          {last && (
            <div className="grid grid-cols-[repeat(auto-fill,minmax(12rem,1fr))] gap-3">
              {(["mrr", "arr", "customers", "arpa", "customer_churn_rate"] as const).map((k) => (
                <Card key={k}>
                  <CardHeader>
                    <CardDescription>{t(`revenue.measure.${k}` as MessageKey)}</CardDescription>
                    <CardTitle className="truncate text-2xl tabular-nums">
                      {typeof last[k] === "number" ? fmt(k)(last[k] as number) : "–"}
                    </CardTitle>
                  </CardHeader>
                </Card>
              ))}
            </div>
          )}
          {chart("mrr")}
          {mrr && mrr[0]?.breakdown == null && (
            <Movements series={mrr} currency={currency} interval={d.interval} tz={tz} />
          )}
          {chart("revenue")}
          {chart("trial_conversion")}
          {d.metric === "ltv" && d.cohorts && (
            <section className="flex flex-col gap-2" aria-label={t("revenue.metric.ltv")}>
              <div className="grid grid-cols-[repeat(auto-fill,minmax(12rem,1fr))] gap-3">
                <Card>
                  <CardHeader>
                    <CardDescription>{t("revenue.ltv_estimate")}</CardDescription>
                    <CardTitle className="text-2xl tabular-nums">
                      {d.estimate == null ? "–" : fmtMicros(d.estimate, currency)}
                    </CardTitle>
                  </CardHeader>
                </Card>
                <Card>
                  <CardHeader>
                    <CardDescription>{t("revenue.measure.arpa")}</CardDescription>
                    <CardTitle className="text-2xl tabular-nums">
                      {d.arpa == null ? "–" : fmtMicros(d.arpa, currency)}
                    </CardTitle>
                  </CardHeader>
                </Card>
                <Card>
                  <CardHeader>
                    <CardDescription>{t("revenue.mean_churn")}</CardDescription>
                    <CardTitle className="text-2xl tabular-nums">
                      {fmtRatio(d.mean_customer_churn_rate)}
                    </CardTitle>
                  </CardHeader>
                </Card>
              </div>
              <DataTable
                caption={t("revenue.metric.ltv")}
                columns={[
                  t("retention.cohort"),
                  t("retention.size"),
                  ...(d.cohorts[0]?.data ?? []).map((p) =>
                    t("retention.period", { n: String(p.period) }),
                  ),
                ]}
                rows={d.cohorts.map((c) => [
                  c.ts != null ? fmtBucket(c.ts, d.interval, tz) : c.cohort,
                  fmtNumber(c.size),
                  ...c.data.map((p) =>
                    typeof p.ltv === "number" ? fmtMicros(p.ltv, currency) : null,
                  ),
                ])}
              />
            </section>
          )}
          {d.metric === "cohort_revenue" && d.cohorts && (
            <DataTable
              caption={t("revenue.metric.cohort_revenue")}
              columns={[
                t("revenue.cohort"),
                t("revenue.members"),
                t("revenue.measure.revenue"),
                t("revenue.measure.payers"),
                t("revenue.measure.revenue_per_member"),
                t("revenue.measure.arppu"),
              ]}
              rows={d.cohorts.map((c) => [
                vocab.cohorts.find((x) => x.id === c.cohort_id)?.name ?? c.cohort_id,
                fmtNumber(c.members),
                fmtMicros(c.revenue, currency),
                fmtNumber(c.payers),
                fmtMicros(c.revenue_per_member, currency),
                fmtMicros(c.arppu, currency),
              ])}
            />
          )}
        </>
      )}
    </Page>
  );
}
