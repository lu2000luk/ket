// `/admin` (08 §2.5 Instance admin).
import { createFileRoute } from "@tanstack/react-router";
import { Nodes } from "@/components/settings/admin";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/")({ component: AdminNodes });

function AdminNodes() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage wide title={t("admin.nodes")} description={t("admin.nodes_body")}>
      <Nodes orgId={org.id} />
    </SettingsPage>
  );
}
