// `/insights/$insightId` (08 §2.5): a saved insight in the builder (edit, save, save as, add to a dashboard,
// delete). SQL insights (`kind: "sql"`) live in the SQL editor: they redirect to `/sql?insight=<id>`.
import { createFileRoute, redirect } from "@tanstack/react-router";
import { InsightEditor } from "@/components/insights/editor";
import type { Viz } from "@/components/insights/result-view";
import { PageSkeleton, QueryError } from "@/components/states";
import { opQuery, useOpQuery } from "@/lib/api";
import type { InsightQuery, SavedInsight } from "@/lib/insights/types";

export const Route = createFileRoute("/$org/$project/$env/insights/$insightId")({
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

function SavedInsightPage() {
  const { org, project, env } = Route.useRouteContext();
  const { insightId } = Route.useParams();
  const q = useOpQuery<SavedInsight>("insights.get", { project_id: project.id, id: insightId });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const ins = q.data;
  if (!ins) return <PageSkeleton />;
  const { viz, ...ast } = ins.query as InsightQuery & { viz?: Viz };
  return (
    <InsightEditor
      // a save resets the editor; an icon change (owner item 3n) keeps unsaved edits
      key={`${ins.id}-${env.id}-${ins.name}-${ins.description ?? ""}-${JSON.stringify(ins.query)}`}
      org={org}
      project={project}
      env={env}
      saved={ins}
      initial={ast}
      initialViz={viz}
    />
  );
}
