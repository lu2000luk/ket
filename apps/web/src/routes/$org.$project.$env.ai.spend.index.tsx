// `/ai/spend` (04 §10, 15 §5.2 #285): the `ai_spend` view: spend windows and spend by alias, model, provider,
// key, user and app as tiles of one editable layout. "Explore" opens the spend explorer (one chart by metric and
// grouping, the ranked breakdown, prompt-cache savings).
import { createFileRoute, Link } from "@tanstack/react-router";
import { Telescope } from "lucide-react";
import { ViewPage } from "@/components/dashboards/view-page";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/ai/spend/")({ component: Spend });

function Spend() {
  const { org, project, env } = Route.useRouteContext();
  return (
    <ViewPage
      viewKey="ai_spend"
      title={t("aio.spend_title")}
      actions={
        <Button
          variant="outline"
          size="sm"
          render={<Link to={`/${org.slug}/${project.slug}/${env.slug}/ai/spend/explore` as "/"} />}
        >
          <Telescope aria-hidden />
          {t("views.explore")}
        </Button>
      }
    />
  );
}
