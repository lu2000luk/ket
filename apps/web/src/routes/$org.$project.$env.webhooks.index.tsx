// `/webhooks` (08 §2.5, E): this environment's outgoing webhook endpoints and incoming webhook endpoints.
import { createFileRoute } from "@tanstack/react-router";
import { SettingsPage } from "@/components/settings/kit";
import { IncomingWebhooks, OutgoingWebhooks } from "@/components/settings/webhooks";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/webhooks/")({ component: Webhooks });

function Webhooks() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}/webhooks`;
  const write = can(project, "pipelines:write");
  return (
    <SettingsPage wide title={t("nav.webhooks")} description={t("webhooks.env_body")}>
      <OutgoingWebhooks orgId={org.id} envId={env.id} base={base} canWrite={write} />
      <IncomingWebhooks envId={env.id} base={base} canWrite={write} />
    </SettingsPage>
  );
}
