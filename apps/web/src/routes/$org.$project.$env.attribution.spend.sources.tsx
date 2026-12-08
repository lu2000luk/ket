// Ad spend sources (22 §9, §10, #423): where spend comes from (platform syncs, uploads, sheets, scripts), each with
// its status, freshness and last run; a sync runs one now.
import { createFileRoute } from "@tanstack/react-router";
import { RefreshCw, Wallet } from "lucide-react";
import { type Column, DataGrid } from "@/components/data-grid";
import { platformName, spendCrumbs, spendTabs } from "@/components/marketing/ad-spend";
import { label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader } from "@/components/page";
import { Ago, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/attribution/spend/sources")({
  head: () => ({ meta: [{ title: `${t("mk.spend_sources")} · Ket` }] }),
  component: SourcesPage,
});

interface Source {
  id: string;
  name: string;
  kind: string;
  platform: string | null;
  status: string;
  status_reason?: string | null;
  enabled: boolean;
  currency?: string | null;
  last_success_at?: string | null;
  freshness_hours?: number | null;
  last_error?: string | null;
  last_run?: { status: string; stats?: Record<string, unknown> } | null;
}

function SourcesPage() {
  const { org, project, env } = useScope();
  const allowed = can(project, "ad_spend:read");
  const q = useOpPages<{ sources: Source[]; next?: string | null }>(
    "ad_spend_sources.list",
    { env_id: env.id, limit: 100 },
    { enabled: allowed },
  );
  const sync = useSave("ad_spend_sources.sync", undefined, t("mk.spend_sync_started"));
  if (!allowed) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const write = can(project, "ad_spend:write");
  const columns: Column<Source>[] = [
    {
      id: "name",
      header: t("mk.spend_source"),
      title: (s) => s.name,
      cell: (s) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{s.name}</span>
          {s.platform && (
            <span className="truncate text-meta text-muted-foreground">
              {platformName(s.platform)}
            </span>
          )}
        </span>
      ),
    },
    { id: "kind", header: t("mk.spend_kind"), cell: (s) => label("spend_kind", s.kind) },
    {
      id: "status",
      header: t("mk.status"),
      cell: (s) => (
        <StatusBadge
          status={s.enabled ? s.status : "disabled"}
          title={s.status_reason ?? s.last_error ?? undefined}
        />
      ),
    },
    {
      id: "synced",
      header: t("mk.spend_last_success"),
      cell: (s) => <Ago at={s.last_success_at} />,
    },
    {
      id: "rows",
      header: t("mk.spend_last_rows"),
      numeric: true,
      hideable: true,
      cell: (s) => {
        const n = s.last_run?.stats?.written;
        return typeof n === "number" ? formatNumber(n) : "—";
      },
    },
    {
      id: "currency",
      header: t("mk.spend_currency"),
      hideable: true,
      defaultHidden: true,
      cell: (s) => s.currency ?? "—",
    },
    ...(write
      ? ([
          {
            id: "actions",
            header: <span className="sr-only">{t("mk.actions")}</span>,
            label: t("mk.actions"),
            sticky: true,
            hideable: false,
            cell: (s) =>
              s.kind === "upload" ? null : (
                <Button
                  size="xs"
                  variant="ghost"
                  disabled={sync.isPending || !s.enabled}
                  onClick={() => sync.mutate({ env_id: env.id, id: s.id })}
                >
                  <RefreshCw aria-hidden />
                  {t("mk.spend_sync")}
                </Button>
              ),
          },
        ] as Column<Source>[])
      : []),
  ];
  return (
    <Page>
      <PageHeader title={t("mk.ad_spend")} tabs={spendTabs(base)} breadcrumb={spendCrumbs(base)} />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-spend-sources"
          lines={2}
          label={t("mk.spend_sources")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.sources ?? [])}
          paging={q}
          rowKey={(s) => s.id}
          loading={q.isPending}
          empty={<EmptyState icon={<Wallet aria-hidden />} title={t("mk.spend_no_sources")} />}
        />
      )}
    </Page>
  );
}
