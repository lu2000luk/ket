// A node's tab (#557): Processes.
import { createFileRoute } from "@tanstack/react-router";
import { NodeProcesses } from "@/components/nodes/node-tabs";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/processes")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeProcesses monitorId={monitorId} />;
}
