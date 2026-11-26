// `/exports` (08 §2.5, E): warehouse export destinations and ad-hoc SQL exports.
import { createFileRoute } from "@tanstack/react-router";
import { AdhocExports, Destinations } from "@/components/settings/exports";
import { SettingsPage } from "@/components/settings/kit";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/exports/")({ component: Exports });

function Exports() {
  const { org, project, env } = Route.useRouteContext();
  const write = can(project, "data:export");
  return (
    <SettingsPage wide title={t("nav.exports")} description={t("exports.body")}>
      <Destinations
        envId={env.id}
        base={`/${org.slug}/${project.slug}/${env.slug}/exports`}
        canWrite={write}
      />
      <AdhocExports envId={env.id} canWrite={write} />
    </SettingsPage>
  );
}
