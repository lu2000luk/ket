// `/:org/settings/general` (08 §2.5 Org): name and slug (orgs.get / orgs.update). A slug change moves every URL.
import type { Schemas } from "@ket/api";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Loaded, Section, SettingsForm, SettingsPage, useSave } from "@/components/settings/kit";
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
  return (
    <SettingsPage title={t("settings.org_general")} description={org.name}>
      <Section title={t("settings.org")} description={t("settings.org_body")}>
        <Loaded q={q}>
          {(o) => (
            <SettingsForm
              key={JSON.stringify(o)}
              value={o}
              disabled={!can(org, "projects:admin")}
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
    </SettingsPage>
  );
}
