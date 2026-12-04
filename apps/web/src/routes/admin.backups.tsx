// `/admin/backups` (13 §11): the instance's backup plans, runs, restores and maintenance mode.
import { createFileRoute } from "@tanstack/react-router";
import { BackupsPage } from "@/components/settings/backups";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/backups")({ component: AdminBackups });

function AdminBackups() {
  const { me, org } = Route.useRouteContext();
  return <BackupsPage title={t("bk.title")} place={{ kind: "instance", org, orgs: me.orgs }} />;
}
