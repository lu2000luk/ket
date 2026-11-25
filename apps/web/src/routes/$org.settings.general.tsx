// `/:org/settings/general` (08 §2.5 Org): name and slug (orgs.get / orgs.update). A slug change moves every URL.
import type { Schemas } from "@ket/api";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import {
  Facts,
  Loaded,
  Section,
  SettingsForm,
  SettingsPage,
  useSave,
  when,
} from "@/components/settings/kit";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/general")({ component: OrgGeneral });

function OrgGeneral() {
  const { org } = Route.useRouteContext();
  const navigate = useNavigate();
  const q = useOpQuery<Schemas["Org"]>("orgs.get", { org_id: org.id });
  const save = useSave<Schemas["Org"]>("orgs.update", (o) => {
    if (o.slug && o.slug !== org.slug) void navigate({ href: `/${o.slug}/settings/general` });
  });
  const admin = can(org, "projects:admin");
  return (
    <SettingsPage title={t("settings.org_general")} description={t("settings.org_body")}>
      <Section title={t("settings.org")}>
        <Loaded q={q}>
          {(o) => (
            <SettingsForm
              key={JSON.stringify(o)}
              value={o}
              disabled={!admin}
              hint={admin ? t("settings.org_save_hint") : t("settings.read_only_admin")}
              pending={save.isPending}
              fields={[
                { name: "name", label: t("settings.name"), kind: "text", required: true },
                {
                  name: "slug",
                  label: t("settings.slug"),
                  kind: "text",
                  required: true,
                  help: t("settings.org_slug_help"),
                },
              ]}
              onSave={(c) => save.mutate({ org_id: org.id, ...c })}
            />
          )}
        </Loaded>
      </Section>
      <Section title={t("settings.about")}>
        <Facts
          items={[
            [t("settings.org_id"), org.id, true],
            [t("settings.projects_count"), org.projects.length],
            [t("settings.created"), when(q.data?.inserted_at)],
          ]}
        />
      </Section>
    </SettingsPage>
  );
}
