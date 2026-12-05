// The OpenTelemetry metric insight builder (12 §6.4, `/insights/new?kind=otel_metric`, a saved `otel_metric`
// insight): the metric (otel_metrics.names), aggregation, group by, attribute filters, interval and range on the
// left; the series (otel_metrics.query, the trends result shape) drawn by the insight result view on the right.
// Save / Save as new / Delete go through insights.create / update / delete like every insight.
import { useNavigate } from "@tanstack/react-router";
import {
  AreaChart,
  ChartColumn,
  ChartLine,
  Copy,
  Ellipsis,
  Hash,
  LayoutDashboard,
  type LucideIcon,
  Plus,
  RefreshCw,
  Save,
  Table2,
  Trash2,
  X,
} from "lucide-react";
import { useEffect, useState } from "react";
import { AddToDashboardDialog } from "@/components/dashboards/add-to-dashboard";
import { Choice } from "@/components/data/parts";
import { ConfirmDialog, SaveDialog } from "@/components/insights/dialogs";
import { ChoiceField, Labelled } from "@/components/insights/fields";
import { Section } from "@/components/insights/options";
import { ResultView, type Viz } from "@/components/insights/result-view";
import { Page, PageHeader, Panel } from "@/components/page";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import type { InsightResult, SavedInsight } from "@/lib/insights/types";
import { AGGREGATIONS, type MetricName, type MetricQuery } from "@/lib/otel";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { toast } from "@/lib/toast";

const RANGES = ["1h", "24h", "7d", "30d", "90d"] as const;
const RANGE_MS: Record<(typeof RANGES)[number], number> = {
  "1h": 3_600_000,
  "24h": 86_400_000,
  "7d": 604_800_000,
  "30d": 2_592_000_000,
  "90d": 7_776_000_000,
};
const VIZ: { type: NonNullable<Viz["type"]>; icon: LucideIcon }[] = [
  { type: "line", icon: ChartLine },
  { type: "area", icon: AreaChart },
  { type: "bar", icon: ChartColumn },
  { type: "number", icon: Hash },
  { type: "table", icon: Table2 },
];
const DEBOUNCE_MS = 300;

/** The new-insight builder's starting query (`?kind=otel_metric`). */
export const blankMetricQuery = (): MetricQuery => ({
  kind: "otel_metric",
  name: "",
  aggregation: "avg",
  range: "24h",
});

export function MetricInsightEditor({
  org,
  project,
  env,
  initial,
  saved,
}: {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  initial: MetricQuery;
  saved?: SavedInsight;
}) {
  const navigate = useNavigate();
  const [q, setQ] = useState<MetricQuery>(initial);
  const [run, setRun] = useState<MetricQuery>(initial);
  const [dialog, setDialog] = useState<"save" | "save_as" | "delete" | null>(null);
  const [adding, setAdding] = useState(false);
  const [draft, setDraft] = useState("");
  const canWrite = can(project, "insights:write");
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const set = (patch: Partial<MetricQuery>) => setQ((cur) => ({ ...cur, ...patch }));

  useEffect(() => {
    const h = setTimeout(() => setRun(q), DEBOUNCE_MS);
    return () => clearTimeout(h);
  }, [q]);

  const names = useOpQuery<{ metrics: MetricName[] }>("otel_metrics.names", { env_id: env.id });
  const metrics = names.data?.metrics ?? [];
  const metric = metrics.find((m) => m.name === q.name);
  const range = run.range ?? "24h";
  // the window is rounded to the minute so a re-render does not change the query key
  const to = Math.floor(Date.now() / 60_000) * 60_000;
  const input = {
    env_id: env.id,
    name: run.name,
    aggregation: run.aggregation ?? "avg",
    ...(run.group_by ? { group_by: run.group_by } : {}),
    ...(run.filters?.length ? { filters: run.filters } : {}),
    ...(run.interval ? { interval: run.interval } : {}),
    from: new Date(to - RANGE_MS[range]).toISOString(),
    to: new Date(to).toISOString(),
  };
  const result = useOpQuery<InsightResult>("otel_metrics.query", input, { enabled: !!run.name });

  const viz: Viz = { type: (q.viz?.type as Viz["type"]) ?? "line" };
  const stored = (): MetricQuery => {
    const { filters, group_by, interval, ...rest } = q;
    return {
      ...rest,
      ...(group_by ? { group_by } : {}),
      ...(filters?.length ? { filters } : {}),
      ...(interval ? { interval } : {}),
    };
  };

  const create = useOpMutation<SavedInsight>("insights.create");
  const update = useOpMutation<SavedInsight>("insights.update", {
    onSuccess: () => toast.success(t("insights.saved")),
  });
  const del = useOpMutation("insights.delete", {
    onSuccess: () => {
      toast.success(t("insights.deleted"));
      void navigate({ to: `${base}/insights` });
    },
    onError: (e) => toast.error(e),
  });

  const addFilter = () => {
    const i = draft.indexOf("=");
    if (i < 1) return;
    const f = { key: draft.slice(0, i).trim(), value: draft.slice(i + 1).trim() };
    if (q.filters?.some((x) => x.key === f.key && x.value === f.value)) return;
    set({ filters: [...(q.filters ?? []), f] });
    setDraft("");
  };
  const keys = ["service.name", ...(metric?.attribute_keys ?? [])];
  const title = saved?.name ?? (q.name || t("otel.new_metric_insight"));

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("insights.title"), href: `${base}/insights` },
          { label: saved?.name ?? t("insights.new"), icon: saved?.icon, kind: "insight" },
        ]}
        title={title}
        description={saved?.description ?? undefined}
        meta={
          saved && (
            <time dateTime={saved.updated_at} title={formatDateTime(saved.updated_at)}>
              {t("dash.updated_ago", { ago: formatAgo(saved.updated_at) })}
            </time>
          )
        }
        actions={
          <>
            {saved && canWrite && (
              <Button variant="outline" size="sm" onClick={() => setAdding(true)}>
                <LayoutDashboard aria-hidden />
                {t("dash.add_to")}
              </Button>
            )}
            {canWrite && saved && (
              <Menu>
                <MenuTrigger
                  render={
                    <Button
                      variant="ghost"
                      size="icon-sm"
                      aria-label={t("insights.more_actions")}
                    />
                  }
                >
                  <Ellipsis aria-hidden />
                </MenuTrigger>
                <MenuPopup align="end">
                  <MenuItem onClick={() => setDialog("save_as")}>
                    <Copy aria-hidden />
                    {t("insights.save_as")}
                  </MenuItem>
                  <MenuSeparator />
                  <MenuItem variant="destructive" onClick={() => setDialog("delete")}>
                    <Trash2 aria-hidden />
                    {t("insights.delete")}
                  </MenuItem>
                </MenuPopup>
              </Menu>
            )}
            {canWrite && (
              <Button size="sm" disabled={!q.name} onClick={() => setDialog("save")}>
                <Save aria-hidden />
                {t("common.save")}
              </Button>
            )}
          </>
        }
      />

      <div className="grid items-start gap-6 lg:grid-cols-[20rem_minmax(0,1fr)] xl:grid-cols-[22.5rem_minmax(0,1fr)]">
        <aside aria-label={t("insights.builder")} className="min-w-0 lg:sticky lg:top-0">
          <Panel className="flex flex-col">
            <Section title={t("otel.metric")}>
              <Picker
                label={t("otel.metric")}
                placeholder={t("otel.metric_pick")}
                searchPlaceholder={t("otel.metric_search")}
                options={metrics.map((m) => ({
                  value: m.name,
                  label: m.name,
                  hint: m.unit ? `${m.kind} · ${m.unit}` : m.kind,
                }))}
                value={q.name || null}
                onChange={(name) =>
                  set({ name: name ?? "", group_by: undefined, filters: undefined })
                }
                className="w-full"
              />
              {metric && (
                <p className="text-meta text-muted-foreground">
                  {[
                    metric.kind,
                    metric.temporality,
                    metric.unit && t("otel.unit", { unit: metric.unit }),
                  ]
                    .filter(Boolean)
                    .join(" · ")}
                  {" · "}
                  {t("otel.series_count", { n: formatNumber(metric.series) })}
                </p>
              )}
            </Section>
            <Section title={t("otel.aggregation")}>
              <div className="grid grid-cols-2 gap-3">
                <ChoiceField
                  label={t("otel.aggregation")}
                  value={q.aggregation ?? "avg"}
                  options={AGGREGATIONS.map((a) => ({
                    value: a,
                    label: t(`otel.agg.${a}` as MessageKey),
                  }))}
                  onChange={(aggregation) => set({ aggregation })}
                />
                <ChoiceField
                  label={t("otel.group_by")}
                  value={q.group_by ?? ""}
                  options={[
                    { value: "", label: t("otel.group_none") },
                    ...keys.map((k) => ({ value: k, label: k })),
                  ]}
                  onChange={(g) => set({ group_by: g || undefined })}
                />
                <ChoiceField
                  label={t("otel.interval")}
                  value={q.interval ?? ""}
                  options={[
                    { value: "", label: t("otel.interval_auto") },
                    ...(["minute", "hour", "day"] as const).map((i) => ({
                      value: i,
                      label: t(`otel.interval.${i}`),
                    })),
                  ]}
                  onChange={(i) => set({ interval: (i || undefined) as MetricQuery["interval"] })}
                />
                <ChoiceField
                  label={t("range.label")}
                  value={q.range ?? "24h"}
                  options={RANGES.map((r) => ({ value: r, label: t(`range.${r}`) }))}
                  onChange={(r) => set({ range: r })}
                />
              </div>
            </Section>
            <Section title={t("otel.filters")}>
              {(q.filters ?? []).length > 0 && (
                <ul className="flex flex-wrap gap-1.5">
                  {(q.filters ?? []).map((f) => (
                    <li key={`${f.key}=${f.value}`}>
                      <Button
                        size="xs"
                        variant="outline"
                        aria-label={t("filter.remove", { n: `${f.key}=${f.value}` })}
                        onClick={() => set({ filters: q.filters?.filter((x) => x !== f) })}
                        className="font-mono"
                      >
                        {f.key}={f.value}
                        <X aria-hidden />
                      </Button>
                    </li>
                  ))}
                </ul>
              )}
              <Labelled label={t("otel.attribute_filter")} hideLabel>
                <div className="flex gap-2">
                  <Input
                    size="sm"
                    value={draft}
                    list="otel-metric-keys"
                    onChange={(e) => setDraft(e.target.value)}
                    onKeyDown={(e) => {
                      if (e.key === "Enter") {
                        e.preventDefault();
                        addFilter();
                      }
                    }}
                    placeholder="key=value"
                    aria-label={t("otel.attribute_filter")}
                    className="font-mono"
                  />
                  <datalist id="otel-metric-keys">
                    {keys.map((k) => (
                      <option key={k} value={`${k}=`} />
                    ))}
                  </datalist>
                  <Button
                    size="sm"
                    variant="outline"
                    onClick={addFilter}
                    disabled={draft.indexOf("=") < 1}
                  >
                    <Plus aria-hidden />
                    {t("otel.add_attribute")}
                  </Button>
                </div>
              </Labelled>
            </Section>
          </Panel>
        </aside>

        <section
          aria-label={t("insights.result")}
          aria-busy={result.isFetching}
          className="min-w-0"
        >
          <Panel className="flex flex-col">
            <div className="flex min-h-12 flex-wrap items-center gap-x-4 gap-y-2 border-b px-4 py-2">
              <span className="text-meta text-muted-foreground">
                {run.name
                  ? `${t(`otel.agg.${run.aggregation ?? "avg"}` as MessageKey)} · ${run.name}`
                  : t("insights.result")}
              </span>
              <div className="ms-auto flex flex-wrap items-center gap-2">
                <Choice
                  size="sm"
                  label={t("insights.chart_type")}
                  value={viz.type ?? "line"}
                  options={VIZ.map(({ type, icon: Icon }) => ({
                    value: type,
                    label: t(`viz.${type}`),
                    icon: <Icon aria-hidden />,
                  }))}
                  onChange={(v) => set({ viz: { type: v } })}
                  className="w-36 min-w-0"
                />
                <Button
                  variant="ghost"
                  size="sm"
                  onClick={() => void result.refetch()}
                  disabled={!run.name || result.isFetching}
                >
                  <RefreshCw aria-hidden />
                  {t("insights.refresh")}
                </Button>
              </div>
            </div>
            <div className="flex min-w-0 flex-col gap-3 p-4">
              {!names.isPending && metrics.length === 0 ? (
                <EmptyState title={t("otel.metrics_empty")} />
              ) : !run.name ? (
                <EmptyState variant="no-results" title={t("otel.metric_pick")} />
              ) : result.isError ? (
                <QueryError error={result.error} retry={() => result.refetch()} className="" />
              ) : !result.data ? (
                <ChartSkeleton height={320} />
              ) : result.data.kind === "trends" && result.data.series.length === 0 ? (
                <EmptyState variant="no-results" title={t("otel.metric_no_data")} />
              ) : (
                <div className={result.isFetching ? "opacity-60" : undefined}>
                  <ResultView result={result.data} viz={viz} timeZone="UTC" />
                </div>
              )}
            </div>
          </Panel>
        </section>
      </div>

      <SaveDialog
        open={dialog === "save" || dialog === "save_as"}
        title={t(dialog === "save_as" || !saved ? "insights.save_new" : "insights.save_title")}
        name={
          dialog === "save_as"
            ? t("insights.copy_of", { name: saved?.name ?? "" })
            : (saved?.name ?? q.name)
        }
        description={saved?.description ?? ""}
        onClose={() => setDialog(null)}
        onSave={async ({ name, description }) => {
          if (saved && dialog === "save") {
            await update.mutateAsync({
              project_id: project.id,
              id: saved.id,
              name,
              description,
              query: stored(),
            });
            setDialog(null);
            return;
          }
          const ins = await create.mutateAsync({
            project_id: project.id,
            name,
            ...(description ? { description } : {}),
            query: stored(),
          });
          setDialog(null);
          toast.success(t("insights.saved"));
          void navigate({ to: `${base}/insights/${ins.id}` });
        }}
      />
      <ConfirmDialog
        open={dialog === "delete"}
        title={t("insights.delete_title", { name: saved?.name ?? "" })}
        body={t("insights.delete_body")}
        action={t("insights.delete")}
        onClose={() => setDialog(null)}
        onConfirm={() => saved && del.mutate({ project_id: project.id, id: saved.id })}
      />
      <AddToDashboardDialog
        insight={adding && saved ? saved : null}
        projectId={project.id}
        onClose={() => setAdding(false)}
      />
    </Page>
  );
}
