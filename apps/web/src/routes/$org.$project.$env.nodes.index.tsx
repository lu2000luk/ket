// /nodes (26 §26, #557): the env's resource monitors with live sparklines; `?all=1` lists every env of the org.
import { createFileRoute } from "@tanstack/react-router";
import { NodesList } from "@/components/nodes/nodes-list";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/nodes/")({
  head: () => ({ meta: [{ title: `${t("nodes.title")} · Ket` }] }),
  component: NodesList,
});
