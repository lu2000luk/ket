// A node's tab (#557): Ket's own internals (self-monitors).
import { createFileRoute } from "@tanstack/react-router";
import { NodeKet } from "@/components/nodes/node-page";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId/ket")({
  component: Tab,
});

function Tab() {
  const { monitorId } = Route.useParams();
  return <NodeKet monitorId={monitorId} />;
}
