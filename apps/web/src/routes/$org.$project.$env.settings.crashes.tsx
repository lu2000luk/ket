// `/settings/crashes` (E): crash attachment and minidump size limits (crash_settings.get / crash_settings.update).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { Loaded, OpSettings, Section, SettingsPage } from "@/components/settings/kit";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/crashes")({
  component: CrashSettings,
});

function CrashSettings() {
  const { project, env } = Route.useRouteContext();
  const q = useOpQuery<Schemas["CrashSettings"]>("crash_settings.get", { env_id: env.id });
  return (
    <SettingsPage title={t("nav.crash_settings")} description={t("settings.crashes_body")}>
      <Section title={t("settings.limits")}>
        <Loaded q={q}>
          {(s) => (
            <OpSettings
              value={s}
              update="crash_settings.update"
              input={{ env_id: env.id }}
              canWrite={can(project, "crashes:admin")}
              fields={[
                {
                  name: "attachment_max_bytes",
                  label: t("settings.attachment_max"),
                  kind: "number",
                  min: 0,
                  help: t("settings.zero_drops"),
                },
                {
                  name: "minidump_max_bytes",
                  label: t("settings.minidump_max"),
                  kind: "number",
                  min: 0,
                  help: t("settings.zero_drops"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
    </SettingsPage>
  );
}
