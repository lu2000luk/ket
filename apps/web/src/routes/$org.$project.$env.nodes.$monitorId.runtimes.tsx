// A node's tab (#557): Runtimes: attached and detected, with Add watch.
import { createFileRoute } from "@tanstack/react-router";
import { NodeRuntimes } from "@/components/nodes/node-tabs";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/runtimes")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeRuntimes monitorId={monitorId} />;
}
