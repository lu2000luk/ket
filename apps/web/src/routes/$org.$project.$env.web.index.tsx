// `/web` (08 §2.5, 15 §5.2 #285): the `web` view: web KPIs driving one chart, live visitors, pages, entry and exit
// pages, sources, devices, locations, vitals and goals as tiles of one editable layout. "Explore" opens the full
// web analytics explorer (every table, filters, goals, engagement, release adoption).
import { createFileRoute, Link } from "@tanstack/react-router";
import { Telescope } from "lucide-react";
import { ViewPage } from "@/components/dashboards/view-page";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/web/")({ component: Web });

function Web() {
  const { org, project, env } = Route.useRouteContext();
  return (
    <ViewPage
      viewKey="web"
      title={t("web.title")}
      actions={
        <Button
          variant="outline"
          size="sm"
          render={<Link to={`/${org.slug}/${project.slug}/${env.slug}/web/explore` as "/"} />}
        >
          <Telescope aria-hidden />
          {t("views.explore")}
        </Button>
      }
    />
  );
}
