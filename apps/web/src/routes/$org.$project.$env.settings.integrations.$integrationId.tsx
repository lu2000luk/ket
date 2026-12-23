// `/settings/integrations/$integrationId` (12 §2.6): one install seen from this environment: its settings, this
// environment's override, health, runs and inbound endpoint; an org install can only be turned off here.
import { createFileRoute } from "@tanstack/react-router";
import { IntegrationDetail } from "@/components/settings/integrations";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/integrations/$integrationId")({
  component: ProjectIntegration,
});

function ProjectIntegration() {
  const { org, project, env } = Route.useRouteContext();
  const { integrationId } = Route.useParams();
  return (
    <IntegrationDetail
      place={{ org, orgId: org.id, orgBase: `/${org.slug}/settings/integrations`, project, env }}
      id={integrationId}
      back={`/${org.slug}/${project.slug}/${env.slug}/settings/integrations`}
      canWrite={can(project, "integrations:write")}
    />
  );
}
