// The panel's wide view of one run (owner item 3c, in place of the old /agent/$runId pages): Conversation (the
// thread and composer, with the run's facts and sharing in a 320 px column), Timeline and Audit tabs.
import type { ReactNode } from "react";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { type AgentRun, useRun } from "@/lib/agent";
import { useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { RunAudit } from "./audit";
import { RunFacts } from "./parts";
import { RunTimeline } from "./timeline";

export type RunTab = "conversation" | "timeline" | "audit";
export const RUN_TABS: RunTab[] = ["conversation", "timeline", "audit"];

export function WideRun({
  orgId,
  envId,
  memberId,
  runId,
  tab,
  onTab,
  children,
}: {
  orgId: string;
  envId: string;
  memberId: string;
  runId: string;
  tab: RunTab;
  onTab: (tab: RunTab) => void;
  /** the run's conversation */
  children: ReactNode;
}) {
  const run = useRun(envId, runId).data;
  const share = useOpMutation<AgentRun>("agent.runs_update", { onError: (e) => toast.error(e) });
  const own = run?.member_id === memberId;

  return (
    <Tabs value={tab} onValueChange={(v) => onTab(v as RunTab)} className="min-h-0 flex-1 gap-0">
      <TabsList aria-label={t("agent.views")} className="shrink-0 px-4">
        <TabsTab value="conversation">{t("agent.tab_conversation")}</TabsTab>
        <TabsTab value="timeline">{t("agent.tab_timeline")}</TabsTab>
        <TabsTab value="audit">{t("agent.tab_audit")}</TabsTab>
      </TabsList>
      {/* kept mounted: the thread keeps its scroll and the composer its draft across tabs */}
      <TabsPanel value="conversation" keepMounted className="flex min-h-0">
        <div className="mx-auto flex min-h-0 w-full min-w-0 max-w-[820px] flex-col">{children}</div>
        {run && (
          <aside
            aria-label={t("agent.facts")}
            className="hidden w-80 shrink-0 overflow-y-auto border-s p-4 lg:block"
          >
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
                      share.mutate({ env_id: envId, run_id: run.id, shared })
                    }
                  />
                </div>
              )}
            </RunFacts>
          </aside>
        )}
      </TabsPanel>
      <TabsPanel value="timeline" className="min-h-0 overflow-y-auto p-4">
        <RunTimeline envId={envId} runId={runId} />
      </TabsPanel>
      <TabsPanel value="audit" className="flex min-h-0 flex-col gap-3 overflow-y-auto p-4">
        <RunAudit orgId={orgId} runId={runId} />
      </TabsPanel>
    </Tabs>
  );
}
