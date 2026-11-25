import { createFileRoute, notFound, Outlet, useMatch } from "@tanstack/react-router";
import {
  FolderGit2,
  KeyRound,
  PlugZap,
  ScrollText,
  Server,
  SlidersHorizontal,
  UsersRound,
  Webhook,
} from "lucide-react";
import { AppShell, NavLink } from "@/components/shell/app-shell";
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
      <div className="flex flex-col gap-0.5">
        <h2 className="px-2 pb-1 font-medium text-muted-foreground text-xs">
          {t("switcher.projects")}
        </h2>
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
      </div>
      {(can(org, "projects:read") ||
        can(org, "pipelines:read") ||
        can(org, "keys:read") ||
        can(org, "audit:read")) && (
        <div className="flex flex-col gap-0.5">
          <h2 className="px-2 pb-1 font-medium text-muted-foreground text-xs">
            {t("nav.settings")}
          </h2>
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
          {can(org, "keys:read") && (
            <NavLink href={`/${org.slug}/settings/api-keys`} icon={<KeyRound aria-hidden />}>
              {t("nav.api_keys")}
            </NavLink>
          )}
          <NavLink href={`/${org.slug}/settings/mcp`} icon={<PlugZap aria-hidden />}>
            {t("nav.mcp")}
          </NavLink>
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
        </div>
      )}
    </>
  );
}
