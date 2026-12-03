// An insight result drawn per kind (08 §2.2): uPlot time series for trends and funnel trends, SVG funnel, retention
// grid, bars for stickiness, lifecycle and time to convert, the paths sankey and the correlation table. Every chart
// sits in a <ChartFrame> (table view, text summary). Points, steps and cells can become cohorts (`onCohort`).
import { Ban } from "lucide-react";
import { useMemo } from "react";
import { type BarSeries, Bars } from "@/components/charts/bars";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { type Columns, summarize, toColumns } from "@/components/charts/data";
import {
  fmtBucket,
  fmtCompact,
  fmtDuration,
  fmtNumber,
  fmtPct,
  fmtRatio,
} from "@/components/charts/format";
import { Funnel } from "@/components/charts/funnel";
import type { GaugeBand } from "@/components/charts/options";
import { RetentionGrid } from "@/components/charts/retention-grid";
import { edgeRows, Sankey } from "@/components/charts/sankey";
import { TimeHeatmap } from "@/components/charts/time-heatmap";
import { TimeSeries, type TimeSeriesMode } from "@/components/charts/time-series";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { Empty, EmptyDescription, EmptyHeader, EmptyTitle } from "@/components/ui/empty";
import { type MessageKey, t } from "@/lib/i18n";
import type {
  CorrelationResult,
  CorrelationRow,
  FunnelResult,
  FunnelSteps,
  InsightResult,
  LifecycleResult,
  PathsResult,
  RetentionResult,
  StickinessResult,
  TrendSeries,
  TrendsResult,
} from "@/lib/insights/types";
import { isShareViz, ShareChart, ShareTable, type ShareVizType } from "./share-viz";

/** Display options stored with a saved insight (`query.viz`); the share vizzes and the gauge options are 15 §4. */
export interface Viz {
  type?: "line" | "area" | "bar" | "stacked" | "number" | "table" | ShareVizType;
  /** pie, donut, treemap, bar list: top N slices, the rest summed into "Other" (pie and donut default 12) */
  limit?: number;
  legend?: boolean;
  /** gauge */
  min?: number;
  max?: number;
  target?: number;
  bands?: GaugeBand[];
}

/** What the "save as cohort" dialog offers: the choices of users at the selected point. */
export interface CohortChoice {
  label: string;
  select: Record<string, unknown>;
}

interface Props {
  result: InsightResult;
  viz?: Viz;
  timeZone?: string;
  onCohort?: (choices: CohortChoice[]) => void;
  onExclude?: (row: CorrelationRow) => void;
  /** time heatmaps: the series math ("4 events" in tooltips), the colour scale and the selected segment */
  math?: string | null;
  scale?: "sqrt" | "linear" | "log";
  segment?: string;
  onSegment?: (key: string) => void;
  /** a tile's body height (time heatmaps fit their cells to it) */
  height?: number;
}

const named = (s: { label: string; breakdown: string | null }) =>
  s.breakdown == null
    ? s.label
    : `${s.label} · ${s.breakdown === "" ? t("insights.none_value") : s.breakdown}`;

export function ResultView(props: Props) {
  const r = props.result;
  switch (r.kind) {
    case "trends":
      return <TrendsView {...props} result={r} />;
    case "funnel":
      return <FunnelView {...props} result={r} />;
    case "retention":
      return <RetentionView {...props} result={r} />;
    case "stickiness":
      return <StickinessView result={r} />;
    case "lifecycle":
      return <LifecycleView result={r} timeZone={props.timeZone} />;
    case "paths":
      return <PathsView result={r} />;
    case "funnel_correlation":
      return <CorrelationView result={r} onExclude={props.onExclude} />;
    case "time_heatmap":
      return (
        <TimeHeatmap
          result={r}
          label={t("insights.chart", { kind: t("kind.time_heatmap") })}
          math={props.math}
          scale={props.scale}
          segment={props.segment}
          onSegment={props.onSegment}
          height={props.height}
        />
      );
    default:
      return null;
  }
}

function NoData() {
  return (
    <Empty>
      <EmptyHeader>
        <EmptyTitle>{t("insights.no_data")}</EmptyTitle>
        <EmptyDescription>{t("insights.no_data_body")}</EmptyDescription>
      </EmptyHeader>
    </Empty>
  );
}

function seriesTable(cols: Columns, interval?: string | null, timeZone?: string, fmt = fmtNumber) {
  return (
    <DataTable
      caption={t("chart.table")}
      columns={[t("chart.bucket"), ...cols.labels]}
      rows={cols.xs.map((x, i) => [
        fmtBucket(x, interval, timeZone),
        ...cols.ys.map((ys) => (ys[i] == null ? null : fmt(ys[i] as number))),
      ])}
    />
  );
}

function TrendsView({ result: r, viz, timeZone, onCohort }: Props & { result: TrendsResult }) {
  const shown = r.formula?.length ? r.formula : r.series;
  const cols = useMemo(
    () => toColumns(shown.map((s) => ({ label: named(s), data: s.data }))),
    [shown],
  );
  const compare = useMemo(
    () =>
      r.compare?.length && !r.formula?.length
        ? toColumns(
            r.compare.map((s) => ({
              label: t("insights.previous", { label: named(s) }),
              data: s.data,
            })),
          )
        : null,
    [r.compare, r.formula],
  );
  if (!cols.xs.length) return <NoData />;
  const type = viz?.type ?? "line";
  const cohortAt = (ts: number) =>
    onCohort?.(
      (r.formula?.length ? [] : r.series).map((s: TrendSeries) => ({
        label: named(s),
        select: {
          series: s.series,
          bucket: ts,
          ...(s.breakdown != null ? { breakdown: s.breakdown } : {}),
        },
      })),
    );
  const summary = summarize(cols, fmtNumber);
  if (isShareViz(type)) {
    const label = t("insights.chart", { kind: t(`viz.${type}`) });
    return (
      <ChartFrame
        label={label}
        summary={summary}
        table={() => <ShareTable result={r} caption={label} />}
      >
        {() => <ShareChart result={r} viz={viz ?? {}} label={label} />}
      </ChartFrame>
    );
  }
  if (type === "number")
    return (
      <section
        className="grid grid-cols-[repeat(auto-fill,minmax(12rem,1fr))] gap-3"
        aria-label={summary}
      >
        {shown.map((s, k) => {
          const total =
            (s as { total?: number | null }).total ??
            s.data.reduce((a, p) => a + (p.value ?? 0), 0);
          return (
            // biome-ignore lint/suspicious/noArrayIndexKey: series are positional
            <Card key={`${k}-${named(s)}`}>
              <CardHeader>
                <CardDescription>{named(s)}</CardDescription>
                <CardTitle className="text-3xl tabular-nums">{fmtNumber(total)}</CardTitle>
              </CardHeader>
            </Card>
          );
        })}
      </section>
    );
  return (
    <ChartFrame
      label={t("insights.chart", { kind: t("kind.trends") })}
      summary={summary}
      table={() => seriesTable(cols, r.interval, timeZone)}
    >
      {(id) =>
        type === "table" ? (
          seriesTable(cols, r.interval, timeZone)
        ) : (
          <TimeSeries
            cols={cols}
            compare={compare}
            mode={type as TimeSeriesMode}
            label={t("insights.chart", { kind: t("kind.trends") })}
            describedBy={id}
            interval={r.interval}
            timeZone={timeZone}
            onSelect={onCohort && !r.formula?.length ? cohortAt : undefined}
          />
        )
      }
    </ChartFrame>
  );
}

function stepsTable(results: FunnelSteps[]) {
  return (
    <DataTable
      caption={t("chart.table")}
      columns={[
        t("funnel.step"),
        t("funnel.breakdown"),
        t("funnel.users"),
        t("funnel.conversion"),
        t("funnel.from_previous"),
        t("funnel.dropped"),
        t("funnel.median_time"),
      ]}
      numeric={(i) => i > 1}
      rows={results.flatMap((res) =>
        res.steps.map((s) => [
          `${s.step + 1}. ${s.label}`,
          res.breakdown ?? "",
          fmtNumber(s.count),
          fmtRatio(s.conversion_rate),
          fmtRatio(s.step_conversion_rate),
          fmtNumber(s.drop_off),
          fmtDuration(s.median_time_to_convert),
        ]),
      )}
    />
  );
}

function FunnelView({ result: r, timeZone, onCohort }: Props & { result: FunnelResult }) {
  if (r.time_to_convert) {
    const ttc = r.time_to_convert;
    if (!ttc.bins.length) return <NoData />;
    const categories = ttc.bins.map((b) => fmtDuration(b.from));
    const series: BarSeries[] = [
      { label: t("funnel.users"), values: ttc.bins.map((b) => b.users) },
    ];
    return (
      <div className="flex flex-col gap-3">
        <div className="flex gap-6 text-sm">
          <span>
            {t("funnel.converted_users")}:{" "}
            <strong className="tabular-nums">{fmtNumber(ttc.users)}</strong>
          </span>
          <span>
            {t("funnel.average")}: <strong>{fmtDuration(ttc.average)}</strong>
          </span>
          <span>
            {t("funnel.median")}: <strong>{fmtDuration(ttc.median)}</strong>
          </span>
        </div>
        <ChartFrame
          label={t("funnel.viz.time_to_convert")}
          summary={t("funnel.ttc_summary", {
            users: fmtNumber(ttc.users),
            median: fmtDuration(ttc.median),
          })}
          table={() => (
            <DataTable
              caption={t("chart.table")}
              columns={[t("funnel.from"), t("funnel.to"), t("funnel.users")]}
              rows={ttc.bins.map((b) => [
                fmtDuration(b.from),
                fmtDuration(b.to),
                fmtNumber(b.users),
              ])}
            />
          )}
        >
          {(id) => (
            <Bars
              categories={categories}
              series={series}
              label={t("funnel.viz.time_to_convert")}
              describedBy={id}
            />
          )}
        </ChartFrame>
      </div>
    );
  }
  if (r.trends) {
    const cols = toColumns(
      r.trends.map((tr) => ({
        label: tr.breakdown ?? t("funnel.conversion"),
        data: tr.data.map((d) => ({ ts: d.ts, value: d.conversion_rate })),
      })),
    );
    if (!cols.xs.length) return <NoData />;
    return (
      <ChartFrame
        label={t("funnel.viz.trends")}
        summary={summarize(cols, fmtRatio)}
        table={() => seriesTable(cols, null, timeZone, fmtRatio)}
      >
        {(id) => (
          <TimeSeries
            cols={cols}
            label={t("funnel.viz.trends")}
            describedBy={id}
            format={fmtRatio}
            timeZone={timeZone}
          />
        )}
      </ChartFrame>
    );
  }
  const results = r.results ?? [];
  if (!results.length || !results[0].steps.length) return <NoData />;
  const first = results[0].steps;
  const last = first[first.length - 1];
  const compare = Array.isArray(r.compare) ? (r.compare as FunnelSteps[]) : null;
  return (
    <div className="flex flex-col gap-4">
      <p className="text-sm">
        {t("funnel.total", {
          rate: fmtRatio(last?.conversion_rate),
          users: fmtNumber(last?.count ?? 0),
        })}
      </p>
      <ChartFrame
        label={t("insights.chart", { kind: t("kind.funnel") })}
        summary={first
          .map((s) => `${s.label}: ${fmtNumber(s.count)} (${fmtRatio(s.conversion_rate)})`)
          .join("; ")}
        table={() => stepsTable(results)}
      >
        {(id) => (
          <Funnel
            results={results}
            label={t("insights.chart", { kind: t("kind.funnel") })}
            describedBy={id}
            onSelect={
              onCohort
                ? (step, breakdown) =>
                    onCohort(
                      [false, ...(step > 0 ? [true] : [])].map((dropoff) => ({
                        label: t(dropoff ? "funnel.cohort_dropped" : "funnel.cohort_reached", {
                          step: step + 1,
                        }),
                        select: {
                          step: step + 1,
                          dropoff,
                          ...(breakdown != null ? { breakdown } : {}),
                        },
                      })),
                    )
                : undefined
            }
          />
        )}
      </ChartFrame>
      {compare && compare.length > 0 && (
        <section aria-label={t("insights.previous_period")} className="flex flex-col gap-2">
          <h3 className="font-medium text-sm">{t("insights.previous_period")}</h3>
          {stepsTable(compare)}
        </section>
      )}
    </div>
  );
}

function RetentionView({ result: r, timeZone, onCohort }: Props & { result: RetentionResult }) {
  if (!r.cohorts.length) return <NoData />;
  const groups = r.breakdowns ?? [{ breakdown: null, cohorts: r.cohorts, average: r.average }];
  const curve = toColumns(
    groups.map((g) => ({
      label: g.breakdown ?? t("retention.average"),
      data: g.average.data.map((a) => ({ ts: a.period, value: a.weighted_pct })),
    })),
  );
  const grid = (g: (typeof groups)[number]) => (
    <RetentionGrid
      cohorts={g.cohorts}
      average={g.average}
      interval={r.interval}
      timeZone={timeZone}
      label={t("insights.chart", { kind: t("kind.retention") })}
      onSelect={
        onCohort
          ? (co, period) =>
              onCohort([
                {
                  label: t("retention.cohort_cell", {
                    cohort: fmtBucket(co.ts, r.interval, timeZone),
                    period,
                  }),
                  select: {
                    cohort: co.ts,
                    period,
                    ...(co.breakdown != null ? { breakdown: co.breakdown } : {}),
                  },
                },
              ])
          : undefined
      }
    />
  );
  return (
    <div className="flex flex-col gap-4">
      <p className="text-muted-foreground text-sm">
        {t("retention.summary", { start: r.start_event, ret: r.return_event })}
      </p>
      <ChartFrame
        label={t("retention.curve")}
        summary={summarize(curve, fmtPct)}
        table={() => (
          <DataTable
            caption={t("chart.table")}
            columns={[t("retention.period_col"), ...curve.labels]}
            rows={curve.xs.map((x, i) => [x, ...curve.ys.map((ys) => fmtPct(ys[i]))])}
          />
        )}
      >
        {(id) => (
          <TimeSeries
            cols={curve}
            time={false}
            height={200}
            label={t("retention.curve")}
            describedBy={id}
            format={fmtPct}
          />
        )}
      </ChartFrame>
      {groups.map((g) => (
        <section
          key={g.breakdown ?? "$all"}
          className="flex flex-col gap-2"
          aria-label={g.breakdown ?? t("retention.cohorts")}
        >
          {g.breakdown != null && <h3 className="font-medium text-sm">{g.breakdown}</h3>}
          {grid(g)}
        </section>
      ))}
    </div>
  );
}

function StickinessView({ result: r }: { result: StickinessResult }) {
  if (!r.series.length) return <NoData />;
  const categories = Array.from({ length: r.intervals }, (_, i) =>
    t("stickiness.windows", { n: i + 1, interval: t(`interval.${r.interval}` as MessageKey) }),
  );
  const series: BarSeries[] = [
    ...r.series.map((s) => ({ label: named(s), values: s.data.map((d) => d.users) })),
    ...(r.compare ?? []).map((s) => ({
      label: t("insights.previous", { label: named(s) }),
      values: s.data.map((d) => d.users),
    })),
  ];
  return (
    <ChartFrame
      label={t("insights.chart", { kind: t("kind.stickiness") })}
      summary={r.series.map((s) => `${named(s)}: ${fmtNumber(s.total)}`).join("; ")}
      table={() => (
        <DataTable
          caption={t("chart.table")}
          columns={[t("stickiness.active_in"), ...series.map((s) => s.label)]}
          rows={categories.map((c, i) => [c, ...series.map((s) => fmtNumber(s.values[i]))])}
        />
      )}
    >
      {(id) => (
        <Bars
          categories={categories.map((_, i) => String(i + 1))}
          series={series}
          label={t("insights.chart", { kind: t("kind.stickiness") })}
          describedBy={id}
        />
      )}
    </ChartFrame>
  );
}

const STATES = ["new", "returning", "resurrecting", "dormant"] as const;

function LifecycleView({ result: r, timeZone }: { result: LifecycleResult; timeZone?: string }) {
  if (!r.series.length) return <NoData />;
  return (
    <div className="flex flex-col gap-6">
      {r.series.slice(0, 10).map((s) => {
        const categories = s.data.map((d) => fmtBucket(d.ts, r.interval, timeZone));
        const series: BarSeries[] = STATES.map((st, k) => ({
          label: t(`lifecycle.${st}` as MessageKey),
          values: s.data.map((d) => d[st]),
          color: k,
        }));
        const title = named(s);
        return (
          <ChartFrame
            key={title}
            label={title}
            summary={series
              .map(
                (b) =>
                  `${b.label}: ${fmtNumber(b.values.reduce<number>((a, v) => a + (v ?? 0), 0))}`,
              )
              .join("; ")}
            table={() => (
              <DataTable
                caption={title}
                columns={[t("chart.bucket"), ...series.map((b) => b.label)]}
                rows={s.data.map((d, i) => [
                  `${categories[i]}${d.incomplete ? ` (${t("lifecycle.incomplete")})` : ""}`,
                  ...STATES.map((st) => fmtNumber(d[st])),
                ])}
              />
            )}
          >
            {(id) => (
              <Bars
                categories={categories}
                series={series}
                stacked
                label={title}
                describedBy={id}
              />
            )}
          </ChartFrame>
        );
      })}
      {r.series.length > 10 && (
        <p className="text-muted-foreground text-sm">
          {t("chart.summary_more", { n: r.series.length - 10 })}
        </p>
      )}
    </div>
  );
}

function PathsView({ result: r }: { result: PathsResult }) {
  if (!r.edges.length) return <NoData />;
  const columns = [t("paths.level"), t("paths.source"), t("paths.target"), t("paths.count")];
  const top = [...r.nodes].sort((a, b) => b.drop_off - a.drop_off).slice(0, 10);
  return (
    <div className="flex flex-col gap-4">
      <ChartFrame
        label={t("insights.chart", { kind: t("kind.paths") })}
        summary={t("paths.summary", { nodes: r.nodes.length, edges: r.edges.length })}
        table={() => <DataTable caption={t("chart.table")} columns={columns} rows={edgeRows(r)} />}
      >
        {(id) => (
          <Sankey
            result={r}
            columns={columns}
            label={t("insights.chart", { kind: t("kind.paths") })}
            describedBy={id}
          />
        )}
      </ChartFrame>
      <section className="flex flex-col gap-2" aria-label={t("paths.drop_offs")}>
        <h3 className="font-medium text-sm">{t("paths.drop_offs")}</h3>
        <DataTable
          caption={t("paths.drop_offs")}
          columns={[
            t("paths.level"),
            t("paths.node"),
            t("paths.count"),
            t("paths.dropped"),
            t("paths.continued"),
          ]}
          rows={top.map((n) => [
            n.level,
            n.node.name,
            fmtNumber(n.count),
            fmtNumber(n.drop_off),
            fmtNumber(n.continued),
          ])}
        />
      </section>
    </div>
  );
}

const featureName = (row: CorrelationRow) =>
  row.event ??
  `${row.scope}.${row.prop} = ${row.value === "" ? t("insights.none_value") : row.value}`;

function CorrelationView({
  result: r,
  onExclude,
}: {
  result: CorrelationResult;
  onExclude?: (row: CorrelationRow) => void;
}) {
  if (!r.results.length) return <NoData />;
  return (
    <div className="flex flex-col gap-3">
      <p className="text-sm">
        {t("correlation.totals", {
          converted: fmtNumber(r.converted),
          dropped: fmtNumber(r.dropped),
        })}
      </p>
      <div className="overflow-auto rounded-lg border">
        <table
          className="w-full text-sm"
          aria-label={t("insights.chart", { kind: t("kind.funnel_correlation") })}
        >
          <thead>
            <tr className="text-start">
              <th scope="col" className="p-2 text-start font-medium">
                {t("correlation.feature")}
              </th>
              <th scope="col" className="p-2 text-start font-medium">
                {t("correlation.direction")}
              </th>
              <th scope="col" className="p-2 text-end font-medium">
                {t("correlation.odds")}
              </th>
              <th scope="col" className="p-2 text-end font-medium">
                {t("correlation.converted")}
              </th>
              <th scope="col" className="p-2 text-end font-medium">
                {t("correlation.dropped")}
              </th>
              <th scope="col" className="p-2 text-end font-medium">
                {t("correlation.p_value")}
              </th>
              {onExclude && (
                <th scope="col" className="p-2">
                  <span className="sr-only">{t("correlation.actions")}</span>
                </th>
              )}
            </tr>
          </thead>
          <tbody>
            {r.results.map((row) => {
              const name = featureName(row);
              return (
                <tr key={`${name}-${row.breakdown}`} className="border-t">
                  <td className="p-2 font-mono text-xs">
                    {name}
                    {row.breakdown != null && (
                      <span className="ms-1 text-muted-foreground">· {row.breakdown}</span>
                    )}
                  </td>
                  <td className="p-2">
                    <Badge
                      variant={
                        row.correlation === "success"
                          ? "success"
                          : row.correlation === "failure"
                            ? "error"
                            : "secondary"
                      }
                    >
                      {t(`correlation.${row.correlation}` as MessageKey)}
                    </Badge>
                  </td>
                  <td className="p-2 text-end tabular-nums">{fmtCompact(row.odds_ratio)}</td>
                  <td className="p-2 text-end tabular-nums">{fmtNumber(row.converted)}</td>
                  <td className="p-2 text-end tabular-nums">{fmtNumber(row.dropped)}</td>
                  <td className="p-2 text-end tabular-nums">{row.p_value.toPrecision(2)}</td>
                  {onExclude && (
                    <td className="p-2 text-end">
                      <Button
                        variant="ghost"
                        size="icon-xs"
                        aria-label={t("correlation.exclude", { name })}
                        onClick={() => onExclude(row)}
                      >
                        <Ban aria-hidden />
                      </Button>
                    </td>
                  )}
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
    </div>
  );
}
