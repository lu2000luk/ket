// AI satisfaction (08 §2.5 `/satisfaction`, 04 §13.5, #81): three views in `?view=`.
// - overview: KPIs (mean score, labelled messages, coverage, regenerate rate), mean score by day, a breakdown by
//   alias / model / stage / estimator version, the predicted 1–5 rating distribution, the signal funnel and the
//   worst conversations (ai_satisfaction.summary);
// - estimator: the current model, its versions with holdout metrics and gate verdicts, AUC over time, retrain and
//   evaluate (ai_satisfaction.model_status / retrain / evaluate);
// - settings: enabled, judge sample and confidence threshold (ai_satisfaction.get_settings / update_settings).
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { Ago, aiBase, Mono, ShareBar, useBounds } from "@/components/ai-obs/parts";
import { Bars } from "@/components/charts/bars";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { fmtBucket } from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { TimeRangePicker, useUrlFilter } from "@/components/filter-bar";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { ChartSkeleton, EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { type ModelVersion, type SatGroup, type SatSummary, satTotals } from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type View = "overview" | "estimator" | "settings";
const VIEWS: View[] = ["overview", "estimator", "settings"];

export const Route = createFileRoute("/$org/$project/$env/ai/satisfaction")({
  validateSearch: (s: Record<string, unknown>): { view?: View } =>
    VIEWS.includes(s.view as View) && s.view !== "overview" ? { view: s.view as View } : {},
  component: SatisfactionPage,
});

const pct = (n: number | null | undefined) => (n == null ? "–" : `${Math.round(n * 100)}%`);
const BY = ["alias", "model", "stage", "model_version"] as const;

function SatisfactionPage() {
  const { view = "overview" } = Route.useSearch();
  const navigate = useNavigate();
  return (
    <Page>
      <PageHeader
        title={t("aio.sat_title")}
        description={t("aio.sat_body")}
        actions={view === "overview" ? <TimeRangePicker /> : undefined}
      />
      <Tabs
        value={view}
        onValueChange={(v) =>
          void navigate({ to: ".", search: v === "overview" ? {} : { view: v as View } })
        }
      >
        <TabsList aria-label={t("aio.views")}>
          <TabsTab value="overview">{t("aio.sat_overview")}</TabsTab>
          <TabsTab value="estimator">{t("aio.sat_estimator")}</TabsTab>
          <TabsTab value="settings">{t("aio.settings")}</TabsTab>
        </TabsList>
      </Tabs>
      {view === "overview" ? <Overview /> : view === "estimator" ? <Estimator /> : <Settings />}
    </Page>
  );
}

function Overview() {
  const { org, project, env } = Route.useRouteContext();
  const base = aiBase(org, project, env);
  const navigate = useNavigate();
  const b = useBounds("7d");
  const [byParam, setBy] = useUrlFilter("by");
  const by = BY.includes(byParam as (typeof BY)[number])
    ? (byParam as (typeof BY)[number])
    : "model";
  const range = { env_id: env.id, from: b.from, to: b.to };
  const total = useOpQuery<SatSummary>("ai_satisfaction.summary", { ...range, group_by: "none" });
  const prev = useOpQuery<SatSummary>("ai_satisfaction.summary", {
    env_id: env.id,
    from: b.prevFrom,
    to: b.prevTo,
    group_by: "none",
  });
  const days = useOpQuery<SatSummary>("ai_satisfaction.summary", { ...range, group_by: "day" });
  const grouped = useOpQuery<SatSummary>("ai_satisfaction.summary", { ...range, group_by: by });

  if (total.isError)
    return <QueryError error={total.error} retry={() => total.refetch()} className="" />;
  const cur = satTotals(total.data?.groups ?? []);
  const before = prev.data ? satTotals(prev.data.groups ?? []) : null;
  const dayGroups = [...(days.data?.groups ?? [])].sort((a, b2) =>
    String(a.key).localeCompare(String(b2.key)),
  );
  const xs = dayGroups.map((g) => Math.floor(new Date(String(g.key)).getTime() / 1000));
  const cols = {
    xs,
    ys: [dayGroups.map((g) => (g.mean_score == null ? null : g.mean_score * 100))],
    labels: [t("aio.mean_score")],
  };
  const fmtX = (x: number) => fmtBucket(x, "day", project.timezone);
  const empty = total.data && cur.messages === 0;

  const columns: Column<SatGroup>[] = [
    {
      id: "key",
      header: t(`aio.sat_by_${by}` as MessageKey),
      cell: (g) =>
        by === "alias" || by === "model_version" ? <Mono>{g.key ?? "—"}</Mono> : (g.key ?? "—"),
      title: (g) => g.key ?? undefined,
    },
    {
      id: "messages",
      header: t("aio.messages"),
      numeric: true,
      cell: (g) => formatNumber(g.messages ?? 0),
    },
    {
      id: "score",
      header: t("aio.mean_score"),
      numeric: true,
      cell: (g) => (
        <span className="inline-flex w-32 items-center gap-2">
          <ShareBar share={g.mean_score ?? 0} />
          <span className="w-10 text-end">{pct(g.mean_score)}</span>
        </span>
      ),
    },
    { id: "label", header: t("aio.mean_label"), numeric: true, cell: (g) => pct(g.mean_label) },
    { id: "copy", header: t("aio.copy_rate"), numeric: true, cell: (g) => pct(g.copy_rate) },
    {
      id: "regen",
      header: t("aio.regenerate_rate"),
      numeric: true,
      cell: (g) => pct(g.regenerate_rate),
    },
    {
      id: "abandon",
      header: t("aio.abandon_rate"),
      numeric: true,
      cell: (g) => pct(g.abandon_rate),
    },
    { id: "coverage", header: t("aio.coverage"), numeric: true, cell: (g) => pct(g.coverage) },
  ];

  return (
    <>
      <KpiStrip label={t("aio.sat_kpis")} className="grid-cols-2 lg:grid-cols-4">
        <KpiCard
          label={t("aio.mean_score")}
          value={cur.meanScore}
          previous={before?.meanScore}
          format={pct}
          exact={(n) => n.toFixed(3)}
          loading={total.isPending}
        />
        <KpiCard
          label={t("aio.messages_scored")}
          value={cur.messages}
          previous={before?.messages}
          loading={total.isPending}
          footer={
            <span className="text-meta text-muted-foreground tabular-nums">
              {t("aio.labelled_n", { n: formatNumber(cur.labelled) })}
            </span>
          }
        />
        <KpiCard
          label={t("aio.coverage")}
          value={cur.coverage}
          previous={before?.coverage}
          format={pct}
          exact={(n) => n.toFixed(3)}
          loading={total.isPending}
        />
        <KpiCard
          label={t("aio.regenerate_rate")}
          value={cur.regenerate}
          previous={before?.regenerate}
          format={pct}
          exact={(n) => n.toFixed(3)}
          higherIsBetter={false}
          loading={total.isPending}
        />
      </KpiStrip>
      {empty ? (
        <Panel>
          <EmptyState
            title={t("aio.sat_empty")}
            description={t("aio.sat_empty_body")}
            action={
              <Button
                size="sm"
                variant="outline"
                onClick={() => void navigate({ to: ".", search: { view: "settings" } as never })}
              >
                {t("aio.sat_open_settings")}
              </Button>
            }
          />
        </Panel>
      ) : (
        <>
          <Panel className="p-4">
            {days.isError ? (
              <QueryError error={days.error} retry={() => days.refetch()} className="" />
            ) : days.isPending ? (
              <ChartSkeleton height={220} />
            ) : (
              <ChartFrame
                label={t("aio.sat_chart")}
                title={t("aio.sat_chart")}
                description={t("aio.sat_chart_body")}
                timeZone={project.timezone}
                summary={t("aio.sat_chart_summary", { score: pct(cur.meanScore) })}
                table={() => (
                  <DataTable
                    caption={t("aio.sat_chart")}
                    columns={["", t("aio.mean_score"), t("aio.messages")]}
                    rows={dayGroups.map((g, i) => [
                      fmtX(xs[i]),
                      pct(g.mean_score),
                      g.messages ?? 0,
                    ])}
                  />
                )}
              >
                {(describedBy) => (
                  <TimeSeries
                    cols={cols}
                    mode="line"
                    height={220}
                    label={t("aio.sat_chart")}
                    describedBy={describedBy}
                    interval="day"
                    timeZone={project.timezone}
                    format={(n) => `${Math.round(n)}%`}
                    yMin={0}
                    yMax={100}
                  />
                )}
              </ChartFrame>
            )}
          </Panel>
          <div className="grid min-w-0 gap-6 lg:grid-cols-2">
            <Section title={t("aio.rating_dist")} description={t("aio.rating_dist_body")} bordered>
              <div className="p-4">
                <ChartFrame
                  label={t("aio.rating_dist")}
                  summary={cur.ratings.map((c, i) => `${i + 1}: ${c}`).join(", ")}
                  table={() => (
                    <DataTable
                      caption={t("aio.rating_dist")}
                      columns={[t("aio.rating"), t("aio.messages")]}
                      rows={cur.ratings.map((c, i) => [String(i + 1), c])}
                    />
                  )}
                >
                  {(describedBy) => (
                    <Bars
                      categories={["1", "2", "3", "4", "5"]}
                      series={[{ label: t("aio.messages"), values: cur.ratings }]}
                      height={200}
                      label={t("aio.rating_dist")}
                      describedBy={describedBy}
                    />
                  )}
                </ChartFrame>
              </div>
            </Section>
            <Section title={t("aio.funnel")} description={t("aio.funnel_body")} bordered>
              <ul className="flex flex-col gap-4 p-4">
                {(
                  [
                    [t("aio.copy_rate"), cur.copy, t("aio.copy_hint")],
                    [t("aio.regenerate_rate"), cur.regenerate, t("aio.regenerate_hint")],
                    [t("aio.abandon_rate"), cur.abandon, t("aio.abandon_hint")],
                  ] as const
                ).map(([label, v, hint]) => (
                  <li key={label} className="flex flex-col gap-1.5">
                    <span className="flex items-baseline justify-between gap-2">
                      <span className="font-medium">{label}</span>
                      <span className="text-kpi text-[1.25rem] tabular-nums">{pct(v)}</span>
                    </span>
                    <ShareBar share={v ?? 0} />
                    <span className="text-meta text-muted-foreground">{hint}</span>
                  </li>
                ))}
              </ul>
            </Section>
          </div>
          <Section
            title={t("aio.sat_breakdown")}
            actions={
              <Choice
                label={t("aio.group_by")}
                value={by}
                options={BY.map((x) => ({ value: x, label: t(`aio.sat_by_${x}` as MessageKey) }))}
                onChange={(v) => setBy(v === "model" ? undefined : v)}
              />
            }
          >
            {grouped.isError ? (
              <QueryError error={grouped.error} retry={() => grouped.refetch()} className="" />
            ) : (
              <DataGrid
                id="ai-sat-groups"
                controls={false}
                label={t("aio.sat_breakdown")}
                columns={columns}
                rows={grouped.data ? (grouped.data.groups ?? []) : undefined}
                rowKey={(g) => String(g.key)}
                loading={grouped.isPending}
              />
            )}
          </Section>
          <Section title={t("aio.worst")} description={t("aio.worst_body")} bordered>
            {total.isPending ? (
              <div className="p-4">
                <ListSkeleton rows={4} />
              </div>
            ) : (total.data?.worst_conversations ?? []).length === 0 ? (
              <EmptyState variant="no-results" title={t("aio.worst_none")} />
            ) : (
              <ul className="divide-y">
                {(total.data?.worst_conversations ?? []).map((w) => (
                  <li key={w.conversation_id}>
                    <Link
                      to={
                        `${base}/conversations/${encodeURIComponent(w.conversation_id ?? "")}` as "/"
                      }
                      className="flex min-w-0 items-center gap-3 px-4 py-2.5 outline-none hover:bg-muted focus-visible:bg-muted"
                    >
                      <Mono className="flex-1">{w.conversation_id}</Mono>
                      <span className="text-meta text-muted-foreground tabular-nums">
                        {t("aio.n_messages", { n: w.messages ?? 0 })}
                      </span>
                      <StatusBadge
                        tone={(w.mean_score ?? 0) < 0.4 ? "error" : "warning"}
                        label={pct(w.mean_score)}
                      />
                    </Link>
                  </li>
                ))}
              </ul>
            )}
          </Section>
        </>
      )}
    </>
  );
}

const METRIC_KEYS = ["auc", "ece", "brier", "spearman", "coverage", "n"] as const;
const metric = (m: Record<string, unknown> | undefined, k: string) => {
  const v = m?.[k];
  if (typeof v !== "number") return "–";
  return k === "n" ? formatNumber(v) : v.toFixed(3);
};

function Estimator() {
  const { project } = Route.useRouteContext();
  const q = useOpQuery<{ current_version?: string; versions?: ModelVersion[] }>(
    "ai_satisfaction.model_status",
    { project_id: project.id },
  );
  const retrain = useOpMutation<{ status?: string; reason?: string | null }>(
    "ai_satisfaction.retrain",
    {
      onSuccess: (r) =>
        toast.success(
          t(`aio.retrain_${r.status ?? "not_promoted"}` as MessageKey),
          r.reason ?? undefined,
        ),
      onError: (e) => toast.error(e),
    },
  );
  const evaluate = useOpMutation("ai_satisfaction.evaluate", {
    onSuccess: () => toast.success(t("aio.evaluated")),
    onError: (e) => toast.error(e),
  });
  const canWrite = can(project, "ai:write");
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const versions = q.data?.versions;
  const current = versions?.find((v) => v.id === q.data?.current_version);
  const history = [...(current?.history ?? [])]
    .filter((h) => typeof h.at === "string")
    .sort((a, b) => String(a.at).localeCompare(String(b.at)));
  const hxs = history.map((h) => Math.floor(new Date(String(h.at)).getTime() / 1000));

  const columns: Column<ModelVersion>[] = [
    {
      id: "id",
      header: t("aio.version"),
      cell: (v) => (
        <span className="flex min-w-0 items-center gap-2">
          <Mono className="shrink-0">{v.id}</Mono>
          {v.id === q.data?.current_version && (
            <StatusBadge tone="brand" label={t("aio.current")} />
          )}
        </span>
      ),
    },
    { id: "kind", header: t("aio.kind"), cell: (v) => v.kind ?? "—" },
    {
      id: "gate",
      header: t("aio.gate"),
      cell: (v) =>
        v.promoted ? (
          <StatusBadge status="promoted" />
        ) : (
          <StatusBadge tone="warning" label={v.gate?.replace(/_/g, " ") ?? t("aio.not_promoted")} />
        ),
    },
    ...METRIC_KEYS.map(
      (k): Column<ModelVersion> => ({
        id: k,
        header: t(`aio.m_${k}` as MessageKey),
        numeric: true,
        cell: (v) => metric(v.metrics ?? undefined, k),
        // the secondary metrics start hidden (column menu), so the table fits narrow screens
        defaultHidden: k === "brier" || k === "spearman",
      }),
    ),
    {
      id: "at",
      header: t("aio.trained"),
      cell: (v) => <Ago iso={v.inserted_at} className="text-muted-foreground" />,
    },
  ];

  return (
    <>
      <Section
        title={t("aio.estimator_current")}
        description={t("aio.estimator_body")}
        actions={
          canWrite && (
            <>
              <Button
                size="sm"
                variant="outline"
                loading={evaluate.isPending}
                onClick={() => evaluate.mutate({ project_id: project.id })}
              >
                {t("aio.evaluate")}
              </Button>
              <Button
                size="sm"
                loading={retrain.isPending}
                onClick={() => retrain.mutate({ project_id: project.id })}
              >
                {t("aio.retrain")}
              </Button>
            </>
          )
        }
      >
        <KpiStrip label={t("aio.estimator_current")} className="grid-cols-2 lg:grid-cols-4">
          {(["auc", "ece", "coverage", "n"] as const).map((k) => (
            <KpiCard
              key={k}
              label={t(`aio.m_${k}` as MessageKey)}
              value={
                typeof current?.metrics?.[k] === "number" ? (current.metrics[k] as number) : null
              }
              // the delta compares with the version it replaced (the gate's compared_metrics)
              previous={
                typeof current?.compared_metrics?.[k] === "number"
                  ? (current.compared_metrics[k] as number)
                  : undefined
              }
              compare={typeof current?.compared_metrics?.[k] === "number"}
              format={(n) => (k === "n" ? formatNumber(n) : n.toFixed(3))}
              exact={(n) => String(n)}
              higherIsBetter={k !== "ece"}
              loading={q.isPending}
              footer={
                <span className="text-meta text-muted-foreground">
                  {t(`aio.m_${k}_hint` as MessageKey)}
                </span>
              }
            />
          ))}
        </KpiStrip>
      </Section>
      {history.length > 1 && (
        <Panel className="p-4">
          <ChartFrame
            label={t("aio.auc_over_time")}
            title={t("aio.auc_over_time")}
            description={t("aio.auc_over_time_body")}
            summary={t("aio.auc_summary", { n: history.length })}
            table={() => (
              <DataTable
                caption={t("aio.auc_over_time")}
                columns={["", "AUC", t("aio.coverage")]}
                rows={history.map((h, i) => [
                  fmtBucket(hxs[i], "day", project.timezone),
                  metric(h, "auc"),
                  metric(h, "coverage"),
                ])}
              />
            )}
          >
            {(describedBy) => (
              <TimeSeries
                cols={{
                  xs: hxs,
                  ys: [
                    history.map((h) => (typeof h.auc === "number" ? h.auc : null)),
                    history.map((h) => (typeof h.coverage === "number" ? h.coverage : null)),
                  ],
                  labels: ["AUC", t("aio.coverage")],
                }}
                height={200}
                label={t("aio.auc_over_time")}
                describedBy={describedBy}
                interval="day"
                timeZone={project.timezone}
                format={(n) => n.toFixed(2)}
              />
            )}
          </ChartFrame>
        </Panel>
      )}
      <Section title={t("aio.versions")} description={t("aio.versions_body")}>
        <DataGrid
          id="ai-sat-versions"
          label={t("aio.versions")}
          columns={columns}
          rows={versions}
          rowKey={(v) => v.id ?? ""}
          loading={q.isPending}
          empty={<EmptyState variant="no-results" title={t("aio.versions_empty")} />}
        />
      </Section>
    </>
  );
}

interface SatSettings {
  enabled?: boolean;
  judge_sample?: number;
  confidence_threshold?: number;
}

function Settings() {
  const { env, project } = Route.useRouteContext();
  const q = useOpQuery<SatSettings>("ai_satisfaction.get_settings", { env_id: env.id });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  if (!q.data) return <ListSkeleton rows={3} />;
  return (
    <SettingsForm
      key={JSON.stringify(q.data)}
      s={q.data}
      envId={env.id}
      canAdmin={can(project, "ai:admin")}
    />
  );
}

function SettingsForm({
  s,
  envId,
  canAdmin,
}: {
  s: SatSettings;
  envId: string;
  canAdmin: boolean;
}) {
  const [enabled, setEnabled] = useState(!!s.enabled);
  const [judge, setJudge] = useState(String((s.judge_sample ?? 0) * 100));
  const [threshold, setThreshold] = useState(String(s.confidence_threshold ?? 0.5));
  const save = useOpMutation("ai_satisfaction.update_settings", {
    onSuccess: () => toast.success(t("aio.saved")),
    onError: (e) => toast.error(e),
  });
  const j = Number(judge);
  const th = Number(threshold);
  const judgeBad = Number.isNaN(j) || j < 0 || j > 100;
  const thBad = Number.isNaN(th) || th < 0 || th > 1;
  const dirty =
    enabled !== !!s.enabled ||
    j / 100 !== (s.judge_sample ?? 0) ||
    th !== (s.confidence_threshold ?? 0.5);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate({ env_id: envId, enabled, judge_sample: j / 100, confidence_threshold: th });
  };
  return (
    <form onSubmit={submit} className="flex max-w-[640px] flex-col gap-6">
      <Section title={t("aio.sat_settings")} description={t("aio.sat_settings_body")} bordered>
        <div className="flex flex-col gap-5 p-4">
          <Label className="flex font-normal items-start justify-between gap-4">
            <span className="flex flex-col gap-0.5">
              <span className="font-medium">{t("aio.sat_enabled")}</span>
              <span className="text-meta text-muted-foreground">{t("aio.sat_enabled_hint")}</span>
            </span>
            <Switch checked={enabled} disabled={!canAdmin} onCheckedChange={setEnabled} />
          </Label>
          <Field>
            <FieldLabel>{t("aio.judge_sample")}</FieldLabel>
            <Input
              className="w-32"
              inputMode="decimal"
              value={judge}
              disabled={!canAdmin}
              aria-invalid={judgeBad || undefined}
              onChange={(e) => setJudge(e.target.value)}
            />
            <FieldDescription className={judgeBad ? "text-destructive-foreground" : undefined}>
              {judgeBad ? t("aio.judge_sample_bad") : t("aio.judge_sample_hint")}
            </FieldDescription>
          </Field>
          <Field>
            <FieldLabel>{t("aio.confidence_threshold")}</FieldLabel>
            <Input
              className="w-32"
              inputMode="decimal"
              value={threshold}
              disabled={!canAdmin}
              aria-invalid={thBad || undefined}
              onChange={(e) => setThreshold(e.target.value)}
            />
            <FieldDescription className={thBad ? "text-destructive-foreground" : undefined}>
              {thBad ? t("aio.threshold_bad") : t("aio.threshold_hint")}
            </FieldDescription>
          </Field>
        </div>
      </Section>
      {canAdmin ? (
        <div className="flex items-center gap-3">
          <Button type="submit" disabled={!dirty || judgeBad || thBad} loading={save.isPending}>
            {t("aio.save")}
          </Button>
          {dirty && <span className="text-meta text-muted-foreground">{t("aio.unsaved")}</span>}
        </div>
      ) : (
        <p className="text-meta text-muted-foreground">{t("aio.needs_admin")}</p>
      )}
    </form>
  );
}
