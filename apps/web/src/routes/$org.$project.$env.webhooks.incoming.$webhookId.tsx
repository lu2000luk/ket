// `/webhooks/incoming/$webhookId` (E, 03 §10.1): one incoming endpoint: settings, secret rotation, delivery log,
// replay.
import { createFileRoute } from "@tanstack/react-router";
import { IncomingWebhookDetail } from "@/components/settings/webhooks";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/webhooks/incoming/$webhookId")({
  component: IncomingWebhook,
});

function IncomingWebhook() {
  const { org, project, env } = Route.useRouteContext();
  const { webhookId } = Route.useParams();
  return (
    <IncomingWebhookDetail
      envId={env.id}
      id={webhookId}
      back={`/${org.slug}/${project.slug}/${env.slug}/webhooks`}
      canWrite={can(project, "pipelines:write")}
    />
  );
}
