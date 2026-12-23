// `/settings/integrations/cloudflare/metrics` (28 §8, #588): tracked Workers, crons, the API budget and usage.
import { createFileRoute, retainSearchParams } from "@tanstack/react-router";
import { CloudflareMetrics } from "@/components/cloudflare/metrics";
import { AddButton, CloudflarePage, connectionSearch } from "@/components/cloudflare/page";
import { t } from "@/lib/i18n";

export const Route = createFileRoute(
  "/$org/$project/$env/settings/integrations/cloudflare/metrics",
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
        c.monitors && (
          <AddButton onClick={() => c.connect({ step: "metrics" })}>
            {t("cf.track_workers")}
          </AddButton>
        )
      }
    >
      {(c) => <CloudflareMetrics c={c} />}
    </CloudflarePage>
  );
}
