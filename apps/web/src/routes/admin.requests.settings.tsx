// `/admin/requests/settings` (13 §16.1): the instance set, for requests without an environment.
import { createFileRoute } from "@tanstack/react-router";
import { TraceSettingsPage } from "@/components/requests/settings";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/requests/settings")({
  component: AdminRequestSettings,
});

function AdminRequestSettings() {
  const { org } = Route.useRouteContext();
  return (
    <TraceSettingsPage
      get="request_trace_settings.get_instance"
      update="request_trace_settings.update_instance"
      scope={{ org_id: org.id }}
      tabs={[
        { label: t("reqtrace.title"), href: "/admin/requests", exact: true },
        { label: t("reqtrace.settings"), href: "/admin/requests/settings" },
      ]}
      canWrite
      envTools={false}
      requestHref={(id) => `/admin/requests/${id}`}
    />
  );
}
