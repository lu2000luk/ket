// `/admin/health` (08 §2.5 Instance admin).
import { createFileRoute } from "@tanstack/react-router";
import { AnalyticsBackend, Health, Probes } from "@/components/settings/admin";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/health")({ component: AdminHealth });

function AdminHealth() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage title={t("admin.health")}>
      <Health orgId={org.id} />
      <Probes orgId={org.id} />
      <AnalyticsBackend orgId={org.id} />
    </SettingsPage>
  );
}
