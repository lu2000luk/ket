// `/agent/$runId` (07 §5.13 "Open full page"): one run with its title, status and cost in the header, Stop while it
// works, and its sections as sub-routes: the conversation (with the run's facts), the timeline and the audit trail.
import { createFileRoute, Outlet } from "@tanstack/react-router";
import { PanelRight, Square } from "lucide-react";
import { useAgent } from "@/components/agent/panel";
import { Ago, RunStatusBadge } from "@/components/agent/parts";
import { Page, PageHeader } from "@/components/page";
import { NotFound, PageSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { type AgentRun, formatMicros, isWorking, useRun } from "@/lib/agent";
import { ApiError, useOpMutation } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/agent/$runId")({
  component: RunLayout,
});

function RunLayout() {
  const { org, project, env, me } = Route.useRouteContext();
  const { runId } = Route.useParams();
  const q = useRun(env.id, runId);
  const agent = useAgent();
  const cancel = useOpMutation<AgentRun>("agent.runs_cancel", { onError: (e) => toast.error(e) });
  const base = `/${org.slug}/${project.slug}/${env.slug}/agent`;

  if (q.isError)
    return q.error instanceof ApiError && q.error.status === 404 ? (
      <NotFound />
    ) : (
      <QueryError error={q.error} retry={() => q.refetch()} />
    );
  const run = q.data;
  if (!run) return <PageSkeleton />;
  const own = run.member_id === me.member.id;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("agent.back"), href: base },
          { label: run.title || t("agent.untitled") },
        ]}
        title={run.title || t("agent.untitled")}
        meta={
          <>
            <RunStatusBadge status={run.status} />
            <span>{t(`agent.mode.${run.mode}` as MessageKey)}</span>
            <span>{t(`agent.model.${run.model_mode}` as MessageKey)}</span>
            <span className="tabular-nums">
              {t("agent.fact_budget", {
                cost: formatMicros(run.cost_micros),
                budget: formatMicros(run.budget_micros),
              })}
            </span>
            <Ago iso={run.inserted_at} />
          </>
        }
        actions={
          <>
            {agent && (
              <Button
                variant="ghost"
                size="sm"
                onClick={() => {
                  agent.setRunId(run.id);
                  agent.setOpen(true);
                }}
              >
                <PanelRight aria-hidden className="size-4" />
                {t("agent.open")}
              </Button>
            )}
            {own && isWorking(run.status) && (
              <Button
                variant="outline"
                size="sm"
                loading={cancel.isPending}
                onClick={() => cancel.mutate({ env_id: env.id, run_id: run.id })}
              >
                <Square aria-hidden className="size-3.5" />
                {t("agent.stop")}
              </Button>
            )}
          </>
        }
        tabs={[
          { label: t("agent.tab_conversation"), href: `${base}/${runId}`, exact: true },
          { label: t("agent.tab_timeline"), href: `${base}/${runId}/timeline` },
          { label: t("agent.tab_audit"), href: `${base}/${runId}/audit` },
        ]}
      />
      <Outlet />
    </Page>
  );
}
