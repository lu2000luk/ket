// The insight builder (08 §2.5 `/insights/new`, `/insights/$insightId`): kind tabs, series and options on the left,
// the result on the right. Edits re-run the query after a short pause; a long query shows its progress and can be
// cancelled; the toolbar has refresh (skip the cache), cache info, chart type, save / save as, save as cohort.

import { useNavigate } from "@tanstack/react-router";
import { CircleAlert, Play, RefreshCw, Save, Trash2, X } from "lucide-react";
import { useEffect, useMemo, useRef, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { fmtCompact, fmtDuration, fmtRatio } from "@/components/charts/format";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Progress } from "@/components/ui/progress";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { ApiError, useOpMutation } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { autoInterval, KINDS, normalize, problems, switchKind } from "@/lib/insights/ast";
import type { CorrelationRow, InsightKind, InsightQuery, SavedInsight } from "@/lib/insights/types";
import { useInsightQuery } from "@/lib/insights/use-insight-query";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { CacheInfo, CacheMenu } from "./cache";
import { CohortDialog, ConfirmDialog, SaveDialog } from "./dialogs";
import { ChoiceField } from "./fields";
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
import { useVocab } from "./vocab";

const VIZ: NonNullable<Viz["type"]>[] = ["line", "area", "bar", "stacked", "number", "table"];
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
  const [q, setQ] = useState<InsightQuery>(initial);
  const [viz, setViz] = useState<Viz>(initialViz ?? {});
  const [run, setRun] = useState<InsightQuery>(initial);
  const [dialog, setDialog] = useState<"save" | "save_as" | "delete" | null>(null);
  const [cohort, setCohort] = useState<CohortChoice[] | null>(null);
  const main = useRef<HTMLDivElement>(null);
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
    if (run.interval || run.kind === "paths" || run.kind === "funnel_correlation") return run;
    return { ...run, interval: autoInterval(run.date_range, main.current?.clientWidth || 800) };
  }, [run]);
  const result = useInsightQuery(env.id, sent, { enabled: issues.length === 0 });

  const set = (patch: Partial<InsightQuery>) => setQ((cur) => ({ ...cur, ...patch }));
  const query = () => ({ ...normalize(q), ...(viz.type ? { viz } : {}) });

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
      default:
        return null;
    }
  };

  const showSeries = q.kind !== "paths" || !!q.paths?.funnel_step;
  const meta = result.data?.meta;
  const progress = result.progress;

  return (
    <div className="flex flex-col gap-4 p-6">
      <header className="flex flex-wrap items-center justify-between gap-3">
        <div className="min-w-0">
          <h1 className="truncate text-title">{saved?.name ?? t("insights.new")}</h1>
          {saved?.description && (
            <p className="text-muted-foreground text-sm">{saved.description}</p>
          )}
        </div>
        <div className="flex flex-wrap items-center gap-2">
          {saved && <OpenInScratchpad kind="insight" id={saved.id} />}
          <CacheMenu envId={env.id} canClear={canWrite} />
          <Button
            variant="outline"
            size="sm"
            onClick={result.refresh}
            disabled={issues.length > 0 || result.isFetching}
          >
            <RefreshCw aria-hidden />
            {t("insights.refresh")}
          </Button>
          {canWrite && (
            <>
              {saved && (
                <Button variant="outline" size="sm" onClick={() => setDialog("save_as")}>
                  {t("insights.save_as")}
                </Button>
              )}
              <Button size="sm" onClick={() => setDialog("save")}>
                <Save aria-hidden />
                {t("common.save")}
              </Button>
              {saved && (
                <Button
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("insights.delete")}
                  onClick={() => setDialog("delete")}
                >
                  <Trash2 aria-hidden />
                </Button>
              )}
            </>
          )}
        </div>
      </header>
      {saved && <AgentChangeLine type="insights" id={saved.id} />}

      <Tabs value={q.kind} onValueChange={(k) => setQ((cur) => switchKind(cur, k as InsightKind))}>
        <TabsList aria-label={t("insights.kind")}>
          {KINDS.map((k) => (
            <TabsTab key={k} value={k}>
              {t(`kind.${k}` as MessageKey)}
            </TabsTab>
          ))}
        </TabsList>
      </Tabs>

      <div className="grid gap-6 lg:grid-cols-[minmax(22rem,28rem)_minmax(0,1fr)]">
        <aside className="flex flex-col gap-5" aria-label={t("insights.builder")}>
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
          <CommonOptions q={q} set={set} vocab={vocab} />
        </aside>

        <main
          ref={main}
          className="flex min-w-0 flex-col gap-3"
          aria-label={t("insights.result")}
          aria-busy={result.isFetching}
        >
          <div className="flex flex-wrap items-center justify-between gap-2">
            {meta ? <CacheInfo meta={meta} /> : <span />}
            {q.kind === "trends" && (
              <ChoiceField
                label={t("insights.chart_type")}
                value={viz.type ?? "line"}
                options={VIZ.map((v) => ({ value: v, label: t(`viz.${v}` as MessageKey) }))}
                onChange={(type) => setViz({ ...viz, type })}
                className="w-32"
              />
            )}
          </div>

          {issues.length > 0 && (
            <Alert variant="info">
              <CircleAlert aria-hidden />
              <AlertTitle>{t("insights.incomplete")}</AlertTitle>
              <AlertDescription>
                <ul className="list-disc ps-4">
                  {issues.map((p) => (
                    <li key={p}>{t(p as MessageKey)}</li>
                  ))}
                </ul>
              </AlertDescription>
            </Alert>
          )}

          {progress && (
            <div className="flex items-center gap-3 rounded-lg border p-3" role="status">
              <Progress
                className="flex-1"
                value={progress.fraction != null ? Math.round(progress.fraction * 100) : null}
                aria-label={t("insights.progress")}
              />
              <span className="text-muted-foreground text-xs tabular-nums">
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
            <Alert variant="warning">
              <AlertTitle>{t("insights.cancelled")}</AlertTitle>
              <AlertDescription>
                <Button
                  size="sm"
                  variant="outline"
                  className="mt-2"
                  onClick={() => void result.refetch()}
                >
                  <Play aria-hidden />
                  {t("insights.run_again")}
                </Button>
              </AlertDescription>
            </Alert>
          )}

          {result.isError && (
            <QueryProblem error={result.error} retry={() => void result.refetch()} />
          )}

          {issues.length === 0 && result.isPending && !progress && !result.cancelled && (
            <div role="status" aria-label={t("state.loading")}>
              <Skeleton className="h-72 w-full" />
            </div>
          )}

          {result.data && (
            <div className={result.isFetching ? "opacity-60 transition-opacity" : undefined}>
              <ResultView
                result={result.data}
                viz={viz}
                timeZone={(result.data as { timezone?: string }).timezone ?? project.timezone}
                onCohort={can(project, "cohorts:write") ? setCohort : undefined}
                onExclude={q.kind === "funnel_correlation" ? onExclude : undefined}
              />
            </div>
          )}
        </main>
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
    </div>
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
