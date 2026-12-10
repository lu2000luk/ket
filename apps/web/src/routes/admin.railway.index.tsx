// `/admin/railway` (27 §24, #575): Railway Overview: the "Running on Railway" banner and connect flow, the connection,
// budget, usage and cost, recommended settings, limits and detection. The OAuth callback lands here with `?railway=`.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { useEffect } from "react";
import { RailwayOverview } from "@/components/railway/overview";
import { RailwayPage } from "@/components/railway/parts";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/admin/railway/")({
  component: RailwayOverviewRoute,
  validateSearch: (s: Record<string, unknown>): { railway?: string; railway_error?: string } => ({
    ...(typeof s.railway === "string" ? { railway: s.railway } : {}),
    ...(typeof s.railway_error === "string" ? { railway_error: s.railway_error } : {}),
  }),
});

function RailwayOverviewRoute() {
  const { org } = Route.useRouteContext();
  const search = Route.useSearch();
  const navigate = useNavigate();
  useEffect(() => {
    if (!search.railway && !search.railway_error) return;
    if (search.railway === "connected") toast.success(t("rw.connected_toast"));
    else if (search.railway_error)
      toast.error(t("rw.oauth_failed", { code: search.railway_error }));
    void navigate({ to: "/admin/railway", search: {}, replace: true });
  }, [search.railway, search.railway_error, navigate]);
  return (
    <RailwayPage orgId={org.id} needsConnection={false}>
      {(s) => <RailwayOverview org={org} status={s} />}
    </RailwayPage>
  );
}
