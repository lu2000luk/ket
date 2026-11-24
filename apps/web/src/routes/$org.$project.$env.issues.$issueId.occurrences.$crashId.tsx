// One occurrence of an issue (08 §2.5 `/issues/$issueId/occurrences/$crashId`): <OccurrenceView> with the way back
// to its issue.
import { createFileRoute, Link } from "@tanstack/react-router";
import { ArrowLeft } from "lucide-react";
import { OccurrenceView } from "@/components/crashes/occurrence-view";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { ApiError, useOpQuery } from "@/lib/api";
import type { OccurrenceDetail } from "@/lib/crashes";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/issues/$issueId/occurrences/$crashId")({
  head: () => ({ meta: [{ title: `${t("issues.title")} · Ket` }] }),
  component: OccurrencePage,
});

function OccurrencePage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "crashes:read")) return <NoAccess />;
  return <Occurrence />;
}

function Occurrence() {
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const q = useOpQuery<OccurrenceDetail>("crashes.get", { env_id: env.id, id: params.crashId });
  const back = (
    <Button
      variant="ghost"
      size="sm"
      render={
        <Link
          to="/$org/$project/$env/issues/$issueId"
          params={{
            org: params.org,
            project: params.project,
            env: params.env,
            issueId: params.issueId,
          }}
        />
      }
    >
      <ArrowLeft aria-hidden />
      {t("issues.back_to_issue")}
    </Button>
  );
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <div className="flex flex-col gap-2 p-6">
        <div>{back}</div>
        <QueryError
          error={q.error}
          retry={
            q.error instanceof ApiError && q.error.status === 404 ? undefined : () => q.refetch()
          }
        />
      </div>
    );
  return (
    <div className="flex flex-col gap-4 p-6">
      <div>{back}</div>
      <OccurrenceView c={q.data} envId={env.id} projectId={project.id} />
    </div>
  );
}
