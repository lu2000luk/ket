// `/admin/queues` (08 §2.5 Instance admin).
import { createFileRoute } from "@tanstack/react-router";
import { Queues } from "@/components/settings/admin";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/queues")({ component: AdminQueues });

function AdminQueues() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage wide title={t("admin.queues")} description={t("admin.queues_page_body")}>
      <Queues orgId={org.id} />
    </SettingsPage>
  );
}
