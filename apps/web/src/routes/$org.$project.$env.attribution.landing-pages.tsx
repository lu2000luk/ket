// Landing pages (08 `/attribution/landing-pages`, 02 §7.12): the first page of each session with its traffic, bounce
// rate and, for a goal event, how many of those sessions converted.
import { createFileRoute } from "@tanstack/react-router";
import { PanelTop } from "lucide-react";
import { fmtRatio } from "@/components/charts/format";
import { type Column, DataGrid } from "@/components/data-grid";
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

export const Route = createFileRoute("/$org/$project/$env/attribution/landing-pages")({
  head: () => ({ meta: [{ title: `${t("mk.landing_pages")} · Ket` }] }),
  validateSearch: parseAttrSearch,
  component: LandingPagesPage,
});

interface Row {
  page: string;
  channel: string | null;
  sessions: number;
  visitors: number;
  bounce_rate: number | null;
  converting_sessions: number;
  conversion_rate: number | null;
}

const pct = (v: number | null) => (v == null ? "—" : fmtRatio(v));

function LandingPagesPage() {
  const { org, project, env } = useScope();
  const search = Route.useSearch();
  const q = useOpQuery<{ rows: Row[]; timezone: string }>(
    "landing_pages.report",
    { env_id: env.id, ...reportInput(search, project.timezone) },
    { enabled: can(project, "insights:read") },
  );
  if (!can(project, "insights:read")) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const goal = !!search.goal;
  const columns: Column<Row>[] = [
    {
      id: "page",
      header: t("mk.page"),
      title: (r) => r.page,
      cell: (r) => <span className="truncate font-mono text-meta">{r.page}</span>,
    },
    { id: "channel", header: t("mk.channel"), hideable: true, cell: (r) => r.channel ?? "—" },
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
    { id: "bounce", header: t("mk.bounce_rate"), numeric: true, cell: (r) => pct(r.bounce_rate) },
    ...(goal
      ? ([
          {
            id: "conv",
            header: t("mk.converting_sessions"),
            numeric: true,
            cell: (r) => formatNumber(r.converting_sessions),
          },
          {
            id: "rate",
            header: t("mk.conversion_rate"),
            numeric: true,
            cell: (r) => pct(r.conversion_rate),
          },
        ] as Column<Row>[])
      : []),
  ];
  return (
    <Page>
      <PageHeader
        title={t("mk.attribution")}
        tabs={attributionTabs(base, can(project, "ad_spend:read"))}
      />
      <AttrControls search={search} model="none" />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-landing-pages"
          label={t("mk.landing_pages")}
          columns={columns}
          rows={q.data?.rows}
          rowKey={(r) => `${r.page}-${r.channel}`}
          loading={q.isPending}
          empty={<EmptyState icon={<PanelTop aria-hidden />} title={t("mk.no_landing_pages")} />}
        />
      )}
    </Page>
  );
}
