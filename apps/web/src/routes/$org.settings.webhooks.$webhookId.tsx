// `/:org/settings/webhooks/$webhookId` (OD-84): one org-level endpoint, delivery log and replay.
import { createFileRoute } from "@tanstack/react-router";
import { SettingsPage } from "@/components/settings/kit";
import { OutgoingWebhookDetail } from "@/components/settings/webhooks";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/webhooks/$webhookId")({
  component: OrgWebhook,
});

function OrgWebhook() {
  const { org } = Route.useRouteContext();
  const { webhookId } = Route.useParams();
  return (
    <SettingsPage title={t("webhooks.endpoint")} description={webhookId}>
      <OutgoingWebhookDetail
        orgId={org.id}
        id={webhookId}
        back={`/${org.slug}/settings/webhooks`}
        canWrite={can(org, "pipelines:write")}
      />
    </SettingsPage>
  );
}
