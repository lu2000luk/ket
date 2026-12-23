// `/:org/settings/ket-shares/$shareId` (21 §8.1, §16): one share, its peer, its Ops, its use and its key.
import { createFileRoute } from "@tanstack/react-router";
import { SharePage } from "@/components/peering/shares";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/ket-shares/$shareId")({
  head: () => ({ meta: [{ title: `${t("nav.ket_shares")} · Ket` }] }),
  component: KetShare,
});

function KetShare() {
  const { org } = Route.useRouteContext();
  const { shareId } = Route.useParams();
  return can(org, "shares:read") ? <SharePage org={org} id={shareId} /> : <NoAccess />;
}
