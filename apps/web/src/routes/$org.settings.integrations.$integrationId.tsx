// `/:org/settings/integrations/$integrationId` (12 §2.6): one org install: settings, health, runs, inbound endpoint.
import { createFileRoute } from "@tanstack/react-router";
import { IntegrationDetail } from "@/components/settings/integrations";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/integrations/$integrationId")({
  component: OrgIntegration,
});

function OrgIntegration() {
  const { org } = Route.useRouteContext();
  const { integrationId } = Route.useParams();
  const base = `/${org.slug}/settings/integrations`;
  return (
    <IntegrationDetail
      place={{ org, orgId: org.id, orgBase: base }}
      id={integrationId}
      back={base}
      canWrite={can(org, "integrations:write")}
    />
  );
}
