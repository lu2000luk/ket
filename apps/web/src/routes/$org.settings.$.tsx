import { createFileRoute } from "@tanstack/react-router";
import { NotBuilt } from "@/components/states";
import { t } from "@/lib/i18n";

// `/:org/settings/*` (08 §2.5 Org rows) not built yet: roles, security, SSO, AI providers, audit, MCP clients and
// shares arrive with their backends (track F); `api-keys` is its own route.
export const Route = createFileRoute("/$org/settings/$")({
  component: () => <NotBuilt area={t("nav.settings")} />,
});
