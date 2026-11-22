// `/scratchpad` (08 §13, 03 §22): run a script once as yourself; `?kind=user&id=usr_…` starts it with that page
// entity as the run's context ("Open in scratchpad").
import { createFileRoute } from "@tanstack/react-router";
import { PageHeader } from "@/components/data/parts";
import { Scratchpad } from "@/components/scratchpad/scratchpad";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { parseContext, SCRATCH_PERMISSION, type ScratchContext } from "@/lib/scratchpad";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/scratchpad")({
  validateSearch: parseContext,
  component: ScratchpadPage,
});

function ScratchpadPage() {
  const { org, project, env } = Route.useRouteContext();
  const search = Route.useSearch();
  if (!can(project, SCRATCH_PERMISSION)) return <NoAccess />;
  const ctx = search.kind && search.id ? (search as ScratchContext) : undefined;
  return (
    <div className="flex flex-col gap-4 p-6">
      <PageHeader title={t("scratch.title")} description={t("scratch.description")} />
      {/* a new context remounts with its prefilled line */}
      <Scratchpad
        key={`${env.id}:${ctx?.kind ?? ""}:${ctx?.id ?? ""}`}
        org={org}
        project={project}
        env={env}
        initialContext={ctx}
      />
    </div>
  );
}
