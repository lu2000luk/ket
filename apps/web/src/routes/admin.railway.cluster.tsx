// `/admin/railway/cluster` (27 §24, #575): replicas, the troubleshooter and region roles.
import { createFileRoute } from "@tanstack/react-router";
import { RailwayCluster } from "@/components/railway/cluster";
import { RailwayPage } from "@/components/railway/parts";

export const Route = createFileRoute("/admin/railway/cluster")({ component: RouteRailwayCluster });

function RouteRailwayCluster() {
  const { org } = Route.useRouteContext();
  return (
    <RailwayPage orgId={org.id}>{(s) => <RailwayCluster orgId={org.id} status={s} />}</RailwayPage>
  );
}
