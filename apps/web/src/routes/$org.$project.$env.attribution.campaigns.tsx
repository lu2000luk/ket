// Campaigns (08 `/attribution/campaigns`, 02 §7.12): each UTM campaign's sessions, visitors, bounce rate, conversions
// of the goal event and revenue under the chosen model.
import { createFileRoute } from "@tanstack/react-router";
import { Megaphone } from "lucide-react";
import { fmtRatio } from "@/components/charts/format";
import { type Column, DataGrid } from "@/components/data-grid";
import { roas } from "@/components/marketing/ad-spend";
import {
  AttrControls,
  attributionTabs,
  parseAttrSearch,
  reportInput,
} from "@/components/marketing/attribution";
import { useScope } from "@/components/marketing/shared";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/attribution/campaigns")({
  head: () => ({ meta: [{ title: `${t("mk.campaigns")} · Ket` }] }),
  validateSearch: parseAttrSearch,
  component: CampaignsPage,
});

interface Row {
  campaign: string | null;
  channel: string | null;
  sessions: number;
  visitors: number;
  bounce_rate: number | null;
  conversions: number;
  converting_sessions: number;
  conversion_rate: number | null;
  revenue: number;
  /** with ad spend for the campaign (22 §10.4): on its first row */
  spend?: number;
  cost_per_conversion?: number | null;
  roas?: number | null;
}

const pct = (v: number | null) => (v == null ? "—" : fmtRatio(v));

function CampaignsPage() {
  const { org, project, env } = useScope();
  const search = Route.useSearch();
  const q = useOpQuery<{ rows: Row[]; timezone: string }>(
    "campaigns.report",
    {
      env_id: env.id,
      ...reportInput(search, project.timezone),
      model: search.model ?? "last_non_direct",
    },
    { enabled: can(project, "insights:read") },
  );
  if (!can(project, "insights:read")) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const goal = !!search.goal;
  const columns: Column<Row>[] = [
    {
      id: "campaign",
      header: t("mk.campaign"),
      title: (r) => r.campaign ?? "",
      cell: (r) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{r.campaign ?? t("mk.no_campaign")}</span>
          <span className="truncate text-meta text-muted-foreground">{r.channel ?? "—"}</span>
        </span>
      ),
    },
    {
      id: "sessions",
      header: t("mk.sessions"),
      numeric: true,
      cell: (r) => formatNumber(r.sessions),
    },
    {
      id: "visitors",
      header: t("mk.visitors"),
      numeric: true,
      hideable: true,
      cell: (r) => formatNumber(r.visitors),
    },
    {
      id: "bounce",
      header: t("mk.bounce_rate"),
      numeric: true,
      hideable: true,
      cell: (r) => pct(r.bounce_rate),
    },
    ...(goal
      ? ([
          {
            id: "conv",
            header: t("mk.conversions"),
            numeric: true,
            cell: (r) => formatNumber(r.conversions),
          },
          {
            id: "rate",
            header: t("mk.conversion_rate"),
            numeric: true,
            cell: (r) => pct(r.conversion_rate),
          },
          {
            id: "revenue",
            header: t("mk.revenue"),
            numeric: true,
            hideable: true,
            cell: (r) => formatNumber(r.revenue),
          },
        ] as Column<Row>[])
      : []),
    ...(q.data?.rows.some((r) => r.spend != null)
      ? ([
          {
            id: "spend",
            header: t("mk.kpi_spend"),
            numeric: true,
            cell: (r) => (r.spend == null ? "—" : formatNumber(r.spend)),
          },
          ...(goal
            ? [
                {
                  id: "cpa",
                  header: t("mk.cost_per_conversion"),
                  numeric: true,
                  hideable: true,
                  cell: (r: Row) =>
                    r.cost_per_conversion == null ? "—" : formatNumber(r.cost_per_conversion),
                },
                {
                  id: "roas",
                  header: t("mk.kpi_roas"),
                  numeric: true,
                  cell: (r: Row) => roas(r.roas),
                },
              ]
            : []),
        ] as Column<Row>[])
      : []),
  ];
  return (
    <Page>
      <PageHeader
        title={t("mk.attribution")}
        tabs={attributionTabs(base, can(project, "ad_spend:read"))}
      />
      <AttrControls search={search} model={goal ? "single" : "none"} />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-campaigns"
          lines={2}
          label={t("mk.campaigns")}
          columns={columns}
          rows={q.data?.rows}
          rowKey={(r) => `${r.channel}-${r.campaign}`}
          loading={q.isPending}
          empty={<EmptyState icon={<Megaphone aria-hidden />} title={t("mk.no_campaigns")} />}
        />
      )}
    </Page>
  );
}
