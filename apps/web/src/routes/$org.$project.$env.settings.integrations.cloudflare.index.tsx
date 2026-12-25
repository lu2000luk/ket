// `/settings/integrations/cloudflare` (28 §8, #588): the connection, this environment's destinations and what Ket created at Cloudflare.
import { createFileRoute, retainSearchParams } from "@tanstack/react-router";
import { CloudflareOverview } from "@/components/cloudflare/overview";
import { AddButton, CloudflarePage, connectionSearch } from "@/components/cloudflare/page";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/settings/integrations/cloudflare/")({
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
      actions={(c) =>
        c.write && <AddButton onClick={() => c.connect()}>{t("cf.connect_cloudflare")}</AddButton>
      }
    >
      {(c) => <CloudflareOverview c={c} />}
    </CloudflarePage>
  );
}
