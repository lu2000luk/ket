// `/insights/$insightId` (08 §2.5): a saved insight in the builder (edit, save, save as, delete). SQL insights
// (`kind: "sql"`, #155) show their query and run result read-only until the SQL insight editor lands.
import { createFileRoute } from "@tanstack/react-router";
import { InsightEditor } from "@/components/insights/editor";
import type { Viz } from "@/components/insights/result-view";
import { SqlInsight } from "@/components/insights/sql-insight";
import { QueryError } from "@/components/states";
import { opQuery, useOpQuery } from "@/lib/api";
import type { InsightQuery, SavedInsight } from "@/lib/insights/types";

export const Route = createFileRoute("/$org/$project/$env/insights/$insightId")({
  loader: ({ context, params }) =>
    context.queryClient.ensureQueryData(
      opQuery<SavedInsight>(context.api, "insights.get", {
        project_id: context.project.id,
        id: params.insightId,
      }),
    ),
  component: SavedInsightPage,
});

function SavedInsightPage() {
  const { org, project, env } = Route.useRouteContext();
  const { insightId } = Route.useParams();
  const q = useOpQuery<SavedInsight>("insights.get", { project_id: project.id, id: insightId });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const ins = q.data;
  if (!ins) return null;
  if (ins.query.kind === "sql") return <SqlInsight insight={ins} project={project} env={env} />;
  const { viz, ...ast } = ins.query as InsightQuery & { viz?: Viz };
  return (
    <InsightEditor
      key={`${ins.id}-${env.id}-${ins.updated_at}`}
      org={org}
      project={project}
      env={env}
      saved={ins}
      initial={ast}
      initialViz={viz}
    />
  );
}
