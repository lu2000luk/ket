// `/settings/automation` (P+E): script success sampling (script_settings, E), script egress allow/deny lists
// (script_egress, P) and connector model queries (connector_settings, P).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { Loaded, OpSettings, Section, SettingsPage } from "@/components/settings/kit";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/automation")({
  component: AutomationSettings,
});

function AutomationSettings() {
  const { project, env } = Route.useRouteContext();
  const scripts = useOpQuery<Schemas["ScriptSettings"]>("script_settings.get", { env_id: env.id });
  const egress = useOpQuery<Schemas["ScriptEgressSettings"]>("script_egress.get", {
    project_id: project.id,
  });
  const connectors = useOpQuery<Schemas["ConnectorSettings"]>(
    "connector_settings.get",
    { project_id: project.id },
    { enabled: can(project, "connectors:read") },
  );
  return (
    <SettingsPage title={t("nav.automation_settings")} description={t("settings.automation_body")}>
      <Section title={t("settings.script_logging")} description={t("settings.script_logging_body")}>
        <Loaded q={scripts}>
          {(s) => (
            <OpSettings
              value={s}
              update="script_settings.update"
              input={{ env_id: env.id }}
              canWrite={can(project, "scripts:deploy")}
              fields={[
                {
                  name: "capture_ok_rate",
                  label: t("settings.capture_ok_rate"),
                  kind: "number",
                  min: 0,
                  max: 1,
                  nullable: true,
                  help: t("settings.capture_ok_rate_help"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
      <Section title={t("settings.egress")} description={t("settings.egress_body")}>
        <Loaded q={egress}>
          {(s) => (
            <OpSettings
              value={s}
              update="script_egress.update"
              input={{ project_id: project.id }}
              canWrite={can(project, "scripts:admin")}
              fields={[
                { name: "block_private_network", label: t("settings.block_private"), kind: "bool" },
                {
                  name: "allow_hosts",
                  label: t("settings.allow_hosts"),
                  kind: "lines",
                  help: t("settings.hosts_help"),
                },
                {
                  name: "deny_hosts",
                  label: t("settings.deny_hosts"),
                  kind: "lines",
                  help: t("settings.hosts_help"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
      {can(project, "connectors:read") && (
        <Section title={t("nav.connectors")} description={t("settings.connectors_body")}>
          <Loaded q={connectors}>
            {(s) => (
              <OpSettings
                value={s}
                update="connector_settings.update"
                input={{ project_id: project.id }}
                canWrite={can(project, "connectors:admin")}
                fields={[
                  {
                    name: "model_queries",
                    label: t("settings.model_queries"),
                    kind: "bool",
                    help: t("settings.model_queries_help"),
                  },
                ]}
              />
            )}
          </Loaded>
        </Section>
      )}
    </SettingsPage>
  );
}
