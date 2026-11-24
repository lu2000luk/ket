// One crash occurrence (08 §2.5): the raw-occurrence entry point next to `/issues/$issueId/occurrences/$crashId`;
// both render <OccurrenceView> (crashes.get, crashes.context, attachments.get, crashes.symbolicate).
import { createFileRoute, Link, useLocation } from "@tanstack/react-router";
import { ArrowLeft } from "lucide-react";
import { OccurrenceView } from "@/components/crashes/occurrence-view";
import { FeedbackList } from "@/components/feedback/parts";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { ApiError, useOpQuery } from "@/lib/api";
import type { OccurrenceDetail } from "@/lib/crashes";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import type { ListState } from "./$org.$project.$env.crashes.index";

export const Route = createFileRoute("/$org/$project/$env/crashes/$crashId")({
  head: () => ({ meta: [{ title: `${t("crashes.title")} · Ket` }] }),
  component: CrashPage,
});

function CrashPage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "crashes:read")) return <NoAccess />;
  return <Crash />;
}

function Crash() {
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const q = useOpQuery<OccurrenceDetail>("crashes.get", { env_id: env.id, id: params.crashId });
  // the list puts its filters in history state, so "All crashes" returns to the same view
  const listSearch = useLocation({ select: (l) => (l.state as ListState).crashList });
  const back = (
    <Button
      variant="ghost"
      size="sm"
      render={<Link to="/$org/$project/$env/crashes" params={params} search={listSearch ?? {}} />}
    >
      <ArrowLeft aria-hidden />
      {t("crashes.back")}
    </Button>
  );
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <div className="flex flex-col gap-2 p-6">
        <div>{back}</div>
        {/* a missing crash does not appear on retry */}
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
      {can(project, "feedback:read") && (
        <section className="flex flex-col gap-2" aria-label={t("fb.crash_feedback")}>
          <h2 className="font-medium">{t("fb.title")}</h2>
          <FeedbackList
            input={{ env_id: env.id, crash_id: q.data.id }}
            linkParams={params}
            label={t("fb.crash_feedback")}
          />
        </section>
      )}
    </div>
  );
}
