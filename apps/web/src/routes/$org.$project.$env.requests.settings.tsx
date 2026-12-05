// `/requests/settings` (13 §16.1, §19): which requests the environment keeps, with the KEX keep expression.
import { createFileRoute } from "@tanstack/react-router";
import { TraceSettingsPage } from "@/components/requests/settings";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/requests/settings")({
  component: RequestSettings,
});

function RequestSettings() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  if (!can(project, "analytics:read")) return <NoAccess />;
  return (
    <TraceSettingsPage
      get="request_trace_settings.get"
      update="request_trace_settings.update"
      scope={{ env_id: env.id }}
      tabs={[
        { label: t("reqtrace.title"), href: `${base}/requests`, exact: true },
        { label: t("reqtrace.settings"), href: `${base}/requests/settings` },
      ]}
      canWrite={can(project, "analytics:write")}
      envTools
      requestHref={(id) => `${base}/requests/${id}`}
    />
  );
}
