// A node's tab (#557): The config editor.
import { createFileRoute } from "@tanstack/react-router";
import { NodeConfig } from "@/components/nodes/node-tabs";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/config")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeConfig monitorId={monitorId} />;
}
