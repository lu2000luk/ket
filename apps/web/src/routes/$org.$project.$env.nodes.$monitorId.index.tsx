// A node's tab (#557): Overview: live charts, facts and collectors.
import { createFileRoute } from "@tanstack/react-router";
import { NodeOverview } from "@/components/nodes/node-page";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeOverview monitorId={monitorId} />;
}
