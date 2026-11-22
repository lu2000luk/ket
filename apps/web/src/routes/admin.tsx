// `/admin/*` (08 §2.5 Instance admin, §9.4): for members with `instance:admin` (org owner or admin; one owner per
// install). The admin Ops are org-scoped for audit, so the pages act in the first org that grants it.
import { createFileRoute, notFound, Outlet } from "@tanstack/react-router";
import { Activity, ListOrdered, Server, SlidersHorizontal } from "lucide-react";
import { AppShell, NavLink } from "@/components/shell/app-shell";
import { requireMe } from "@/lib/guards";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/admin")({
  beforeLoad: async ({ context, location }) => {
    const me = await requireMe(context, location.href);
    const org = me.orgs.find((o) => can(o, "instance:admin"));
    // the same answer as a missing page, like a foreign org slug
    if (!org) throw notFound();
    return { me, org };
  },
  head: () => ({ meta: [{ title: `${t("admin.title")} · Ket` }] }),
  component: AdminLayout,
});

function AdminLayout() {
  const { me, org } = Route.useRouteContext();
  return (
    <AppShell
      scope={{ me, org }}
      sidebar={
        <div className="flex flex-col gap-0.5">
          <h2 className="px-2 pb-1 font-medium text-muted-foreground text-xs">
            {t("admin.title")}
          </h2>
          <NavLink href="/admin" exact icon={<Server aria-hidden />}>
            {t("admin.nodes")}
          </NavLink>
          <NavLink href="/admin/health" icon={<Activity aria-hidden />}>
            {t("admin.health")}
          </NavLink>
          <NavLink href="/admin/queues" icon={<ListOrdered aria-hidden />}>
            {t("admin.queues")}
          </NavLink>
          <NavLink href="/admin/settings" icon={<SlidersHorizontal aria-hidden />}>
            {t("admin.settings")}
          </NavLink>
        </div>
      }
    >
      <Outlet />
    </AppShell>
  );
}
