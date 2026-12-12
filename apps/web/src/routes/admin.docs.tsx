// `/admin/docs` (30 §14.6 Instance admin): the agent's docs source, docs bundles, auto refresh and the docs site.
import { createFileRoute } from "@tanstack/react-router";
import { DocsAdmin } from "@/components/settings/docs";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/docs")({ component: AdminDocs });

function AdminDocs() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage title={t("docs.title")}>
      <DocsAdmin orgId={org.id} />
    </SettingsPage>
  );
}
