// `/admin/network` (12 §3.5 Instance admin): trusted proxies, CDN presets and how this request reached Ket.
import { createFileRoute } from "@tanstack/react-router";
import { SettingsPage } from "@/components/settings/kit";
import { Network } from "@/components/settings/network";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/network")({ component: AdminNetwork });

function AdminNetwork() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage title={t("admin.network")}>
      <Network orgId={org.id} />
    </SettingsPage>
  );
}
