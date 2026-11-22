import { createFileRoute } from "@tanstack/react-router";
import { NotBuilt } from "@/components/states";
import { t } from "@/lib/i18n";

// `/:org/settings/*` (08 §2.5 Org rows): the org settings pages arrive with #104 and #146.
export const Route = createFileRoute("/$org/settings/$")({
  component: () => <NotBuilt area={t("nav.settings")} />,
});
