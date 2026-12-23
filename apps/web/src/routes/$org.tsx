import { createFileRoute, Link, notFound, Outlet, useMatch } from "@tanstack/react-router";
import {
  Cable,
  DatabaseBackup,
  FolderGit2,
  KeyRound,
  LockKeyhole,
  Network,
  PlugZap,
  ScrollText,
  Server,
  Share2,
  ShieldCheck,
  SlidersHorizontal,
  UsersRound,
  Webhook,
} from "lucide-react";
import { AppShell, NavGroup, NavLink } from "@/components/shell/app-shell";
import { EmptyState } from "@/components/states";
import { Button } from "@/components/ui/button";
import { requireMe } from "@/lib/guards";
import { t } from "@/lib/i18n";
import { defaultEnv, RESERVED } from "@/lib/paths";
import { can, type Me, type MeOrg, ssoStartUrl } from "@/lib/session";

export const Route = createFileRoute("/$org")({
  beforeLoad: async ({ context, params, location }) => {
    if (RESERVED.has(params.org)) throw notFound();
    const me = await requireMe(context, location.href);
    const org = me.orgs.find((o) => o.slug === params.org);
    // not a member: the same answer as a missing org, so slugs do not leak
    if (!org) throw notFound();
    return { me, org };
  },
  head: ({ match }) => ({ meta: [{ title: `${match.context.org?.name ?? ""} · Ket` }] }),
  component: OrgLayout,
});

/** Org-level pages get the org chrome; project/env pages bring their own. */
function OrgLayout() {
  const { me, org } = Route.useRouteContext();
  const inProject = useMatch({ from: "/$org/$project", shouldThrow: false });
  const gate = me.org_gates?.[org.slug];
  if (gate)
    return (
      <AppShell scope={{ me, org }} sidebar={<OrgNav org={org} />}>
        <OrgGate gate={gate} org={org} />
      </AppShell>
    );
  if (inProject) return <Outlet />;
  return (
    <AppShell scope={{ me, org }} sidebar={<OrgNav org={org} />}>
      <Outlet />
    </AppShell>
  );
}

/** The org refuses this session until it signs in with SSO or the member turns 2FA on (08 §2.8, §9.3). */
function OrgGate({ gate, org }: { gate: NonNullable<Me["org_gates"]>[string]; org: MeOrg }) {
  return (
    <div className="flex flex-1 items-center justify-center p-6">
      {gate === "sso_required" ? (
        <EmptyState
          icon={<LockKeyhole aria-hidden />}
          title={t("gate.sso_title", { org: org.name })}
          description={t("gate.sso_body")}
          action={
            <Button render={<a href={ssoStartUrl(org.slug, window.location.pathname)} />}>
              {t("login.sso")}
            </Button>
          }
        />
      ) : (
        <EmptyState
          icon={<ShieldCheck aria-hidden />}
          title={t("gate.two_factor_title", { org: org.name })}
          description={t("gate.two_factor_body")}
          action={
            <Button render={<Link to="/account/security" />}>{t("gate.two_factor_action")}</Button>
          }
        />
      )}
    </div>
  );
}

function OrgNav({ org }: { org: MeOrg }) {
  return (
    <>
      <NavGroup label={t("switcher.projects")}>
        {org.projects.map((p) => {
          const e = defaultEnv(org, p);
          return (
            <NavLink
              key={p.id}
              href={e ? `/${org.slug}/${p.slug}/${e.slug}` : `/${org.slug}/${p.slug}`}
              icon={<FolderGit2 aria-hidden />}
            >
              {p.name}
            </NavLink>
          );
        })}
      </NavGroup>
      {(can(org, "projects:read") ||
        can(org, "pipelines:read") ||
        can(org, "integrations:read") ||
        can(org, "keys:read") ||
        can(org, "dashboards:share") ||
        can(org, "backups:read") ||
        can(org, "audit:read")) && (
        <NavGroup label={t("nav.settings")}>
          {can(org, "projects:read") && (
            <NavLink
              href={`/${org.slug}/settings/general`}
              icon={<SlidersHorizontal aria-hidden />}
            >
              {t("nav.org_general")}
            </NavLink>
          )}
          {can(org, "members:read") && (
            <NavLink href={`/${org.slug}/settings/members`} icon={<UsersRound aria-hidden />}>
              {t("settings.members")}
            </NavLink>
          )}
          {can(org, "members:read") && (
            <NavLink href={`/${org.slug}/settings/security`} icon={<ShieldCheck aria-hidden />}>
              {t("nav.org_security")}
            </NavLink>
          )}
          {can(org, "members:read") && (
            <NavLink href={`/${org.slug}/settings/sso`} icon={<LockKeyhole aria-hidden />}>
              {t("nav.sso")}
            </NavLink>
          )}
          {can(org, "pipelines:read") && (
            <NavLink href={`/${org.slug}/settings/webhooks`} icon={<Webhook aria-hidden />}>
              {t("nav.webhooks")}
            </NavLink>
          )}
          {can(org, "integrations:read") && (
            <NavLink href={`/${org.slug}/settings/integrations`} icon={<Cable aria-hidden />}>
              {t("nav.integrations")}
            </NavLink>
          )}
          {can(org, "keys:read") && (
            <NavLink href={`/${org.slug}/settings/api-keys`} icon={<KeyRound aria-hidden />}>
              {t("nav.api_keys")}
            </NavLink>
          )}
          <NavLink href={`/${org.slug}/settings/mcp`} icon={<PlugZap aria-hidden />}>
            {t("nav.mcp")}
          </NavLink>
          {can(org, "dashboards:share") && (
            <NavLink href={`/${org.slug}/settings/shares`} icon={<Share2 aria-hidden />}>
              {t("share.settings_title")}
            </NavLink>
          )}
          {can(org, "shares:read") && (
            <NavLink href={`/${org.slug}/settings/ket-shares`} icon={<Network aria-hidden />}>
              {t("nav.ket_shares")}
            </NavLink>
          )}
          {can(org, "backups:read") && (
            <NavLink href={`/${org.slug}/settings/backups`} icon={<DatabaseBackup aria-hidden />}>
              {t("nav.backups")}
            </NavLink>
          )}
          {can(org, "audit:read") && (
            <NavLink href={`/${org.slug}/settings/audit`} icon={<ScrollText aria-hidden />}>
              {t("audit.title")}
            </NavLink>
          )}
          {can(org, "instance:admin") && (
            <NavLink href="/admin" icon={<Server aria-hidden />}>
              {t("admin.title")}
            </NavLink>
          )}
        </NavGroup>
      )}
    </>
  );
}
