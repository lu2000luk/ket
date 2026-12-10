// A node's tab (#557): The agent's logs.
import { createFileRoute } from "@tanstack/react-router";
import { NodeLogs } from "@/components/nodes/node-tabs";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/logs")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeLogs monitorId={monitorId} />;
}
