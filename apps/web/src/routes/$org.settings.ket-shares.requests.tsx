// `/:org/settings/ket-shares/requests` (21 §8.3, §16): other Ket instances asking for access.
import { createFileRoute } from "@tanstack/react-router";
import { RequestsPage } from "@/components/peering/requests";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/ket-shares/requests")({
  head: () => ({ meta: [{ title: `${t("ks.requests")} · Ket` }] }),
  component: KetRequests,
});

function KetRequests() {
  const { org } = Route.useRouteContext();
  return can(org, "shares:admin") ? <RequestsPage org={org} /> : <NoAccess />;
}
