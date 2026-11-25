// `/webhooks/$webhookId` (08 §2.5, E): one outgoing endpoint: settings, test, preview, delivery log, redelivery.
import { createFileRoute } from "@tanstack/react-router";
import { OutgoingWebhookDetail } from "@/components/settings/webhooks";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/webhooks/$webhookId")({
  component: Webhook,
});

function Webhook() {
  const { org, project, env } = Route.useRouteContext();
  const { webhookId } = Route.useParams();
  return (
    <OutgoingWebhookDetail
      orgId={org.id}
      envId={env.id}
      id={webhookId}
      back={`/${org.slug}/${project.slug}/${env.slug}/webhooks`}
      canWrite={can(project, "pipelines:write")}
    />
  );
}
