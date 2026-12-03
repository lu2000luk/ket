// `/revenue` (15 §5.2, #285): the `revenue` view: MRR, ARR and churn KPIs driving one chart and the MRR movements
// as tiles of one editable layout. "Explore" opens every revenue metric with breakdowns, LTV and cohorts.
import { createFileRoute, Link } from "@tanstack/react-router";
import { Telescope } from "lucide-react";
import { ViewPage } from "@/components/dashboards/view-page";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/revenue/")({ component: Revenue });

function Revenue() {
  const { org, project, env } = Route.useRouteContext();
  return (
    <ViewPage
      viewKey="revenue"
      title={t("revenue.title")}
      actions={
        <Button
          variant="outline"
          size="sm"
          render={<Link to={`/${org.slug}/${project.slug}/${env.slug}/revenue/explore` as "/"} />}
        >
          <Telescope aria-hidden />
          {t("views.explore")}
        </Button>
      }
    />
  );
}
