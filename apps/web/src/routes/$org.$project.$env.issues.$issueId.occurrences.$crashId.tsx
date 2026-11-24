// One occurrence of an issue (08 §2.5 `/issues/$issueId/occurrences/$crashId`): the crash page's layout
// (<OccurrenceMain> plus the facts sidebar) under the issue's breadcrumb.
import { createFileRoute } from "@tanstack/react-router";
import {
  OccurrenceFacts,
  OccurrenceMain,
  OccurrenceMeta,
} from "@/components/crashes/occurrence-view";
import { AsideSection, DetailLayout } from "@/components/detail";
import { Page, PageHeader } from "@/components/page";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { ApiError, useOpQuery } from "@/lib/api";
import { type IssueDetail, type OccurrenceDetail, title } from "@/lib/crashes";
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
  // only for the breadcrumb's short id; the page works without it
  const issue = useOpQuery<IssueDetail>(
    "issues.get",
    { env_id: env.id, id: params.issueId },
    { enabled: can(project, "issues:read") },
  );
  const base = `/${params.org}/${params.project}/${params.env}/issues`;
  const crumbs = (last: string) => [
    { label: t("issues.title"), href: base },
    { label: issue.data?.short_id ?? params.issueId, href: `${base}/${params.issueId}` },
    { label: last },
  ];
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <Page>
        <PageHeader breadcrumb={crumbs(params.crashId)} title={t("issues.event")} />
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
  return (
    <Page>
      <PageHeader
        breadcrumb={crumbs(c.id)}
        title={title(c)}
        meta={<OccurrenceMeta c={c} />}
        actions={<OpenInScratchpad kind="crash" id={c.id} />}
      />
      <DetailLayout
        asideLabel={t("crashes.event_facts")}
        aside={
          <AsideSection title={t("crashes.event_facts")}>
            <OccurrenceFacts c={c} compact />
          </AsideSection>
        }
      >
        <OccurrenceMain c={c} envId={env.id} projectId={project.id} />
      </DetailLayout>
    </Page>
  );
}
