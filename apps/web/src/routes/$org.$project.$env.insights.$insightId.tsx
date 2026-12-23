// `/insights/$insightId` (08 §2.5): a saved insight in the builder (edit, save, save as, add to a dashboard,
// delete); `otel_metric` insights in the metric builder, `ad_spend` ones in the spend builder. SQL insights (`kind: "sql"`) live in the SQL editor: they redirect to `/sql?insight=<id>`.
import { createFileRoute, redirect } from "@tanstack/react-router";
import { SpendInsightEditor, type SpendQuery } from "@/components/ad-spend/spend-insight-editor";
import { AnnotationScope } from "@/components/annotations/context";
import { InsightEditor } from "@/components/insights/editor";
import type { Viz } from "@/components/insights/result-view";
import { MetricInsightEditor } from "@/components/otel/metric-editor";
import { PageSkeleton, QueryError } from "@/components/states";
import { opQuery, useOpQuery } from "@/lib/api";
import type { InsightQuery, SavedInsight } from "@/lib/insights/types";
import type { MetricQuery } from "@/lib/otel";

export const Route = createFileRoute("/$org/$project/$env/insights/$insightId")({
  // `from` and `to` (dates) open it on that range: where an annotation of it is
  validateSearch: (
    s: Record<string, unknown>,
  ): { annotations?: string; from?: string; to?: string } => ({
    ...(typeof s.annotations === "string" ? { annotations: s.annotations } : {}),
    ...(isDay(s.from) && isDay(s.to) ? { from: s.from, to: s.to } : {}),
  }),
  loader: async ({ context, params }) => {
    const ins = await context.queryClient.ensureQueryData(
      opQuery<SavedInsight>(context.api, "insights.get", {
        project_id: context.project.id,
        id: params.insightId,
      }),
    );
    if (ins.query.kind === "sql")
      throw redirect({
        to: "/$org/$project/$env/sql",
        params: { org: params.org, project: params.project, env: params.env },
        search: { insight: ins.id } as never,
        replace: true,
      });
  },
  component: SavedInsightPage,
});

const isDay = (v: unknown): v is string => typeof v === "string" && /^\d{4}-\d{2}-\d{2}$/.test(v);

function SavedInsightPage() {
  const { insightId } = Route.useParams();
  return (
    <AnnotationScope insightId={insightId}>
      <SavedInsightEditor />
    </AnnotationScope>
  );
}

function SavedInsightEditor() {
  const { org, project, env } = Route.useRouteContext();
  const { insightId } = Route.useParams();
  const { from, to } = Route.useSearch();
  const q = useOpQuery<SavedInsight>("insights.get", { project_id: project.id, id: insightId });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const ins = q.data;
  if (!ins) return <PageSkeleton />;
  const key = `${ins.id}-${env.id}-${ins.name}-${ins.description ?? ""}-${JSON.stringify(ins.query)}`;
  if (ins.query.kind === "otel_metric")
    return (
      <MetricInsightEditor
        key={key}
        org={org}
        project={project}
        env={env}
        saved={ins}
        initial={ins.query as unknown as MetricQuery}
      />
    );
  if (ins.query.kind === "ad_spend")
    return (
      <SpendInsightEditor
        key={key}
        org={org}
        project={project}
        env={env}
        saved={ins}
        initial={ins.query as unknown as SpendQuery}
      />
    );
  const { viz, ...ast } = ins.query as InsightQuery & { viz?: Viz };
  return (
    <InsightEditor
      // a save resets the editor; an icon change (owner item 3n) keeps unsaved edits
      key={`${ins.id}-${env.id}-${ins.name}-${ins.description ?? ""}-${JSON.stringify(ins.query)}`}
      org={org}
      project={project}
      env={env}
      saved={ins}
      initial={from && to ? { ...ast, date_range: { from, to } } : ast}
      initialViz={viz}
    />
  );
}
