// A node's tab (#557): Health checks.
import { createFileRoute } from "@tanstack/react-router";
import { NodeChecks } from "@/components/nodes/node-tabs";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/checks")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeChecks monitorId={monitorId} />;
}
