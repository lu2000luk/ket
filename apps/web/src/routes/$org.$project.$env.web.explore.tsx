// `/web/explore` (08 §2.5; #285 made `/web` a view, this explorer is its "Explore"): web analytics from `insights.web` — overview tiles with the previous period, visitors /
// pageviews / sessions over time, top tables (pages, entry/exit, referrers, channels, UTM, devices, browsers, OS,
// screens, geography, languages, hosts, outbound links, 404s), web vitals with ratings, engagement and goals, plus
// realtime visitors (`insights.web_live`, every 15 s) and release adoption (`insights.release_adoption`).
// shortcut: countries as a table, not a <GeoMap> — the map needs world geometry no pinned package ships.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Plus, RefreshCw, X } from "lucide-react";
import { useMemo, useState } from "react";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { summarize, toColumns } from "@/components/charts/data";
import {
  fmtBucket,
  fmtCompact,
  fmtDuration,
  fmtNumber,
  fmtPct,
  fmtRatio,
} from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { CacheInfo } from "@/components/insights/cache";
import { ChoiceField, NumberField, TextField } from "@/components/insights/fields";
import { FilterList } from "@/components/insights/filters";
import { DateRangeField } from "@/components/insights/options";
import {
  aggregateSource,
  sourceOptions,
  useAnalyticsSources,
  useVocab,
} from "@/components/insights/vocab";
import { Page, PageHeader, Panel } from "@/components/page";
import { AggregateOnly, NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { useApi, useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { INTERVALS } from "@/lib/insights/ast";
import type { DateRange, InsightFilter, Interval, QueryMeta } from "@/lib/insights/types";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";
import { en } from "@/messages/en";

export const Route = createFileRoute("/$org/$project/$env/web/explore")({
  component: WebAnalytics,
});

type Row = Record<string, string | number | null>;
interface Vital {
  p50: number | null;
  p75: number | null;
  p90: number | null;
  p99: number | null;
  samples: number;
  good: number | null;
  needs_improvement: number | null;
  poor: number | null;
  rating: "good" | "needs_improvement" | "poor" | null;
}
interface Period {
  overview: {
    visitors: number;
    pageviews: number;
    sessions: number;
    bounce_rate: number | null;
    avg_session_duration: number | null;
    goals?: {
      name: string;
      visitors: number;
      conversions: number;
      conversion_rate: number | null;
    }[];
  };
  series: { ts: number; visitors: number; pageviews: number; sessions: number }[];
  tables: Record<string, Row[]>;
  vitals?: { samples: number; pages?: Row[] } & Partial<Record<(typeof VITALS)[number], Vital>>;
  engagement?: {
    pageleaves: number;
    avg_scroll_pct: number | null;
    deep_scroll_rate: number | null;
    avg_time_on_page: number | null;
    pages?: Row[];
  };
}
type WebResult = Period & {
  interval: string;
  timezone: string;
  compare: Period | null;
  meta: QueryMeta & { aggregate_only?: boolean };
};
interface Goal {
  name: string;
  event?: string | null;
  path?: string | null;
}

const VITALS = ["lcp", "inp", "cls", "fcp", "ttfb"] as const;
const TABLES = [
  "pages",
  "entry_pages",
  "exit_pages",
  "referrers",
  "channel_types",
  "utm_sources",
  "utm_mediums",
  "utm_campaigns",
  "utm_contents",
  "utm_terms",
  "device_types",
  "browsers",
  "os",
  "screen_sizes",
  "countries",
  "regions",
  "cities",
  "languages",
  "hostnames",
  "outbound_links",
  "not_found_pages",
] as const;

function delta(cur: number | null | undefined, prev: number | null | undefined) {
  if (cur == null || prev == null || prev === 0) return null;
  return (cur - prev) / prev;
}

function Stat({
  label,
  value,
  previous,
}: {
  label: string;
  value: string;
  previous?: { text: string; change: number | null } | null;
}) {
  return (
    <Card>
      <CardHeader>
        <CardDescription>{label}</CardDescription>
        <CardTitle className="truncate text-2xl tabular-nums" title={value}>
          {value}
        </CardTitle>
        {previous && (
          <p className="text-muted-foreground text-xs tabular-nums">
            {t("web.previous", { value: previous.text })}
            {previous.change != null &&
              ` (${previous.change >= 0 ? "▲" : "▼"} ${fmtRatio(Math.abs(previous.change))})`}
          </p>
        )}
      </CardHeader>
    </Card>
  );
}

function Live({ envId }: { envId: string }) {
  const live = useOpQuery<{
    visitors: number;
    sessions?: number;
    pageviews: number;
    minutes: number;
    pages?: Row[];
  }>("insights.web_live", { env_id: envId, minutes: 5 }, { staleTime: 0, refetchInterval: 15_000 });
  return (
    <Card>
      <CardHeader>
        <CardDescription>{t("web.live", { minutes: live.data?.minutes ?? 5 })}</CardDescription>
        <CardTitle className="text-2xl tabular-nums">
          {live.isPending ? <Skeleton className="h-8 w-16" /> : fmtNumber(live.data?.visitors)}
        </CardTitle>
        {live.data && (
          <p className="text-muted-foreground text-xs">
            {t("web.live_detail", {
              pageviews: fmtNumber(live.data.pageviews),
              page: String(live.data.pages?.[0]?.value ?? "–"),
            })}
          </p>
        )}
      </CardHeader>
    </Card>
  );
}

function rowsOf(name: string, rows: Row[]) {
  const cols = rows[0] ? Object.keys(rows[0]) : ["value"];
  return {
    columns: cols.map((c) =>
      c === "value"
        ? t(`web.table.${name}` as MessageKey)
        : `web.col.${c}` in en
          ? t(`web.col.${c}` as MessageKey)
          : c,
    ),
    rows: rows.map((r) =>
      cols.map((c) => {
        const v = r[c];
        if (c === "value") return v === "" ? t("web.direct") : v;
        if (typeof v !== "number") return v;
        return c.endsWith("_rate") ? fmtRatio(v) : fmtNumber(v);
      }),
    ),
  };
}

function Releases({
  envId,
  range,
  totals,
}: {
  envId: string;
  range: DateRange;
  /** the page counts an aggregate-only source: no events is no surprise */
  totals: boolean;
}) {
  const r = useOpQuery<{
    versions: string[];
    buckets: { ts: number; versions: { version: string; share: number }[] }[];
    interval?: string;
  }>("insights.release_adoption", { env_id: envId, date_range: range }, { staleTime: 0 });
  const cols = useMemo(() => {
    const d = r.data;
    if (!d) return null;
    return toColumns(
      d.versions.map((v) => ({
        label: v,
        data: d.buckets.map((b) => ({
          ts: b.ts,
          value: b.versions.find((x) => x.version === v)?.share ?? 0,
        })),
      })),
    );
  }, [r.data]);
  if (r.isError) return <QueryError error={r.error} retry={() => r.refetch()} />;
  if (!cols) return <Skeleton className="h-48 w-full" />;
  if (!cols.xs.length && totals)
    return (
      <Panel>
        <AggregateOnly title={t("source.aggregate_only_one", { what: t("web.releases") })} />
      </Panel>
    );
  if (!cols.xs.length)
    return <p className="text-muted-foreground text-sm">{t("insights.no_data")}</p>;
  return (
    <ChartFrame
      label={t("web.releases")}
      summary={summarize(cols, fmtRatio)}
      table={() => (
        <DataTable
          caption={t("web.releases")}
          columns={[t("chart.bucket"), ...cols.labels]}
          rows={cols.xs.map((x, i) => [
            fmtBucket(x, r.data?.interval),
            ...cols.ys.map((ys) => fmtRatio(ys[i])),
          ])}
        />
      )}
    >
      {(id) => (
        <TimeSeries
          cols={cols}
          mode="stacked"
          label={t("web.releases")}
          describedBy={id}
          format={fmtRatio}
          interval={r.data?.interval}
        />
      )}
    </ChartFrame>
  );
}

function WebAnalytics() {
  const { org, project, env } = Route.useRouteContext();
  const vocab = useVocab(project, env);
  // `insights.web` does not ask another Ket
  const sources = useAnalyticsSources(project, env).filter((s) => !s.source?.startsWith("peer:"));
  const [source, setSource] = useState<string | undefined>(undefined);
  const [range, setRange] = useState<DateRange>({ from: "-7d" });
  const [interval, setBucket] = useState<Interval | undefined>(undefined);
  const [compare, setCompare] = useState(true);
  const [bots, setBots] = useState<"exclude" | "include" | "only">("exclude");
  const [prefix, setPrefix] = useState("");
  const [filters, setFilters] = useState<InsightFilter[]>([]);
  const [goals, setGoals] = useState<Goal[]>([]);
  const [limit, setLimit] = useState<number | undefined>(10);
  const [refreshing, setRefreshing] = useState(false);
  const api = useApi();
  const qc = useQueryClient();
  // its numbers cannot be filtered: what was typed stays, but is not sent
  const aggregate = aggregateSource(sources, source);
  const off = aggregate && t("source.totals_only", { name: aggregate.name ?? "" });

  // typed fields (prefix, custom range, timezone) send once they settle, not per keystroke
  const input = useDebounced({
    env_id: env.id,
    date_range: range,
    ...(interval ? { interval } : {}),
    ...(compare ? { compare: "previous_period" } : {}),
    bots: off ? "exclude" : bots,
    ...(source ? { source } : {}),
    ...(prefix && !off ? { path_prefix: prefix } : {}),
    ...(filters.length && !off ? { filters } : {}),
    ...(goals.filter((g) => g.name && (g.event || g.path)).length
      ? { goals: goals.filter((g) => g.name && (g.event || g.path)) }
      : {}),
    ...(limit ? { limit } : {}),
  });
  const q = useOpQuery<WebResult>("insights.web", input, {
    staleTime: 0,
    enabled: can(project, "insights:read"),
  });
  // refresh: one run that skips the result cache, written over this query's data
  const onRefresh = async () => {
    setRefreshing(true);
    try {
      qc.setQueryData(
        ["insights.web", input],
        await api.op<WebResult>("insights.web", { ...input, refresh: true }),
      );
    } catch (e) {
      toast.error(e);
    } finally {
      setRefreshing(false);
    }
  };
  const tz = q.data?.timezone ?? project.timezone;

  if (!can(project, "insights:read")) return <NoAccess />;
  const d = q.data;
  const prev = d?.compare;
  const ov = d?.overview;
  const picks = sourceOptions(sources, source);
  // totals only (Plausible): no live visitors, vitals or engagement, and only the breakdowns it has
  const totals = d ? d.meta.aggregate_only === true : !!aggregate;
  const tables = TABLES.filter((name) => !totals || d?.tables[name]);
  const cols = d
    ? toColumns(
        (["visitors", "pageviews", "sessions"] as const).map((k) => ({
          label: t(`web.${k}` as MessageKey),
          data: d.series.map((s) => ({ ts: s.ts, value: s[k] })),
        })),
      )
    : null;
  const prevCols =
    prev && cols
      ? toColumns(
          (["visitors", "pageviews", "sessions"] as const).map((k) => ({
            label: t("insights.previous", { label: t(`web.${k}` as MessageKey) }),
            data: prev.series.map((s) => ({ ts: s.ts, value: s[k] })),
          })),
        )
      : null;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("web.title"), href: `/${org.slug}/${project.slug}/${env.slug}/web` },
          { label: t("views.explore") },
        ]}
        title={t("views.explore")}
        actions={
          <>
            {/* here it moves nothing when the sources arrive */}
            {picks.length > 0 && (
              <ChoiceField
                label={t("insights.source")}
                hideLabel
                value={source ?? "default"}
                options={[{ value: "default", label: t("web.source_default") }, ...picks]}
                onChange={(v) => setSource(v === "default" ? undefined : v)}
                className="w-48"
              />
            )}
            <Button
              variant="outline"
              size="sm"
              onClick={onRefresh}
              disabled={q.isFetching || refreshing}
            >
              <RefreshCw aria-hidden />
              {t("insights.refresh")}
            </Button>
          </>
        }
      />

      <section className="flex flex-col gap-3" aria-label={t("web.controls")}>
        <div className="flex flex-wrap items-end gap-3">
          <DateRangeField value={range} onChange={setRange} />
          <ChoiceField
            label={t("insights.interval")}
            value={interval ?? "auto"}
            options={[
              { value: "auto", label: t("interval.auto") },
              ...INTERVALS.map((i) => ({
                value: i as string,
                label: t(`interval.${i}` as MessageKey),
              })),
            ]}
            onChange={(v) => setBucket(v === "auto" ? undefined : (v as Interval))}
            className="w-32"
          />
          <ChoiceField
            label={t("insights.compare")}
            value={compare ? "previous_period" : "none"}
            options={[
              { value: "none", label: t("compare.none") },
              { value: "previous_period", label: t("compare.previous_period") },
            ]}
            onChange={(v) => setCompare(v === "previous_period")}
            className="w-44"
          />
          <ChoiceField
            label={t("web.bots")}
            value={bots}
            options={(["exclude", "include", "only"] as const).map((b) => ({
              value: b,
              label: t(`web.bots.${b}` as MessageKey),
            }))}
            onChange={setBots}
            className="w-36"
            off={off}
          />
          <TextField
            label={t("web.path_prefix")}
            value={prefix}
            placeholder="/blog"
            onChange={setPrefix}
            className="w-40"
            off={off}
          />
          <NumberField
            label={t("web.limit")}
            value={limit}
            min={1}
            max={25}
            onChange={setLimit}
            className="w-24"
          />
        </div>
        <FilterList
          label={t("insights.filters")}
          filters={filters}
          vocab={vocab}
          onChange={setFilters}
          off={off}
        />
        <div className="flex flex-col gap-2">
          <span className="text-muted-foreground text-xs">{t("web.goals")}</span>
          <ul className="flex flex-col gap-2">
            {goals.map((g, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
              <li key={i} className="flex flex-wrap items-end gap-2">
                <TextField
                  label={t("web.goal_name", { n: i + 1 })}
                  value={g.name}
                  onChange={(name) => setGoals(goals.map((x, j) => (j === i ? { ...x, name } : x)))}
                  className="w-40"
                />
                <TextField
                  label={t("web.goal_event", { n: i + 1 })}
                  value={g.event ?? ""}
                  placeholder="signup"
                  onChange={(event) =>
                    setGoals(
                      goals.map((x, j) =>
                        j === i ? { ...x, event: event || null, path: event ? null : x.path } : x,
                      ),
                    )
                  }
                  className="w-40"
                />
                <TextField
                  label={t("web.goal_path", { n: i + 1 })}
                  value={g.path ?? ""}
                  placeholder="/checkout/**"
                  onChange={(path) =>
                    setGoals(
                      goals.map((x, j) =>
                        j === i ? { ...x, path: path || null, event: path ? null : x.event } : x,
                      ),
                    )
                  }
                  className="w-40"
                />
                <Button
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("web.goal_remove", { n: i + 1 })}
                  onClick={() => setGoals(goals.filter((_, j) => j !== i))}
                >
                  <X aria-hidden />
                </Button>
              </li>
            ))}
          </ul>
          <Button
            variant="outline"
            size="xs"
            className="self-start"
            onClick={() => setGoals([...goals, { name: "" }])}
          >
            <Plus aria-hidden />
            {t("web.goal_add")}
          </Button>
        </div>
      </section>

      {q.isError && <QueryError error={q.error} retry={() => q.refetch()} />}

      <div className="grid grid-cols-[repeat(auto-fill,minmax(12rem,1fr))] gap-3">
        {/* it has no source filter, so a picked source hides it */}
        {!totals && !source && <Live envId={env.id} />}
        {ov ? (
          <>
            <Stat
              label={t("web.visitors")}
              value={fmtNumber(ov.visitors)}
              previous={
                prev && {
                  text: fmtNumber(prev.overview.visitors),
                  change: delta(ov.visitors, prev.overview.visitors),
                }
              }
            />
            <Stat
              label={t("web.pageviews")}
              value={fmtNumber(ov.pageviews)}
              previous={
                prev && {
                  text: fmtNumber(prev.overview.pageviews),
                  change: delta(ov.pageviews, prev.overview.pageviews),
                }
              }
            />
            <Stat
              label={t("web.sessions")}
              value={fmtNumber(ov.sessions)}
              previous={
                prev && {
                  text: fmtNumber(prev.overview.sessions),
                  change: delta(ov.sessions, prev.overview.sessions),
                }
              }
            />
            <Stat
              label={t("web.bounce_rate")}
              value={fmtRatio(ov.bounce_rate)}
              previous={prev && { text: fmtRatio(prev.overview.bounce_rate), change: null }}
            />
            <Stat
              label={t("web.session_duration")}
              value={fmtDuration(ov.avg_session_duration)}
              previous={
                prev && { text: fmtDuration(prev.overview.avg_session_duration), change: null }
              }
            />
          </>
        ) : (
          q.isPending && <Skeleton className="col-span-5 h-24" />
        )}
      </div>

      {ov?.goals && ov.goals.length > 0 && (
        <DataTable
          caption={t("web.goals")}
          columns={[
            t("web.goal"),
            t("web.col.visitors"),
            t("web.col.conversions"),
            t("web.col.conversion_rate"),
          ]}
          rows={ov.goals.map((g) => [
            g.name,
            fmtNumber(g.visitors),
            fmtNumber(g.conversions),
            fmtRatio(g.conversion_rate),
          ])}
        />
      )}

      {d && <CacheInfo meta={d.meta} />}

      {cols && cols.xs.length > 0 && (
        <ChartFrame
          label={t("web.over_time")}
          summary={summarize(cols, fmtNumber)}
          table={() => (
            <DataTable
              caption={t("web.over_time")}
              columns={[t("chart.bucket"), ...cols.labels]}
              rows={cols.xs.map((x, i) => [
                fmtBucket(x, d?.interval, tz),
                ...cols.ys.map((ys) => fmtNumber(ys[i])),
              ])}
            />
          )}
        >
          {(id) => (
            <TimeSeries
              cols={cols}
              compare={prevCols}
              label={t("web.over_time")}
              describedBy={id}
              interval={d?.interval}
              timeZone={tz}
            />
          )}
        </ChartFrame>
      )}

      {d && (
        <Tabs defaultValue="pages">
          <TabsList aria-label={t("web.tables")} className="flex-wrap">
            {tables.map((name) => (
              <TabsTab key={name} value={name}>
                {t(`web.table.${name}` as MessageKey)}
              </TabsTab>
            ))}
          </TabsList>
          {tables.map((name) => {
            const { columns, rows } = rowsOf(name, d.tables[name] ?? []);
            return (
              <TabsPanel key={name} value={name} className="pt-3">
                {rows.length ? (
                  <DataTable
                    caption={t(`web.table.${name}` as MessageKey)}
                    columns={columns}
                    rows={rows}
                  />
                ) : (
                  <p className="text-muted-foreground text-sm">{t("insights.no_data")}</p>
                )}
              </TabsPanel>
            );
          })}
        </Tabs>
      )}

      {totals && (
        <Panel>
          <AggregateOnly what={t("web.vitals_engagement")} />
        </Panel>
      )}

      {d?.vitals && (
        <section className="flex flex-col gap-3" aria-label={t("web.vitals")}>
          <h2 className="font-semibold text-lg">{t("web.vitals")}</h2>
          <div className="grid grid-cols-[repeat(auto-fill,minmax(12rem,1fr))] gap-3">
            {VITALS.map((v) => {
              const m = d.vitals?.[v];
              const ms = v !== "cls";
              const fmt = (n: number | null | undefined) =>
                n == null ? "–" : ms ? t("web.ms", { n: fmtCompact(Math.round(n)) }) : fmtNumber(n);
              return (
                <Card key={v}>
                  <CardHeader>
                    <CardDescription>{t(`web.vital.${v}` as MessageKey)}</CardDescription>
                    <CardTitle className="text-xl tabular-nums">{fmt(m?.p75)}</CardTitle>
                  </CardHeader>
                  <CardPanel className="flex flex-col gap-1 text-xs">
                    {m?.rating && (
                      <Badge
                        variant={
                          m.rating === "good"
                            ? "success"
                            : m.rating === "poor"
                              ? "error"
                              : "warning"
                        }
                        className="self-start"
                      >
                        {t(`web.rating.${m.rating}` as MessageKey)}
                      </Badge>
                    )}
                    <span className="text-muted-foreground">
                      {t("web.vital_shares", {
                        good: fmtRatio(m?.good),
                        ni: fmtRatio(m?.needs_improvement),
                        poor: fmtRatio(m?.poor),
                      })}
                    </span>
                    <span className="text-muted-foreground">
                      {t("web.vital_pcts", {
                        p50: fmt(m?.p50),
                        p90: fmt(m?.p90),
                        p99: fmt(m?.p99),
                      })}
                    </span>
                  </CardPanel>
                </Card>
              );
            })}
          </div>
          {d.vitals.pages && d.vitals.pages.length > 0 && (
            <DataTable caption={t("web.vitals_pages")} {...rowsOf("pages", d.vitals.pages)} />
          )}
        </section>
      )}

      {d?.engagement && (
        <section className="flex flex-col gap-3" aria-label={t("web.engagement")}>
          <h2 className="font-semibold text-lg">{t("web.engagement")}</h2>
          <div className="grid grid-cols-[repeat(auto-fill,minmax(12rem,1fr))] gap-3">
            <Stat label={t("web.pageleaves")} value={fmtNumber(d.engagement.pageleaves)} />
            <Stat label={t("web.scroll")} value={fmtPct(d.engagement.avg_scroll_pct)} />
            <Stat label={t("web.deep_scroll")} value={fmtRatio(d.engagement.deep_scroll_rate)} />
            <Stat
              label={t("web.time_on_page")}
              value={fmtDuration(d.engagement.avg_time_on_page)}
            />
          </div>
          {d.engagement.pages && d.engagement.pages.length > 0 && (
            <DataTable
              caption={t("web.engagement_pages")}
              {...rowsOf("pages", d.engagement.pages)}
            />
          )}
        </section>
      )}

      <section className="flex flex-col gap-3" aria-label={t("web.releases")}>
        <h2 className="font-semibold text-lg">{t("web.releases")}</h2>
        <Releases envId={env.id} range={range} totals={totals} />
      </section>
    </Page>
  );
}
