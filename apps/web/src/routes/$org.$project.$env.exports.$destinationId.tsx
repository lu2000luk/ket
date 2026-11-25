// `/exports/$destinationId` (E): one export destination: settings, test, pause/resume, backfill, runs.
import { createFileRoute } from "@tanstack/react-router";
import { DestinationDetail } from "@/components/settings/exports";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/exports/$destinationId")({
  component: Destination,
});

function Destination() {
  const { org, project, env } = Route.useRouteContext();
  const { destinationId } = Route.useParams();
  return (
    <DestinationDetail
      envId={env.id}
      id={destinationId}
      back={`/${org.slug}/${project.slug}/${env.slug}/exports`}
      canWrite={can(project, "data:export")}
    />
  );
}
