// `/sso/:orgSlug` (08 §2.5, §9.3): the org's SSO sign-in link (an IdP-initiated bookmark, the "SSO required" gate).
// The server answers the start with a redirect to the identity provider; errors come back on /login?sso_error=.
import { createFileRoute } from "@tanstack/react-router";
import { useEffect } from "react";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Spinner } from "@/components/ui/spinner";
import { t } from "@/lib/i18n";
import { ssoStartUrl } from "@/lib/session";

export const Route = createFileRoute("/sso/$orgSlug")({
  validateSearch: (s: Record<string, unknown>): { next?: string } =>
    typeof s.next === "string" ? { next: s.next } : {},
  head: () => ({ meta: [{ title: `${t("sso_start.title")} · Ket` }] }),
  component: SsoStart,
});

function SsoStart() {
  const { orgSlug } = Route.useParams();
  const { next } = Route.useSearch();
  useEffect(() => {
    window.location.assign(ssoStartUrl(orgSlug, next ?? `/${orgSlug}`));
  }, [orgSlug, next]);

  return (
    <main className="flex min-h-screen items-center justify-center bg-muted/40 p-6">
      <Card className="w-full max-w-sm">
        <CardHeader>
          <CardTitle>
            <h1>{t("sso_start.title")}</h1>
          </CardTitle>
        </CardHeader>
        <CardPanel className="flex items-center gap-3 text-muted-foreground">
          <Spinner aria-hidden />
          <span role="status">{t("sso_start.redirecting")}</span>
        </CardPanel>
      </Card>
    </main>
  );
}
