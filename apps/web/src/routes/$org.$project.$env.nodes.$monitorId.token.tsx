// A node's tab (#557): Tokens and install commands.
import { createFileRoute } from "@tanstack/react-router";
import { NodeToken } from "@/components/nodes/node-tabs";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/token")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeToken monitorId={monitorId} />;
}
