// `/agent/$runId` conversation tab: the thread with its approval cards and the composer in the main column, the
// run's facts (status, mode, model, cost against budget, tokens, times) and sharing in a 320 px sidebar.
import { createFileRoute } from "@tanstack/react-router";
import { Conversation } from "@/components/agent/conversation";
import { RunFacts } from "@/components/agent/parts";
import { Panel } from "@/components/page";
import { Switch } from "@/components/ui/switch";
import { type AgentRun, useRun } from "@/lib/agent";
import { useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/agent/$runId/")({
  component: RunConversation,
});

function RunConversation() {
  const { project, env, me } = Route.useRouteContext();
  const { runId } = Route.useParams();
  const run = useRun(env.id, runId).data;
  const share = useOpMutation<AgentRun>("agent.runs_update", { onError: (e) => toast.error(e) });
  const own = run?.member_id === me.member.id;

  return (
    <div className="grid min-w-0 items-start gap-6 lg:grid-cols-[minmax(0,1fr)_320px]">
      <div className="mx-auto flex w-full min-w-0 max-w-[820px] flex-col">
        <Conversation
          env={env}
          project={project}
          memberId={me.member.id}
          runId={runId}
          onRunCreated={() => {}}
          context={null}
        />
      </div>
      {run && (
        <Panel className="p-4 lg:sticky lg:top-0">
          <RunFacts run={run}>
            {own && (
              <div className="flex items-start justify-between gap-3 border-t pt-4">
                <span className="flex min-w-0 flex-col gap-0.5">
                  <span className="text-body">{t("agent.share")}</span>
                  <span className="text-meta text-muted-foreground">{t("agent.share_hint")}</span>
                </span>
                <Switch
                  aria-label={t("agent.share")}
                  checked={share.isPending ? !!share.variables?.shared : run.shared}
                  onCheckedChange={(shared) =>
                    share.mutate({ env_id: env.id, run_id: run.id, shared })
                  }
                />
              </div>
            )}
          </RunFacts>
        </Panel>
      )}
    </div>
  );
}
