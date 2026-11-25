// `/scratchpad` (08 §13, 03 §22): run a script once as yourself; `?kind=user&id=usr_…` starts it with that page
// entity as the run's context ("Open in scratchpad"). The agent helper (08 §13) sits beside the console.
import { createFileRoute } from "@tanstack/react-router";
import { Page, PageHeader } from "@/components/page";
import { Scratchpad } from "@/components/scratchpad/scratchpad";
import { NoAccess } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { t } from "@/lib/i18n";
import { parseContext, SCRATCH_PERMISSION, type ScratchContext } from "@/lib/scratchpad";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/scratchpad")({
  validateSearch: parseContext,
  component: ScratchpadPage,
});

function ScratchpadPage() {
  const { org, project, env, me } = Route.useRouteContext();
  const search = Route.useSearch();
  if (!can(project, SCRATCH_PERMISSION)) return <NoAccess />;
  const ctx = search.kind && search.id ? (search as ScratchContext) : undefined;
  return (
    <Page>
      <PageHeader
        title={t("scratch.title")}
        description={t("scratch.description")}
        meta={
          <>
            <StatusBadge
              tone={
                env.kind === "production" ? "error" : env.kind === "staging" ? "warning" : "info"
              }
              label={t("scratch.runs_in", { env: env.name })}
            />
            <span>{t("scratch.runs_as")}</span>
          </>
        }
      />
      {/* a new context remounts with its prefilled line */}
      <Scratchpad
        key={`${env.id}:${ctx?.kind ?? ""}:${ctx?.id ?? ""}`}
        org={org}
        project={project}
        env={env}
        initialContext={ctx}
        memberId={me.member.id}
      />
    </Page>
  );
}
