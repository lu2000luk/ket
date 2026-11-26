// `/:org/settings/webhooks` (08 §2.5 Org, OD-84): org-level webhook endpoints (`member.*`, `project.*`,
// `environment.*` events).
import { createFileRoute } from "@tanstack/react-router";
import { SettingsPage } from "@/components/settings/kit";
import { OutgoingWebhooks } from "@/components/settings/webhooks";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/webhooks/")({ component: OrgWebhooks });

function OrgWebhooks() {
  const { org } = Route.useRouteContext();
  return (
    <SettingsPage wide title={t("webhooks.org_title")} description={t("webhooks.org_body")}>
      <OutgoingWebhooks
        orgId={org.id}
        base={`/${org.slug}/settings/webhooks`}
        canWrite={can(org, "pipelines:write")}
      />
    </SettingsPage>
  );
}
