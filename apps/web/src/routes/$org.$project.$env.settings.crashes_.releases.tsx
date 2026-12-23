// /settings/crashes/releases (14 §8): the repositories releases and debug files are imported from.
import { createFileRoute } from "@tanstack/react-router";
import { ReleaseSources } from "@/components/forges/release-source";
import { SettingsPage } from "@/components/settings/kit";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { crashTabs } from "./$org.$project.$env.settings.crashes";

export const Route = createFileRoute("/$org/$project/$env/settings/crashes_/releases")({
  head: () => ({ meta: [{ title: `${t("rel.tab")} · Ket` }] }),
  component: ReleaseSettings,
});

function ReleaseSettings() {
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  if (!can(project, "releases:read") && !can(project, "artifacts:read")) return <NoAccess />;
  return (
    <SettingsPage
      title={t("nav.crash_settings")}
      tabs={crashTabs(`/${params.org}/${params.project}/${params.env}`)}
    >
      <ReleaseSources />
    </SettingsPage>
  );
}
