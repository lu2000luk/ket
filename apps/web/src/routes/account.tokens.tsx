// `/account/tokens` (08 §2.5 Global rows, #146): the member's personal access tokens per org, with the same grant
// editor as the org's API keys (a pat acts as the member's roles ∩ its grants, expires within a year).

import { createFileRoute } from "@tanstack/react-router";
import { KeysManager } from "@/components/keys/keys-manager";
import { Page, PageHeader, Section } from "@/components/page";
import { EmptyState, NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/account/tokens")({ component: Tokens });

function Tokens() {
  const { me } = Route.useRouteContext();
  return (
    <Page width="reading" className="gap-8">
      <PageHeader title={t("keys.tokens_title")} description={t("keys.tokens_intro")} />
      {me.orgs.length === 0 && <EmptyState title={t("keys.no_orgs")} />}
      {me.orgs.map((org) => (
        <Section key={org.id} title={org.name}>
          {can(org, "keys:read") ? (
            <KeysManager
              scope={{
                mode: "account",
                org,
                memberId: me.member.id,
                canWrite: can(org, "keys:write"),
              }}
            />
          ) : (
            <NoAccess description={t("keys.tokens_no_access")} />
          )}
        </Section>
      ))}
    </Page>
  );
}
