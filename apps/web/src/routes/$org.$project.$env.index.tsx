// Env overview (08 §2.5 "/", DESIGN.md "Overview pages", 15 §5 views; owner item 3o): the `overview` view, a
// dashboard layout of widget and insight tiles (`ViewPage`). Ket ships the default (a KPI strip driving one large
// chart, the top events, the top unresolved issues, recent activity); without the view (no `insights:read`, an
// error) that default draws read-only. The range sits top right (`?range=`), the selected KPI in `?metric=`.
import { createFileRoute } from "@tanstack/react-router";
import { ViewPage } from "@/components/dashboards/view-page";
import { RailwayBanner } from "@/components/railway/connect";
import { t } from "@/lib/i18n";
import { OVERVIEW_FALLBACK } from "@/lib/views";

export const Route = createFileRoute("/$org/$project/$env/")({ component: Overview });

function Overview() {
  const { org, env } = Route.useRouteContext();
  return (
    <ViewPage
      viewKey="overview"
      title={t("overview.title", { env: env.name })}
      fallback={OVERVIEW_FALLBACK}
      banner={<RailwayBanner org={org} />}
    />
  );
}
