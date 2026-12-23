// `/requests` (13 §19): the environment's kept request traces (list, filters, live mode, id box) and its Settings tab.
import { createFileRoute } from "@tanstack/react-router";
import { CloudflareBanner } from "@/components/cloudflare/banner";
import { RequestsListPage } from "@/components/requests/list";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/requests/")({ component: Requests });

function Requests() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  if (!can(project, "analytics:read")) return <NoAccess />;
  return (
    <RequestsListPage
      op="request_traces.list"
      input={{ env_id: env.id }}
      tabs={[
        { label: t("reqtrace.title"), href: `${base}/requests`, exact: true },
        { label: t("reqtrace.settings"), href: `${base}/requests/settings` },
      ]}
      detailBase={`${base}/requests`}
      userHref={(id) => `${base}/users/${id}`}
      footer={(rows) => (
        <CloudflareBanner
          org={org}
          envId={env.id}
          seen={rows.some((r) => r.edge_kind === "cloudflare")}
        />
      )}
    />
  );
}
