// A node's tab (#557): Containers.
import { createFileRoute } from "@tanstack/react-router";
import { NodeContainers } from "@/components/nodes/node-tabs";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/containers")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeContainers monitorId={monitorId} />;
}
