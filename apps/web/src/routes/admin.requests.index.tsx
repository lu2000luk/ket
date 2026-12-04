// `/admin/requests` (13 §19): kept traces of requests that named no environment (sign-in, OAuth, unauthenticated).
import { createFileRoute } from "@tanstack/react-router";
import { RequestsListPage } from "@/components/requests/list";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/admin/requests/")({ component: AdminRequests });

function AdminRequests() {
  const { org } = Route.useRouteContext();
  return (
    <RequestsListPage
      op="request_traces.list_instance"
      input={{ org_id: org.id }}
      tabs={[
        { label: t("reqtrace.title"), href: "/admin/requests", exact: true },
        { label: t("reqtrace.settings"), href: "/admin/requests/settings" },
      ]}
      detailBase="/admin/requests"
      userHref={null}
    />
  );
}
