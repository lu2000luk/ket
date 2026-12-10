// `/admin/railway/autoscale` (27 §24, #575): autoscale rules and dry runs.
import { createFileRoute } from "@tanstack/react-router";
import { RailwayAutoscale } from "@/components/railway/autoscale";
import { RailwayPage } from "@/components/railway/parts";

export const Route = createFileRoute("/admin/railway/autoscale")({
  component: RouteRailwayAutoscale,
});

function RouteRailwayAutoscale() {
  const { org } = Route.useRouteContext();
  return (
    <RailwayPage orgId={org.id}>
      {(s) => <RailwayAutoscale orgId={org.id} status={s} />}
    </RailwayPage>
  );
}
