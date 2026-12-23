// The insight builder (08 §2.5 `/insights/new`, `/insights/$insightId`): a settings panel on the left (kind, series
// or steps, the kind's options, range, breakdown, filters) and the result panel on the right (cache facts, chart
// type, cache stats, refresh). Edits re-run the query after a short pause; a long query shows its progress and can
// be cancelled. The header has Save (the one primary action), Add to dashboard, Save as new and Delete.

import { useNavigate } from "@tanstack/react-router";
import {
  AreaChart,
  ChartBar,
  ChartColumn,
  ChartColumnStacked,
  ChartLine,
  ChartPie,
  ChevronDown,
  CircleAlert,
  CircleDashed,
  Copy,
  Donut,
  Gauge,
  Hash,
  LayoutDashboard,
  LayoutGrid,
  type LucideIcon,
  MessageSquarePlus,
  Play,
  RefreshCw,
  Save,
  Share2,
  Table2,
  Trash2,
  X,
} from "lucide-react";
import { useEffect, useMemo, useRef, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { useAnnotationsHere } from "@/components/annotations/context";
import { AnnotationsToggle } from "@/components/annotations/toggle";
import { fmtCompact, fmtDuration, fmtRatio } from "@/components/charts/format";
import { AddToDashboardDialog } from "@/components/dashboards/add-to-dashboard";
import { Choice } from "@/components/data/parts";
import { ExportMenu } from "@/components/exports/export-menu";
import { EntityIconButton } from "@/components/icons/icon-picker";
import { Page, PageHeader, Panel } from "@/components/page";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { ShareDialog } from "@/components/shares/share-dialog";
import { ChartSkeleton, EmptyState } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Menu, MenuPopup, MenuRadioGroup, MenuRadioItem, MenuTrigger } from "@/components/ui/menu";
import { Progress } from "@/components/ui/progress";
import { TIMED_INSIGHTS } from "@/lib/annotations";
import { ApiError, useOpMutation } from "@/lib/api";
import { type ExportTarget, withoutEnv } from "@/lib/exports";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import {
  autoInterval,
  KINDS,
  normalize,
  problems,
  switchKind,
  takesInterval,
} from "@/lib/insights/ast";
import type { CorrelationRow, InsightKind, InsightQuery, SavedInsight } from "@/lib/insights/types";
import { insightQueryKey, useInsightQuery } from "@/lib/insights/use-insight-query";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { CacheInfo, CacheMenu } from "./cache";
import { CohortDialog, ConfirmDialog, SaveDialog } from "./dialogs";
import { kindIcon, kindLabel } from "./kinds";
import {
  CommonOptions,
  CorrelationOptionsPanel,
  FunnelOptionsPanel,
  PathsOptionsPanel,
  RetentionOptionsPanel,
  Section,
  TrendsOptions,
} from "./options";
import { type CohortChoice, ResultView, type Viz } from "./result-view";
import { SeriesEditor } from "./series";
import { isShareViz, SHARE_VIZ, ShareVizOptions } from "./share-viz";
import { TimeHeatmapOptionsPanel } from "./time-heatmap-options";
import { useImportSources, useVocab } from "./vocab";

const VIZ: NonNullable<Viz["type"]>[] = [
  "line",
  "area",
  "bar",
  "stacked",
  "number",
  "table",
  ...SHARE_VIZ,
];
const VIZ_ICON: Record<NonNullable<Viz["type"]>, LucideIcon> = {
  line: ChartLine,
  area: AreaChart,
  bar: ChartColumn,
  stacked: ChartColumnStacked,
  number: Hash,
  table: Table2,
  pie: ChartPie,
  donut: Donut,
  treemap: LayoutGrid,
  gauge: Gauge,
  bar_list: ChartBar,
};
const DEBOUNCE_MS = 300;

export function InsightEditor({
  org,
  project,
  env,
  initial,
  initialViz,
  saved,
  onQueryChange,
}: {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  initial: InsightQuery;
  initialViz?: Viz;
  saved?: SavedInsight;
  /** the builder state changed (the new-insight page mirrors it into `?q=`) */
  onQueryChange?: (q: InsightQuery) => void;
}) {
  const navigate = useNavigate();
  const vocab = useVocab(project, env);
  const sources = useImportSources(org, project, env);
  const [q, setQ] = useState<InsightQuery>(initial);
  const [viz, setViz] = useState<Viz>(initialViz ?? {});
  const [run, setRun] = useState<InsightQuery>(initial);
  const [dialog, setDialog] = useState<"save" | "save_as" | "delete" | null>(null);
  const [cohort, setCohort] = useState<CohortChoice[] | null>(null);
  const [adding, setAdding] = useState(false);
  const [sharing, setSharing] = useState(false);
  const main = useRef<HTMLElement>(null);
  const chart = useRef<HTMLDivElement>(null);
  const canWrite = can(project, "insights:write");
  const base = `/${org.slug}/${project.slug}/${env.slug}`;

  // edits run after a pause; the URL mirror follows at the same pace
  useEffect(() => {
    const h = setTimeout(() => {
      setRun(q);
      onQueryChange?.(q);
    }, DEBOUNCE_MS);
    return () => clearTimeout(h);
  }, [q, onQueryChange]);

  const issues = useMemo(() => problems(run), [run]);
  // "auto" interval: the bucket that fits the chart width (08 §2.2 rule 1)
  const sent = useMemo<InsightQuery>(() => {
    if (run.interval || !takesInterval(run.kind)) return run;
    return { ...run, interval: autoInterval(run.date_range, main.current?.clientWidth || 800) };
  }, [run]);
  const result = useInsightQuery(env.id, sent, { enabled: issues.length === 0 });

  // Export takes the query as it ran (unsaved edits included), under the saved name
  const exportTarget: ExportTarget | null =
    issues.length === 0
      ? {
          envId: env.id,
          source: { ast: withoutEnv(insightQueryKey(env.id, sent)[1]) },
          title: saved?.name ?? kindLabel(q.kind),
          ...(viz.type ? { viz } : {}),
          chart: () => chart.current,
        }
      : null;

  const set = (patch: Partial<InsightQuery>) => setQ((cur) => ({ ...cur, ...patch }));
  const query = () => ({ ...normalize(q), ...(viz.type ? { viz } : {}) });

  const create = useOpMutation<SavedInsight>("insights.create");
  const update = useOpMutation<SavedInsight>("insights.update", {
    onSuccess: () => toast.success(t("insights.saved")),
  });
  const setIcon = useOpMutation<SavedInsight>("insights.update");
  const del = useOpMutation("insights.delete", {
    onSuccess: () => {
      toast.success(t("insights.deleted"));
      void navigate({ to: `${base}/insights` });
    },
    onError: (e) => toast.error(e),
  });
  const toCohort = useOpMutation("cohorts.create_from_insight", {
    onSuccess: () => {
      setCohort(null);
      toast.success(t("cohort.created"));
    },
  });

  const onExclude = (row: CorrelationRow) => {
    const c = q.correlation ?? {};
    set({
      correlation: row.event
        ? { ...c, exclude_events: [...(c.exclude_events ?? []), row.event] }
        : {
            ...c,
            exclude: [
              ...(c.exclude ?? []),
              {
                scope: row.scope as "event" | "user",
                prop: row.prop ?? "",
                value: row.value ?? null,
              },
            ],
          },
    });
  };

  const kindPanel = () => {
    switch (q.kind) {
      case "trends":
        return <TrendsOptions q={q} set={set} />;
      case "funnel":
        return <FunnelOptionsPanel q={q} set={set} vocab={vocab} />;
      case "funnel_correlation":
        return (
          <>
            <FunnelOptionsPanel q={q} set={set} vocab={vocab} />
            <CorrelationOptionsPanel q={q} set={set} vocab={vocab} />
          </>
        );
      case "retention":
        return <RetentionOptionsPanel q={q} set={set} />;
      case "paths":
        return <PathsOptionsPanel q={q} set={set} vocab={vocab} />;
      case "time_heatmap":
        return <TimeHeatmapOptionsPanel q={q} set={set} vocab={vocab} />;
      default:
        return null;
    }
  };

  const annotations = useAnnotationsHere();
  // kinds with a time axis: annotations show on their charts
  const timed = TIMED_INSIGHTS.includes(q.kind);
  const annotate = timed &&
    annotations?.canWrite && {
      id: "annotate",
      label: t("ann.add_ellipsis"),
      icon: <MessageSquarePlus aria-hidden />,
      onSelect: () => annotations.write(),
    };
  const showSeries = q.kind !== "paths" || !!q.paths?.funnel_step;
  const meta = result.data?.meta;
  const progress = result.progress;
  const KindIcon = kindIcon(q.kind);

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("insights.title"), href: `${base}/insights` },
          { label: saved?.name ?? t("insights.new"), icon: saved?.icon, kind: "insight" },
        ]}
        icon={
          saved && (
            <EntityIconButton
              icon={saved.icon}
              kind="insight"
              disabled={!canWrite}
              onChange={(icon) =>
                setIcon.mutateAsync({ project_id: project.id, id: saved.id, icon })
              }
            />
          )
        }
        title={saved?.name ?? t("insights.new")}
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
            {saved && <OpenInScratchpad kind="insight" id={saved.id} />}
            <ExportMenu target={exportTarget} />
            {saved && canWrite && (
              <Button variant="outline" size="sm" onClick={() => setAdding(true)}>
                <LayoutDashboard aria-hidden />
                {t("dash.add_to")}
              </Button>
            )}
            {canWrite && (
              <Button size="sm" onClick={() => setDialog("save")}>
                <Save aria-hidden />
                {t("common.save")}
              </Button>
            )}
          </>
        }
        overflow={
          canWrite && saved
            ? [
                annotate,
                {
                  id: "save-as",
                  label: t("insights.save_as"),
                  icon: <Copy aria-hidden />,
                  onSelect: () => setDialog("save_as"),
                },
                can(project, "dashboards:share") && {
                  id: "share",
                  label: t("share.share_ellipsis"),
                  icon: <Share2 aria-hidden />,
                  onSelect: () => setSharing(true),
                },
                {
                  id: "delete",
                  label: t("insights.delete"),
                  icon: <Trash2 aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setDialog("delete"),
                },
              ]
            : []
        }
      />
      {saved && <AgentChangeLine type="insights" id={saved.id} />}

      <div className="grid items-start gap-6 lg:grid-cols-[minmax(20rem,24rem)_minmax(0,1fr)]">
        <aside aria-label={t("insights.builder")} className="min-w-0 lg:sticky lg:top-0">
          <Panel className="flex flex-col">
            <div className="flex flex-col gap-1 border-b p-4">
              <span className="text-meta text-muted-foreground">{t("insights.kind")}</span>
              <Menu>
                <MenuTrigger
                  render={<Button variant="outline" className="w-full justify-start" />}
                  aria-label={t("insights.kind_pick", { kind: kindLabel(q.kind) })}
                >
                  <KindIcon aria-hidden />
                  {kindLabel(q.kind)}
                  <ChevronDown aria-hidden className="ms-auto opacity-70" />
                </MenuTrigger>
                <MenuPopup align="start" className="min-w-(--anchor-width)">
                  <MenuRadioGroup
                    value={q.kind}
                    onValueChange={(k: string) => setQ((cur) => switchKind(cur, k as InsightKind))}
                  >
                    {KINDS.map((k) => {
                      const Icon = kindIcon(k);
                      return (
                        <MenuRadioItem key={k} value={k}>
                          <Icon aria-hidden className="size-4 text-muted-foreground" />
                          {kindLabel(k)}
                        </MenuRadioItem>
                      );
                    })}
                  </MenuRadioGroup>
                </MenuPopup>
              </Menu>
            </div>
            {showSeries && (
              <Section
                title={t(
                  q.kind === "funnel" || q.kind === "funnel_correlation" || q.kind === "paths"
                    ? "insights.section.steps"
                    : "insights.section.series",
                )}
              >
                <SeriesEditor
                  kind={q.kind}
                  series={q.series ?? []}
                  vocab={vocab}
                  onChange={(series) => set({ series })}
                />
              </Section>
            )}
            {kindPanel()}
            <CommonOptions q={q} set={set} vocab={vocab} sources={sources} />
          </Panel>
        </aside>

        <section
          ref={main}
          aria-label={t("insights.result")}
          aria-busy={result.isFetching}
          className="min-w-0"
        >
          <Panel className="flex flex-col">
            <div className="flex min-h-12 flex-wrap items-center gap-x-4 gap-y-2 border-b px-4 py-2">
              {meta ? (
                <CacheInfo meta={meta} />
              ) : (
                <span className="text-meta text-muted-foreground">{t("insights.result")}</span>
              )}
              <div className="ms-auto flex flex-wrap items-center gap-2">
                {q.kind === "trends" && (
                  <Choice
                    size="sm"
                    label={t("insights.chart_type")}
                    value={viz.type ?? "line"}
                    options={VIZ.map((v) => {
                      const Icon = VIZ_ICON[v];
                      return { value: v, label: t(`viz.${v}`), icon: <Icon aria-hidden /> };
                    })}
                    onChange={(v) => setViz({ ...viz, type: v as Viz["type"] })}
                    className="w-36 min-w-0"
                  />
                )}
                {q.kind === "trends" && isShareViz(viz.type) && (
                  <ShareVizOptions viz={viz} onChange={setViz} />
                )}
                {timed && <AnnotationsToggle size="icon-sm" />}
                <CacheMenu envId={env.id} canClear={canWrite} />
                <Button
                  variant="ghost"
                  size="sm"
                  onClick={result.refresh}
                  disabled={issues.length > 0 || result.isFetching}
                >
                  <RefreshCw aria-hidden />
                  {t("insights.refresh")}
                </Button>
              </div>
            </div>

            <div className="flex min-w-0 flex-col gap-3 p-4">
              {issues.length > 0 && (
                <div
                  className="flex flex-col items-center gap-2 rounded-lg border border-dashed px-6 py-12 text-center"
                  role="status"
                >
                  <CircleDashed aria-hidden className="size-5 text-muted-foreground" />
                  <p className="text-section">{t("insights.incomplete")}</p>
                  <ul className="flex flex-col gap-1 text-body text-muted-foreground">
                    {issues.map((p) => (
                      <li key={p}>{t(p as MessageKey)}</li>
                    ))}
                  </ul>
                </div>
              )}

              {progress && (
                <div className="flex items-center gap-3 rounded-lg border p-3" role="status">
                  <Progress
                    className="flex-1"
                    value={progress.fraction != null ? Math.round(progress.fraction * 100) : null}
                    aria-label={t("insights.progress")}
                  />
                  <span className="text-meta text-muted-foreground tabular-nums">
                    {t("insights.progress_text", {
                      rows: fmtCompact(progress.read_rows ?? 0),
                      pct: fmtRatio(progress.fraction ?? null),
                      elapsed: fmtDuration((progress.elapsed_ms ?? 0) / 1000),
                    })}
                  </span>
                  <Button variant="outline" size="sm" onClick={result.cancel}>
                    <X aria-hidden />
                    {t("insights.cancel")}
                  </Button>
                </div>
              )}

              {result.cancelled && !result.data && (
                <EmptyState
                  title={t("insights.cancelled")}
                  action={
                    <Button size="sm" variant="outline" onClick={() => void result.refetch()}>
                      <Play aria-hidden />
                      {t("insights.run_again")}
                    </Button>
                  }
                />
              )}

              {result.isError && (
                <QueryProblem error={result.error} retry={() => void result.refetch()} />
              )}

              {issues.length === 0 && result.isPending && !progress && !result.cancelled && (
                <ChartSkeleton height={320} />
              )}

              {result.data && (
                <div ref={chart} className={result.isFetching ? "opacity-60" : undefined}>
                  <ResultView
                    result={result.data}
                    viz={viz}
                    timeZone={(result.data as { timezone?: string }).timezone ?? project.timezone}
                    onCohort={can(project, "cohorts:write") ? setCohort : undefined}
                    onExclude={q.kind === "funnel_correlation" ? onExclude : undefined}
                    math={q.series?.[0]?.math}
                  />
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
            : (saved?.name ?? "")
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
              query: query(),
            });
            setDialog(null);
            return;
          }
          const ins = await create.mutateAsync({
            project_id: project.id,
            name,
            ...(description ? { description } : {}),
            query: query(),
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
      <CohortDialog
        choices={cohort}
        onClose={() => setCohort(null)}
        onCreate={({ name, select }) =>
          toCohort.mutateAsync({ env_id: env.id, name, query: normalize(sent), select })
        }
      />
      <AddToDashboardDialog
        insight={adding && saved ? saved : null}
        projectId={project.id}
        onClose={() => setAdding(false)}
      />
      {saved && (
        <ShareDialog
          open={sharing}
          onClose={() => setSharing(false)}
          orgId={org.id}
          envId={env.id}
          envName={env.name}
          target={{ type: "insight", id: saved.id, name: saved.name }}
        />
      )}
    </Page>
  );
}

/** A failed run: validation errors listed (`details.errors`), 403 as no access, else the message with a retry. */
function QueryProblem({ error, retry }: { error: unknown; retry: () => void }) {
  const errors =
    error instanceof ApiError && Array.isArray(error.details.errors)
      ? (error.details.errors as { path?: string; message?: string }[])
      : [];
  return (
    <Alert variant="error">
      <CircleAlert aria-hidden />
      <AlertTitle>
        {error instanceof ApiError && error.status === 403
          ? t("state.no_access")
          : t("insights.failed")}
      </AlertTitle>
      <AlertDescription>
        <p>{errorMessage(error)}</p>
        {errors.length > 0 && (
          <ul className="list-disc ps-4 font-mono text-xs">
            {errors.map((e, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: server errors have no id
              <li key={i}>
                {e.path ? `${e.path}: ` : ""}
                {e.message}
              </li>
            ))}
          </ul>
        )}
        <Button size="sm" variant="outline" className="mt-2" onClick={retry}>
          {t("state.retry")}
        </Button>
      </AlertDescription>
    </Alert>
  );
}
