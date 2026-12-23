// `/settings/integrations/cloudflare/logpush` (28 §8, #588): the environment's Logpush jobs.
import { createFileRoute, retainSearchParams } from "@tanstack/react-router";
import { useState } from "react";
import { CloudflareLogpush } from "@/components/cloudflare/logpush";
import { AddButton, CloudflarePage, connectionSearch } from "@/components/cloudflare/page";
import { t } from "@/lib/i18n";

export const Route = createFileRoute(
  "/$org/$project/$env/settings/integrations/cloudflare/logpush",
)({
  component: CloudflareRoute,
  validateSearch: connectionSearch,
  search: { middlewares: [retainSearchParams(["connection"])] },
});

function CloudflareRoute() {
  const { org, project, env } = Route.useRouteContext();
  const [creating, setCreating] = useState(false);
  return (
    <CloudflarePage
      org={org}
      project={project}
      env={env}
      actions={(c) =>
        c.write && <AddButton onClick={() => setCreating(true)}>{t("cf.new_job")}</AddButton>
      }
    >
      {(c) => <CloudflareLogpush c={c} creating={creating} onCreating={setCreating} />}
    </CloudflarePage>
  );
}
