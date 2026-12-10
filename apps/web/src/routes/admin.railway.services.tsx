// `/admin/railway/services` (27 §24, #575): tracked services, polling streams and deployments.
import { createFileRoute } from "@tanstack/react-router";
import { RailwayPage } from "@/components/railway/parts";
import { RailwayServices } from "@/components/railway/services";

export const Route = createFileRoute("/admin/railway/services")({
  component: RouteRailwayServices,
});

function RouteRailwayServices() {
  const { org } = Route.useRouteContext();
  return (
    <RailwayPage orgId={org.id}>{(s) => <RailwayServices org={org} status={s} />}</RailwayPage>
  );
}
