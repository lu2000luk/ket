// A node's tab (#557): GPUs.
import { createFileRoute } from "@tanstack/react-router";
import { NodeGpus } from "@/components/nodes/node-tabs";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/gpus")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeGpus monitorId={monitorId} />;
}
