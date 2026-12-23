// `/settings/integrations/cloudflare/workers` (28 §8, #588): the connection's Workers and their export.
import { createFileRoute, retainSearchParams } from "@tanstack/react-router";
import { AddButton, CloudflarePage, connectionSearch } from "@/components/cloudflare/page";
import { CloudflareWorkers } from "@/components/cloudflare/workers";
import { t } from "@/lib/i18n";

export const Route = createFileRoute(
  "/$org/$project/$env/settings/integrations/cloudflare/workers",
)({
  component: CloudflareRoute,
  validateSearch: connectionSearch,
  search: { middlewares: [retainSearchParams(["connection"])] },
});

function CloudflareRoute() {
  const { org, project, env } = Route.useRouteContext();
  return (
    <CloudflarePage
      org={org}
      project={project}
      env={env}
      needsConnection
      actions={(c) =>
        c.admin && (
          <AddButton onClick={() => c.connect({ step: "workers" })}>
            {t("cf.turn_on_export")}
          </AddButton>
        )
      }
    >
      {(c) => <CloudflareWorkers c={c} />}
    </CloudflarePage>
  );
}
