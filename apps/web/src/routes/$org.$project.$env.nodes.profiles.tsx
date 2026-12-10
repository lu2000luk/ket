// /nodes/profiles (26 §5.2, #557): the env's KRM config profiles.
import { createFileRoute } from "@tanstack/react-router";
import { ProfilesPage } from "@/components/nodes/profiles";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/nodes/profiles")({
  head: () => ({ meta: [{ title: `${t("nodes.tab_profiles")} · Ket` }] }),
  component: ProfilesPage,
});
