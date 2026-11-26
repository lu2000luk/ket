// `/agent` (07 §5.13 history, #111): start a conversation, and the environment's runs (own and shared), newest
// first, filtered by status, paged with the run list's cursor. A row opens the full run page.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { MessagesSquare } from "lucide-react";
import { Conversation } from "@/components/agent/conversation";
import { Ago, RunStatusBadge } from "@/components/agent/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { type AgentRun, formatMicros, type RunStatus } from "@/lib/agent";
import { useApi } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/agent/")({
  component: AgentHome,
});

const STATUSES: RunStatus[] = [
  "running",
  "awaiting_approval",
  "awaiting_input",
  "completed",
  "stopped_limit",
  "cancelled",
  "failed",
  "interrupted",
];
const PAGE = 50;

function AgentHome() {
  const { org, project, env, me } = Route.useRouteContext();
  const api = useApi();
  const navigate = useNavigate();
  const [status] = useUrlFilter("status");
  const base = `/${org.slug}/${project.slug}/${env.slug}/agent`;
  const filter = STATUSES.includes(status as RunStatus) ? status : undefined;

  const runs = useInfiniteQuery({
    queryKey: ["agent.runs_list", { env_id: env.id, status: filter, limit: PAGE }],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ runs: AgentRun[]; next: string | null }>(
        "agent.runs_list",
        {
          env_id: env.id,
          limit: PAGE,
          ...(filter ? { status: filter } : {}),
          ...(pageParam ? { after: pageParam } : {}),
        },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (last) => last.next,
  });
  const rows = runs.data?.pages.flatMap((p) => p.runs);
  const open = (r: AgentRun) => void navigate({ to: `${base}/${r.id}` as "/" });

  const columns: Column<AgentRun>[] = [
    {
      id: "title",
      header: t("agent.col_title"),
      cell: (r) => (
        <Link
          to={`${base}/${r.id}` as "/"}
          className="block min-w-0 truncate font-medium outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
        >
          {r.title || t("agent.untitled")}
        </Link>
      ),
      title: (r) => r.title ?? undefined,
      className: "min-w-48 max-w-[22rem]",
    },
    {
      id: "status",
      header: t("agent.col_status"),
      cell: (r) => <RunStatusBadge status={r.status} />,
    },
    {
      id: "mode",
      header: t("agent.col_mode"),
      cell: (r) => t(`agent.mode.${r.mode}` as MessageKey),
    },
    {
      id: "model",
      header: t("agent.col_model"),
      cell: (r) => t(`agent.model.${r.model_mode}` as MessageKey),
    },
    {
      id: "turns",
      header: t("agent.col_turns"),
      numeric: true,
      cell: (r) => formatNumber(r.turns),
      defaultHidden: true,
    },
    {
      id: "tools",
      header: t("agent.col_tools"),
      numeric: true,
      cell: (r) => formatNumber(r.tool_calls),
    },
    {
      id: "cost",
      header: t("agent.col_cost"),
      unit: "USD",
      numeric: true,
      cell: (r) => <span title={`${r.cost_micros} µUSD`}>{formatMicros(r.cost_micros)}</span>,
    },
    {
      id: "updated",
      header: t("agent.col_updated"),
      numeric: true,
      cell: (r) => <Ago iso={r.updated_at} />,
    },
  ];

  return (
    <Page>
      <PageHeader title={t("agent.title")} description={t("agent.subtitle")} />
      <Panel className="flex max-w-[760px] flex-col">
        <Conversation
          env={env}
          project={project}
          memberId={me.member.id}
          runId={null}
          onRunCreated={open}
          context={null}
          compact
          intro={false}
        />
      </Panel>
      <Section title={t("agent.recent")} description={t("agent.recent_body")}>
        {runs.isError ? (
          <QueryError error={runs.error} retry={() => runs.refetch()} className="" />
        ) : (
          <DataGrid
            id="agent-runs"
            label={t("agent.recent")}
            columns={columns}
            rows={rows}
            rowKey={(r) => r.id}
            onOpen={open}
            loading={runs.isPending}
            toolbar={
              <FilterBar
                filters={[
                  {
                    key: "status",
                    label: t("agent.filter_status"),
                    options: STATUSES.map((s) => ({
                      value: s,
                      label: t(`agent.run.${s}` as MessageKey),
                    })),
                  },
                ]}
              />
            }
            empty={
              filter ? (
                <EmptyState variant="no-results" level={2} title={t("agent.no_results")} />
              ) : (
                <EmptyState
                  variant="first-run"
                  level={2}
                  icon={<MessagesSquare aria-hidden />}
                  title={t("agent.empty_title")}
                  description={t("agent.empty_body")}
                />
              )
            }
            footer={
              runs.hasNextPage && (
                <Button
                  variant="outline"
                  size="sm"
                  className="self-center"
                  loading={runs.isFetchingNextPage}
                  onClick={() => runs.fetchNextPage()}
                >
                  {t("agent.load_more")}
                </Button>
              )
            }
          />
        )}
      </Section>
    </Page>
  );
}
