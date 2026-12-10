// `/admin` (08 §2.5 Instance admin).
import { createFileRoute } from "@tanstack/react-router";
import { SelfMonitor } from "@/components/nodes/self-monitor";
import { Nodes } from "@/components/settings/admin";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/")({ component: AdminNodes });

function AdminNodes() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage title={t("admin.nodes")}>
      <Nodes orgId={org.id} />
      <SelfMonitor org={org} />
    </SettingsPage>
  );
}
