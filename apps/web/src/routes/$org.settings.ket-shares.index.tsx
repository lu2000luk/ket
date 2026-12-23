// `/:org/settings/ket-shares` (21 §8.1, §16): what this Ket gives other Ket instances.
import { createFileRoute } from "@tanstack/react-router";
import { SharesPage } from "@/components/peering/shares";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/ket-shares/")({
  head: () => ({ meta: [{ title: `${t("nav.ket_shares")} · Ket` }] }),
  component: KetShares,
});

function KetShares() {
  const { org } = Route.useRouteContext();
  return can(org, "shares:read") ? <SharesPage org={org} /> : <NoAccess />;
}
