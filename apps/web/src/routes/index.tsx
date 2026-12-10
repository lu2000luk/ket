import { createFileRoute, Link, redirect } from "@tanstack/react-router";
import { Building2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Empty,
  EmptyContent,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { requireMe } from "@/lib/guards";
import { t } from "@/lib/i18n";
import { homePath } from "@/lib/paths";

export const Route = createFileRoute("/")({
  beforeLoad: async ({ context, location }) => {
    const me = await requireMe(context, location.href);
    // Sign in with Railway returns to "/?railway=connected" or "/?railway_error=<code>": its page shows the outcome
    const q = new URLSearchParams(location.searchStr);
    const railway = q.get("railway") ?? undefined;
    const railway_error = q.get("railway_error") ?? undefined;
    if (railway || railway_error)
      throw redirect({ to: "/admin/railway", search: { railway, railway_error } });
    const home = homePath(me.orgs);
    if (home) throw redirect({ href: home });
  },
  component: NoOrgs,
});

function NoOrgs() {
  return (
    <main className="flex min-h-screen items-center justify-center">
      <Empty>
        <EmptyHeader>
          <EmptyMedia variant="icon">
            <Building2 aria-hidden />
          </EmptyMedia>
          <EmptyTitle role="heading" aria-level={1}>
            {t("home.no_orgs")}
          </EmptyTitle>
          <EmptyDescription>{t("home.no_orgs_body")}</EmptyDescription>
        </EmptyHeader>
        <EmptyContent>
          <Button variant="outline" render={<Link to="/account/profile" />}>
            {t("account.title")}
          </Button>
        </EmptyContent>
      </Empty>
    </main>
  );
}
