// `/ai` (15 §5.2, #285): the `ai` view, the AI area's front page: spend, requests, tokens and cache hits driving
// one chart, spend by model, provider health and the top models as tiles of one editable layout.
import { createFileRoute } from "@tanstack/react-router";
import { ViewPage } from "@/components/dashboards/view-page";
import { t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/ai/")({ component: AiOverview });

function AiOverview() {
  return <ViewPage viewKey="ai" title={t("views.ai_title")} />;
}
