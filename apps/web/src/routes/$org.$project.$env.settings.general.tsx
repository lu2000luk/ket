// `/settings/general` (08 §2.5, P): project name and timezone (projects.get / projects.update).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { Facts, Loaded, OpSettings, Section, SettingsPage } from "@/components/settings/kit";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/general")({
  component: ProjectGeneral,
});

const zones = (): string[] => {
  try {
    return Intl.supportedValuesOf("timeZone");
  } catch {
    return ["UTC"];
  }
};

function ProjectGeneral() {
  const { project } = Route.useRouteContext();
  const q = useOpQuery<Schemas["Project"]>("projects.get", { project_id: project.id });
  const tz = ["UTC", ...zones().filter((z) => z !== "UTC")].map((z) => ({ value: z, label: z }));
  return (
    <SettingsPage title={t("settings.project_general")} description={t("settings.project_body")}>
      <Section title={t("settings.project")}>
        <Loaded q={q}>
          {(p) => (
            <OpSettings
              value={p}
              update="projects.update"
              input={{ project_id: project.id }}
              canWrite={can(project, "projects:admin")}
              fields={[
                { name: "name", label: t("settings.name"), kind: "text", required: true },
                {
                  name: "timezone",
                  label: t("settings.timezone"),
                  kind: "select",
                  options: tz,
                  help: t("settings.timezone_help"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
      <Section title={t("settings.about")}>
        <Facts
          items={[
            [t("settings.project_id"), project.id, true],
            [t("settings.slug"), project.slug, true],
            [t("nav.environments"), project.environments.map((e) => e.name).join(", ")],
          ]}
        />
        <p className="mt-3 text-meta text-muted-foreground">
          {t("settings.slug_fixed", { slug: project.slug })}
        </p>
      </Section>
    </SettingsPage>
  );
}
