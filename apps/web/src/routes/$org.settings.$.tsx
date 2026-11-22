import { createFileRoute } from "@tanstack/react-router";
import { NotBuilt } from "@/components/states";
import { t } from "@/lib/i18n";

// `/:org/settings/*` (08 §2.5 Org rows): the remaining org settings pages arrive with #104 (`api-keys` is its own route).
export const Route = createFileRoute("/$org/settings/$")({
  component: () => <NotBuilt area={t("nav.settings")} />,
});
