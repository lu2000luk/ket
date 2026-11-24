// `/account/tokens` (08 §2.5 Global rows, #146): the member's personal access tokens per org, with the same grant
// editor as the org's API keys (a pat acts as the member's roles ∩ its grants, expires within a year).

import { createFileRoute } from "@tanstack/react-router";
import { KeysManager } from "@/components/keys/keys-manager";
import { PageHeader } from "@/components/page";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/account/tokens")({ component: Tokens });

function Tokens() {
  const { me } = Route.useRouteContext();
  return (
    <>
      <PageHeader title={t("keys.tokens_title")} description={t("keys.tokens_intro")} />
      {me.orgs.length === 0 && <p className="text-muted-foreground text-sm">{t("keys.no_orgs")}</p>}
      {me.orgs.map((org) => (
        <Card key={org.id}>
          <CardHeader>
            <CardTitle>{org.name}</CardTitle>
            {!can(org, "keys:read") && (
              <CardDescription>{t("keys.tokens_no_access")}</CardDescription>
            )}
          </CardHeader>
          {can(org, "keys:read") && (
            <CardPanel>
              <KeysManager
                scope={{
                  mode: "account",
                  org,
                  memberId: me.member.id,
                  canWrite: can(org, "keys:write"),
                }}
              />
            </CardPanel>
          )}
        </Card>
      ))}
    </>
  );
}
