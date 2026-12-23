// `/settings/integrations/cloudflare/zones` (28 §8, #588): the token's domains, traffic metrics and edge tracing.
import { createFileRoute, retainSearchParams } from "@tanstack/react-router";
import { CloudflarePage, connectionSearch } from "@/components/cloudflare/page";
import { CloudflareZones } from "@/components/cloudflare/zones";

export const Route = createFileRoute("/$org/$project/$env/settings/integrations/cloudflare/zones")({
  component: CloudflareRoute,
  validateSearch: connectionSearch,
  search: { middlewares: [retainSearchParams(["connection"])] },
});

function CloudflareRoute() {
  const { org, project, env } = Route.useRouteContext();
  return (
    <CloudflarePage org={org} project={project} env={env} needsConnection>
      {(c) => <CloudflareZones c={c} />}
    </CloudflarePage>
  );
}
