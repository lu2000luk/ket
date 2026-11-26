// `/exports/$destinationId` (E): one export destination: settings, test, pause/resume, backfill, runs.
import { createFileRoute } from "@tanstack/react-router";
import { DestinationDetail } from "@/components/settings/exports";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/exports/$destinationId")({
  component: Destination,
});

function Destination() {
  const { org, project, env } = Route.useRouteContext();
  const { destinationId } = Route.useParams();
  return (
    <SettingsPage
      title={t("exports.destination")}
      description={destinationId}
      agentChange={{ type: "export_destinations", id: destinationId }}
    >
      <DestinationDetail
        envId={env.id}
        id={destinationId}
        back={`/${org.slug}/${project.slug}/${env.slug}/exports`}
        canWrite={can(project, "data:export")}
      />
    </SettingsPage>
  );
}
