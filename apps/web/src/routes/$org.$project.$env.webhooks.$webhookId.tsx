// `/webhooks/$webhookId` (08 §2.5, E): one outgoing endpoint: settings, test, preview, delivery log, redelivery.
import { createFileRoute } from "@tanstack/react-router";
import { SettingsPage } from "@/components/settings/kit";
import { OutgoingWebhookDetail } from "@/components/settings/webhooks";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/webhooks/$webhookId")({
  component: Webhook,
});

function Webhook() {
  const { org, project, env } = Route.useRouteContext();
  const { webhookId } = Route.useParams();
  return (
    <SettingsPage
      title={t("webhooks.endpoint")}
      description={webhookId}
      agentChange={{ type: "webhooks", id: webhookId }}
    >
      <OutgoingWebhookDetail
        orgId={org.id}
        envId={env.id}
        id={webhookId}
        back={`/${org.slug}/${project.slug}/${env.slug}/webhooks`}
        canWrite={can(project, "pipelines:write")}
      />
    </SettingsPage>
  );
}
