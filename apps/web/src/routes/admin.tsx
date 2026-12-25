// `/admin/*` (08 §2.5 Instance admin, §9.4): for members with `instance:admin` (org owner or admin; one owner per
// install). The admin Ops are org-scoped for audit, so the pages act in the first org that grants it.
import { createFileRoute, notFound, Outlet } from "@tanstack/react-router";
import {
  Activity,
  BookOpen,
  ChartNoAxesGantt,
  DatabaseBackup,
  ListOrdered,
  Network,
  Server,
  Siren,
  SlidersHorizontal,
  TrainFront,
} from "lucide-react";
import { useMemo } from "react";
import { useRailwayStatus } from "@/components/railway/parts";
import { AppShell, NavGroup, NavLink } from "@/components/shell/app-shell";
import { requireMe } from "@/lib/guards";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { useRemembered } from "@/lib/sidebar";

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
  // Railway shows only where it applies: detected, or connected from elsewhere
  const railway = useRailwayStatus(org.id).data;
  const [onRailway] = useRemembered(
    "railway",
    useMemo(() => railway && [!!(railway.detected || railway.connection)], [railway]),
  );
  return (
    <AppShell
      scope={{ me, org }}
      sidebar={
        <NavGroup label={t("admin.title")}>
          <NavLink href="/admin" exact icon={<Server aria-hidden />}>
            {t("admin.nodes")}
          </NavLink>
          <NavLink href="/admin/health" icon={<Activity aria-hidden />}>
            {t("admin.health")}
          </NavLink>
          <NavLink href="/admin/alerts" icon={<Siren aria-hidden />}>
            {t("admin.alerts")}
          </NavLink>
          <NavLink href="/admin/queues" icon={<ListOrdered aria-hidden />}>
            {t("admin.queues")}
          </NavLink>
          <NavLink href="/admin/requests" icon={<ChartNoAxesGantt aria-hidden />}>
            {t("admin.requests")}
          </NavLink>
          <NavLink href="/admin/network" icon={<Network aria-hidden />}>
            {t("admin.network")}
          </NavLink>
          {onRailway && (
            <NavLink href="/admin/railway" icon={<TrainFront aria-hidden />}>
              {t("rw.title")}
            </NavLink>
          )}
          <NavLink href="/admin/backups" icon={<DatabaseBackup aria-hidden />}>
            {t("nav.backups")}
          </NavLink>
          <NavLink href="/admin/docs" icon={<BookOpen aria-hidden />}>
            {t("docs.title")}
          </NavLink>
          <NavLink href="/admin/settings" icon={<SlidersHorizontal aria-hidden />}>
            {t("admin.settings")}
          </NavLink>
        </NavGroup>
      }
    >
      <Outlet />
    </AppShell>
  );
}
