// `/settings/backups` (13 §11): the project's and its environments' backup plans, runs, restores and per-env
// maintenance mode.
import { createFileRoute } from "@tanstack/react-router";
import { BackupsPage } from "@/components/settings/backups";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/backups")({
  component: ProjectBackups,
});

function ProjectBackups() {
  const { me, org, project } = Route.useRouteContext();
  if (!can(org, "backups:read")) return <NoAccess />;
  return (
    <BackupsPage title={t("bk.title")} place={{ kind: "project", org, project, orgs: me.orgs }} />
  );
}
