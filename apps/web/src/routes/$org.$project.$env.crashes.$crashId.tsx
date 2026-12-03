// One crash occurrence (08 §2.5): the raw-occurrence entry point next to `/issues/$issueId/occurrences/$crashId`.
// Sentry-like: the event's sections in the main column (<OccurrenceMain>), its facts in the sidebar.
import { createFileRoute, useLocation } from "@tanstack/react-router";
import {
  OccurrenceFacts,
  OccurrenceMain,
  OccurrenceMeta,
} from "@/components/crashes/occurrence-view";
import { AsideSection, DetailLayout } from "@/components/detail";
import { FeedbackList } from "@/components/feedback/parts";
import { Page, PageHeader } from "@/components/page";
import { RequestTraceLink } from "@/components/requests/parts";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { ApiError, useOpQuery } from "@/lib/api";
import { type OccurrenceDetail, title } from "@/lib/crashes";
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
  const base = `/${params.org}/${params.project}/${params.env}`;
  const crumbs = (last: string) => [
    { label: t("crashes.back"), href: `${base}/crashes`, search: listSearch ?? {} },
    { label: last },
  ];
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <Page>
        <PageHeader breadcrumb={crumbs(params.crashId)} title={t("crashes.title")} />
        {/* a missing crash does not appear on retry */}
        <QueryError
          className=""
          error={q.error}
          retry={
            q.error instanceof ApiError && q.error.status === 404 ? undefined : () => q.refetch()
          }
        />
      </Page>
    );
  const c = q.data;
  const session = c.payload?.session_id;
  return (
    <Page>
      <PageHeader
        breadcrumb={crumbs(c.id)}
        title={title(c)}
        meta={<OccurrenceMeta c={c} />}
        actions={
          <>
            <RequestTraceLink requestId={requestIdTag(c.payload?.tags)} />
            <OpenInScratchpad kind="crash" id={c.id} />
            {session && (
              <OpenInScratchpad
                kind="session"
                id={String(session)}
                label={t("scratch.open_session_in")}
              />
            )}
          </>
        }
      />
      <DetailLayout
        asideLabel={t("crashes.event_facts")}
        aside={
          <AsideSection title={t("crashes.event_facts")}>
            <OccurrenceFacts c={c} />
          </AsideSection>
        }
      >
        <OccurrenceMain
          c={c}
          envId={env.id}
          projectId={project.id}
          feedback={
            can(project, "feedback:read") && (
              <FeedbackList
                input={{ env_id: env.id, crash_id: c.id }}
                linkParams={params}
                label={t("fb.crash_feedback")}
              />
            )
          }
        />
      </DetailLayout>
    </Page>
  );
}

/** The occurrence's `ket.request_id` tag (script errors carry the request they ran on, 13 §15.5). */
function requestIdTag(tags: unknown): string | null {
  const v =
    tags && typeof tags === "object" ? (tags as Record<string, unknown>)["ket.request_id"] : null;
  return typeof v === "string" ? v : null;
}
