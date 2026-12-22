// `/settings/feedback` (08 §2.5, 06 §3.4, §3.6): AI triage and clustering for this env and the survey cooldown (the
// project default). The widget's fields and look are edited in the widget studio (`/settings/widgets`). All through
// feedback_settings.get / feedback_settings.update.
import { createFileRoute, Link } from "@tanstack/react-router";
import { Loaded, OpSettings, Section, SettingsPage } from "@/components/settings/kit";
import { NoAccess } from "@/components/states";
import { Button } from "@/components/ui/button";
import { useOpQuery } from "@/lib/api";
import type { FeedbackSettings } from "@/lib/feedback";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/feedback")({
  head: () => ({ meta: [{ title: `${t("fb.settings")} · Ket` }] }),
  component: FeedbackSettingsPage,
});

function FeedbackSettingsPage() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const projectQ = useOpQuery<FeedbackSettings>("feedback_settings.get", {
    project_id: project.id,
  });
  const envQ = useOpQuery<FeedbackSettings>("feedback_settings.get", {
    project_id: project.id,
    env_id: env.id,
  });
  if (!can(project, "feedback:read")) return <NoAccess />;
  const writable = can(project, "feedback:write");
  return (
    <SettingsPage
      title={t("fb.settings")}
      agentChange={{ type: "feedback_settings", op: "feedback_settings.*" }}
      actions={
        <Button
          variant="outline"
          render={<Link to="/$org/$project/$env/settings/widgets" params={params} />}
        >
          {t("widgets.edit_widget")}
        </Button>
      }
    >
      <Section
        title={t("fb.ai_triage_env", { env: env.name })}
        description={t("fb.ai_triage_body")}
      >
        <Loaded q={envQ} rows={5}>
          {(e) => (
            <OpSettings
              value={e.effective as Record<string, unknown>}
              update="feedback_settings.update"
              input={{ project_id: project.id, env_id: env.id }}
              canWrite={writable}
              fields={[
                {
                  name: "ai_triage",
                  label: t("fb.ai_triage_on"),
                  kind: "bool",
                  help: t("fb.ai_triage_help"),
                },
                {
                  name: "ai_triage_daily_cap",
                  label: t("fb.daily_cap"),
                  kind: "number",
                  min: 0,
                  max: 1_000_000,
                  step: 1,
                  help: t("fb.daily_cap_help"),
                },
                {
                  name: "cluster_threshold",
                  label: t("fb.cluster_threshold"),
                  kind: "number",
                  min: 0.5,
                  max: 0.99,
                  help: t("fb.cluster_threshold_help"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
      <Section title={t("fb.surveys")}>
        <Loaded q={projectQ}>
          {(p) => (
            <OpSettings
              value={p.effective as Record<string, unknown>}
              update="feedback_settings.update"
              input={{ project_id: project.id }}
              canWrite={writable}
              fields={[
                {
                  name: "survey_cooldown_days",
                  label: t("fb.cooldown"),
                  kind: "number",
                  min: 0,
                  max: 365,
                  step: 1,
                  help: t("fb.cooldown_help"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
    </SettingsPage>
  );
}
