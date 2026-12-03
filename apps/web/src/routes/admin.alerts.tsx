// `/admin/alerts` (12 §4.4): the instance alert rules (org level: node, jobs, app DB and every metric across the
// org), the org's incidents and its default routes and quiet hours.
import { createFileRoute } from "@tanstack/react-router";
import { OpsAlerts } from "@/components/alerts/ops-alerts";
import { Page } from "@/components/page";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/alerts")({
  head: () => ({ meta: [{ title: `${t("admin.alerts")} · Ket` }] }),
  component: AdminAlerts,
});

function AdminAlerts() {
  const { org } = Route.useRouteContext();
  return (
    <Page>
      <OpsAlerts scope={{ org_id: org.id }} writable />
    </Page>
  );
}
