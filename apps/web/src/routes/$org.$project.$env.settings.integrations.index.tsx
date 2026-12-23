// `/settings/integrations` (12 §2.6): the project's and this environment's integrations plus the org's.
import { createFileRoute } from "@tanstack/react-router";
import { IntegrationList } from "@/components/settings/integrations";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/integrations/")({
  component: ProjectIntegrations,
});

function ProjectIntegrations() {
  const { org, project, env } = Route.useRouteContext();
  return (
    <IntegrationList
      place={{ org, orgId: org.id, orgBase: `/${org.slug}/settings/integrations`, project, env }}
      base={`/${org.slug}/${project.slug}/${env.slug}/settings/integrations`}
      canWrite={can(project, "integrations:write")}
      connectors={
        can(project, "connectors:read")
          ? `/${org.slug}/${project.slug}/${env.slug}/connectors`
          : undefined
      }
    />
  );
}
