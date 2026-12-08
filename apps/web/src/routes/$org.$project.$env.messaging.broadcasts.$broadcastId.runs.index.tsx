// A broadcast's runs (22 §3, #421): one row per send (or recurrence) with its status, time, recipients, A/B winner
// and completion; a row opens the run page.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Send } from "lucide-react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { broadcastTabs } from "@/components/marketing/broadcast-composer";
import { label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { useOpQuery } from "@/lib/api";
import { blockOf, RUN_TONE, type Run } from "@/lib/broadcasts";
import { useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { type Broadcast, STATUS_TONE } from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/broadcasts/$broadcastId/runs/")(
  {
    head: () => ({ meta: [{ title: `${t("bc.tab_runs")} · Ket` }] }),
    component: RunsPage,
  },
);

function RunsPage() {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const { broadcastId: id } = Route.useParams();
  const b = useOpQuery<Broadcast>("broadcasts.get", { env_id: env.id, id });
  const q = useOpPages<{ runs: Run[]; next: string | null }>("broadcasts.runs", {
    env_id: env.id,
    id,
    limit: 50,
  });
  if (!can(project, "messaging:read")) return <NoAccess />;
  if (b.isError) return <QueryError error={b.error} retry={() => b.refetch()} />;
  if (!b.data) return <PageSkeleton />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const names = Object.fromEntries(
    blockOf(b.data).variants.map((v) => [v.key, v.name || v.key.toUpperCase()]),
  );

  const columns: Column<Run>[] = [
    {
      id: "run",
      header: t("bc.run"),
      cell: (r) => <span className="font-medium">{t("bc.run_n", { n: r.run })}</span>,
    },
    {
      id: "status",
      header: t("mk.status"),
      cell: (r) => (
        <StatusBadge tone={RUN_TONE[r.status] ?? "neutral"} label={label("run", r.status)} />
      ),
    },
    {
      id: "at",
      header: t("bc.sends_at"),
      cell: (r) => <span className="whitespace-nowrap tabular-nums">{formatDateTime(r.at)}</span>,
    },
    {
      id: "recipients",
      header: t("bc.recipients"),
      numeric: true,
      cell: (r) => (r.counts.recipients != null ? formatNumber(r.counts.recipients) : "—"),
    },
    {
      id: "mode",
      header: t("bc.ab_mode"),
      hideable: true,
      // the winner column already says a run tested; shown on demand so Completed fits at 1280
      defaultHidden: true,
      cell: (r) => (r.mode ? t(`bc.mode_${r.mode}`) : "—"),
    },
    {
      id: "winner",
      header: t("bc.winner"),
      className: "max-w-56",
      title: (r) => (r.winner ? (names[r.winner] ?? r.winner) : undefined),
      cell: (r) =>
        r.winner ? (
          <span className="block truncate">{names[r.winner] ?? r.winner}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "completed",
      header: t("bc.completed"),
      hideable: true,
      cell: (r) =>
        r.completed_at ? (
          <Ago iso={r.completed_at} />
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "version",
      header: t("bc.version"),
      numeric: true,
      hideable: true,
      defaultHidden: true,
      cell: (r) => r.version,
    },
  ];

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("mk.broadcasts"), href: `${base}/messaging/broadcasts` },
          { label: b.data.name, href: `${base}/messaging/broadcasts/${b.data.key}` },
          { label: t("bc.tab_runs") },
        ]}
        title={b.data.name}
        meta={
          <StatusBadge tone={STATUS_TONE[b.data.status]} label={label("status", b.data.status)} />
        }
        tabs={broadcastTabs(base, b.data.key, b.data.runs)}
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="bc-runs"
          label={t("bc.tab_runs")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.runs)}
          rowKey={(r) => r.id}
          loading={q.isPending}
          paging={q}
          onOpen={(r) =>
            navigate({
              to: "/$org/$project/$env/messaging/broadcasts/$broadcastId/runs/$runId",
              params: {
                org: org.slug,
                project: project.slug,
                env: env.slug,
                broadcastId: id,
                runId: r.id,
              },
            })
          }
          empty={<EmptyState icon={<Send aria-hidden />} title={t("bc.no_runs")} />}
        />
      )}
    </Page>
  );
}
