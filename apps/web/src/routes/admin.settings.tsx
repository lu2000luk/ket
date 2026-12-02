// `/admin/settings` (08 §2.5 Instance admin).
import { createFileRoute } from "@tanstack/react-router";
import {
  AnalyticsBackend,
  InstanceConfig,
  InstanceSettings,
  Plugins,
  Vault,
} from "@/components/settings/admin";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/settings")({ component: AdminSettings });

function AdminSettings() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage title={t("admin.settings")}>
      <InstanceSettings orgId={org.id} />
      <AnalyticsBackend orgId={org.id} />
      <InstanceConfig orgId={org.id} />
      <Vault orgId={org.id} />
      <Plugins orgId={org.id} />
    </SettingsPage>
  );
}
