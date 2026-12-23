// `/:org/settings/integrations` (12 §2.6): the org's integration installs and the kinds catalog.
import { createFileRoute } from "@tanstack/react-router";
import { IntegrationList } from "@/components/settings/integrations";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/integrations/")({
  component: OrgIntegrations,
});

function OrgIntegrations() {
  const { org } = Route.useRouteContext();
  const base = `/${org.slug}/settings/integrations`;
  return (
    <IntegrationList
      place={{ org, orgId: org.id, orgBase: base }}
      base={base}
      canWrite={can(org, "integrations:write")}
    />
  );
}
