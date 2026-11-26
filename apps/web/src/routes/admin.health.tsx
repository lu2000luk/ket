// `/admin/health` (08 §2.5 Instance admin).
import { createFileRoute } from "@tanstack/react-router";
import { Health } from "@/components/settings/admin";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/health")({ component: AdminHealth });

function AdminHealth() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage wide title={t("admin.health")} description={t("admin.health_page_body")}>
      <Health orgId={org.id} />
    </SettingsPage>
  );
}
