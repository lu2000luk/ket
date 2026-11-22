import { createFileRoute, Outlet } from "@tanstack/react-router";
import { KeyRound, Palette, ShieldCheck, UserRound } from "lucide-react";
import { AppShell, NavLink } from "@/components/shell/app-shell";
import { requireMe } from "@/lib/guards";
import { t } from "@/lib/i18n";

// `/account/*` (08 §2.5 Global rows). Notifications arrive with their backend.
export const Route = createFileRoute("/account")({
  beforeLoad: async ({ context, location }) => ({ me: await requireMe(context, location.href) }),
  head: () => ({ meta: [{ title: `${t("account.title")} · Ket` }] }),
  component: AccountLayout,
});

function AccountLayout() {
  const { me } = Route.useRouteContext();
  return (
    <AppShell
      scope={{ me }}
      sidebar={
        <div className="flex flex-col gap-0.5">
          <h2 className="px-2 pb-1 font-medium text-muted-foreground text-xs">
            {t("account.title")}
          </h2>
          <NavLink href="/account/profile" icon={<UserRound aria-hidden />}>
            {t("account.profile")}
          </NavLink>
          <NavLink href="/account/security" icon={<ShieldCheck aria-hidden />}>
            {t("account.security")}
          </NavLink>
          <NavLink href="/account/tokens" icon={<KeyRound aria-hidden />}>
            {t("account.tokens")}
          </NavLink>
          <NavLink href="/account/appearance" icon={<Palette aria-hidden />}>
            {t("account.appearance")}
          </NavLink>
        </div>
      }
    >
      <div className="mx-auto flex max-w-3xl flex-col gap-6 p-6">
        <Outlet />
      </div>
    </AppShell>
  );
}
