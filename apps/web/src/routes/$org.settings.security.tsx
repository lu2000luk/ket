// `/:org/settings/security` (08 §2.5 Org, §2.8, #126): require two-factor sign-in of the org's members, with how many
// still lack it; whether SSO is enforced (set on the SSO page).
import type { Schemas } from "@ket/api";
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { Facts, Loaded, OpSettings, Section, SettingsPage } from "@/components/settings/kit";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/security")({ component: OrgSecurity });

type Security = Schemas["OrgSecurity"];

function OrgSecurity() {
  const { org } = Route.useRouteContext();
  const qc = useQueryClient();
  const q = useOpQuery<Security>("org_security.get", { org_id: org.id });
  return (
    <SettingsPage title={t("org_security.title")}>
      <Section variant="flush">
        <Loaded q={q}>
          {(s) => (
            <>
              <OpSettings
                value={s as Record<string, unknown>}
                update="org_security.update"
                input={{ org_id: org.id }}
                canWrite={can(org, "members:admin")}
                // the shell's org gates come from /me
                onSaved={() => void qc.refetchQueries({ queryKey: ["me"] })}
                fields={[
                  {
                    name: "require_2fa",
                    label: t("org_security.require_2fa"),
                    kind: "bool",
                    help: t("org_security.require_2fa_help"),
                  },
                ]}
              />
              <div className="border-t p-4">
                <Facts
                  items={[
                    [
                      t("tfa.title"),
                      (s.members_without_2fa ?? 0) === 0
                        ? t("org_security.all_have")
                        : t("org_security.members_without", {
                            n: s.members_without_2fa ?? 0,
                            total: s.members ?? 0,
                          }),
                    ],
                    [
                      t("nav.sso"),
                      <Link
                        key="sso"
                        className="underline underline-offset-4"
                        to="/$org/settings/sso"
                        params={{ org: org.slug }}
                      >
                        {s.sso_enforced ? t("org_security.sso_enforced") : t("sso.not_enforced")}
                      </Link>,
                    ],
                  ]}
                />
              </div>
            </>
          )}
        </Loaded>
      </Section>
    </SettingsPage>
  );
}
