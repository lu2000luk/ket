// `/:org/settings/api-keys` (08 §2.5 Org rows, R-19, #146): the org's service account tokens, secret and public keys
// with the grant matrix, rotation with grace, usage by Op/surface/IP and audit.

import { createFileRoute } from "@tanstack/react-router";
import { KeysManager } from "@/components/keys/keys-manager";
import { Page, PageHeader } from "@/components/page";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/settings/api-keys")({
  head: () => ({ meta: [{ title: `${t("keys.title")} · Ket` }] }),
  component: ApiKeys,
});

function ApiKeys() {
  const { me, org } = Route.useRouteContext();
  return (
    <Page>
      <PageHeader title={t("keys.title")} description={t("keys.intro")} />
      {can(org, "keys:read") ? (
        <KeysManager
          scope={{ mode: "org", org, memberId: me.member.id, canWrite: can(org, "keys:write") }}
        />
      ) : (
        <NoAccess description={t("keys.no_access")} />
      )}
    </Page>
  );
}
