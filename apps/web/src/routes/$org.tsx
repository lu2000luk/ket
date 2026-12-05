import { createFileRoute, notFound, Outlet, useMatch } from "@tanstack/react-router";
import {
  Cable,
  DatabaseBackup,
  FolderGit2,
  KeyRound,
  PlugZap,
  ScrollText,
  Server,
  Share2,
  SlidersHorizontal,
  UsersRound,
  Webhook,
} from "lucide-react";
import { AppShell, NavGroup, NavLink } from "@/components/shell/app-shell";
import { requireMe } from "@/lib/guards";
import { t } from "@/lib/i18n";
import { defaultEnv, RESERVED } from "@/lib/paths";
import { can, type MeOrg } from "@/lib/session";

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
  if (inProject) return <Outlet />;
  return (
    <AppShell scope={{ me, org }} sidebar={<OrgNav org={org} />}>
      <Outlet />
    </AppShell>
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
