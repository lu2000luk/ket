// `/admin/railway/scale` (27 §24, #575): replica layout with preview, progress and history.
import { createFileRoute } from "@tanstack/react-router";
import { RailwayPage } from "@/components/railway/parts";
import { RailwayScale } from "@/components/railway/scale";

export const Route = createFileRoute("/admin/railway/scale")({ component: RouteRailwayScale });

function RouteRailwayScale() {
  const { org } = Route.useRouteContext();
  return (
    <RailwayPage orgId={org.id}>{(s) => <RailwayScale orgId={org.id} status={s} />}</RailwayPage>
  );
}
