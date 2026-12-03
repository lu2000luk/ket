// /alerts (12 §4.4): the env's ops alert rules (and the project rules it inherits), its incidents (`?tab=incidents`,
// `?incident=` opens one) and its default routes and quiet hours (`?tab=settings`).
import { createFileRoute } from "@tanstack/react-router";
import { OpsAlerts } from "@/components/alerts/ops-alerts";
import { Page } from "@/components/page";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/alerts")({
  head: () => ({ meta: [{ title: `${t("oa.title")} · Ket` }] }),
  component: AlertsPage,
});

function AlertsPage() {
  const { org, project, env } = Route.useRouteContext();
  if (!can(project, "alerts:read")) return <NoAccess />;
  return (
    <Page>
      <OpsAlerts
        scope={{ org_id: org.id, project_id: project.id, env_id: env.id }}
        writable={can(project, "alerts:write")}
      />
    </Page>
  );
}
