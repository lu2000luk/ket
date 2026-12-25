// Attribution (08 `/attribution`, 02 §7.12): conversions and revenue of a goal event credited to channels, campaigns
// or sources under the first-touch, last-touch and last-non-direct models side by side.
import { createFileRoute } from "@tanstack/react-router";
import { Target } from "lucide-react";
import { Bars } from "@/components/charts/bars";
import { ChartFrame } from "@/components/charts/chart-frame";
import { fmtRatio } from "@/components/charts/format";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  AttrControls,
  attributionTabs,
  MODELS,
  parseAttrSearch,
  reportInput,
} from "@/components/marketing/attribution";
import { label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader, Panel } from "@/components/page";
import { ChartPanelSkeleton, EmptyState, NoAccess, QueryError } from "@/components/states";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/attribution/")({
  head: () => ({ meta: [{ title: `${t("mk.attribution")} · Ket` }] }),
  validateSearch: parseAttrSearch,
  component: AttributionPage,
});

interface Row {
  conversions: number;
  revenue: number;
  share: number;
  [group: string]: string | number;
}

interface Report {
  group_by: string;
  models: Record<string, Row[]>;
  totals: { conversions: number; revenue: number };
  timezone: string;
}

function AttributionPage() {
  const { org, project, env } = useScope();
  const search = Route.useSearch();
  const by = search.by ?? "channel";
  const q = useOpQuery<Report>(
    "attribution.report",
    { env_id: env.id, ...reportInput(search, project.timezone), models: [...MODELS], group_by: by },
    { enabled: !!search.goal && can(project, "insights:read") },
  );
  if (!can(project, "insights:read")) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const r = q.data;
  // one row per group with each model's conversions
  const groups = r
    ? [...new Set(Object.values(r.models).flatMap((rows) => rows.map((x) => String(x[by] ?? "—"))))]
    : [];
  const of = (m: string, g: string) => r?.models[m]?.find((x) => String(x[by] ?? "—") === g);
  const columns: Column<string>[] = [
    { id: "group", header: label("by", by), cell: (g) => <span className="font-medium">{g}</span> },
    ...MODELS.map((m) => ({
      id: m,
      header: label("model", m),
      numeric: true,
      cell: (g: string) => {
        const x = of(m, g);
        return x ? (
          <span className="flex flex-col items-end">
            <span>{formatNumber(x.conversions)}</span>
            <span className="text-meta text-muted-foreground">{fmtRatio(x.share)}</span>
          </span>
        ) : (
          "—"
        );
      },
    })),
    {
      id: "revenue",
      header: t("mk.revenue_lnd"),
      numeric: true,
      hideable: true,
      cell: (g: string) => formatNumber(of("last_non_direct", g)?.revenue ?? 0),
    },
  ];
  return (
    <Page>
      <PageHeader
        loading={q.isPending}
        title={t("mk.attribution")}
        tabs={attributionTabs(base, can(project, "ad_spend:read"))}
        description={
          r
            ? t("mk.attr_totals", {
                n: formatNumber(r.totals.conversions),
                r: formatNumber(r.totals.revenue),
              })
            : undefined
        }
      />
      <AttrControls search={search} model="none" groupBy />
      {!search.goal ? (
        <EmptyState icon={<Target aria-hidden />} title={t("mk.pick_goal")} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <>
          {q.isPending && <ChartPanelSkeleton height={370} />}
          {r && groups.length > 0 && (
            <Panel className="p-4">
              <ChartFrame
                label={t("mk.conversions_by_model")}
                title={t("mk.conversions_by_model")}
                summary={t("mk.attr_summary", { n: groups.length })}
                table={() => (
                  <table className="w-full text-body">
                    <tbody>
                      {groups.map((g) => (
                        <tr key={g}>
                          <th className="text-left font-normal">{g}</th>
                          {MODELS.map((m) => (
                            <td key={m} className="text-right tabular-nums">
                              {formatNumber(of(m, g)?.conversions ?? 0)}
                            </td>
                          ))}
                        </tr>
                      ))}
                    </tbody>
                  </table>
                )}
              >
                {(describedBy) => (
                  <Bars
                    label={t("mk.conversions_by_model")}
                    describedBy={describedBy}
                    categories={groups}
                    series={MODELS.map((m) => ({
                      label: label("model", m),
                      values: groups.map((g) => of(m, g)?.conversions ?? 0),
                    }))}
                  />
                )}
              </ChartFrame>
            </Panel>
          )}
          <DataGrid
            id="mk-attribution"
            lines={2}
            label={t("mk.attribution")}
            columns={columns}
            rows={r ? groups : undefined}
            rowKey={(g) => g}
            loading={q.isPending}
            empty={<EmptyState title={t("mk.no_conversions")} />}
          />
        </>
      )}
    </Page>
  );
}
