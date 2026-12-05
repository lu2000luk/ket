// `/:org/settings/backups` (13 §11): the org's own backup plans, runs and restores.
import { createFileRoute } from "@tanstack/react-router";
import { BackupsPage } from "@/components/settings/backups";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/backups")({ component: OrgBackups });

function OrgBackups() {
  const { me, org } = Route.useRouteContext();
  if (!can(org, "backups:read")) return <NoAccess />;
  return <BackupsPage title={t("bk.title")} place={{ kind: "org", org, orgs: me.orgs }} />;
}
