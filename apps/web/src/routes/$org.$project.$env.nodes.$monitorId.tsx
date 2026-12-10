// A node's page chrome (26 §26, #557): header and link tabs over the tab sub-routes.
import { createFileRoute } from "@tanstack/react-router";
import { NodeLayout } from "@/components/nodes/node-page";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/nodes/$monitorId")({
  head: () => ({ meta: [{ title: `${t("nodes.title")} · Ket` }] }),
  component: Layout,
});

function Layout() {
  const { monitorId } = Route.useParams();
  return <NodeLayout monitorId={monitorId} />;
}
