// An agent helper embedded in a page (08 §13): the scratchpad's and the script editor's own conversation, beside
// the code it works on. It is the shared `Conversation` with the page's workspace attached to every message, its
// run remembered per workspace (not the side panel's), and the side panel kept closed while it is mounted.
import { Maximize2, Plus } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { Tip } from "@/components/ui/tooltip";
import { type AgentEvent, type AgentRun, formatMicros, type PageContext } from "@/lib/agent";
import { t } from "@/lib/i18n";
import { can, type MeEnv, type MeProject } from "@/lib/session";
import { Conversation, type Seed } from "./conversation";
import { useAgent } from "./panel";
import { Ago, RunStatusBadge } from "./parts";
import { type AgentWorkspace, type HelperSuggestion, WorkspaceProvider } from "./workspace";

const runKey = (envId: string, key: string) => `ket:agent:helper:${envId}:${key}`;
const loadRun = (k: string) => {
  try {
    return localStorage.getItem(k);
  } catch {
    return null;
  }
};
const saveRun = (k: string, id: string | null) => {
  try {
    if (id) localStorage.setItem(k, id);
    else localStorage.removeItem(k);
  } catch {
    // blocked storage: the conversation is not remembered across reloads
  }
};

/** Whether this member can use an embedded helper here (agent:read and an environment). */
export const canUseHelper = (project: MeProject) => can(project, "agent:read");

export function AgentHelper({
  project,
  env,
  memberId,
  workspace,
  storageKey,
  context,
  suggestions,
  introTitle,
  introBody,
  onFresh,
  onAll,
  seed,
  onFocusRequest,
}: {
  project: MeProject;
  env: MeEnv;
  memberId: string;
  workspace: AgentWorkspace;
  /** which conversation this helper keeps (`scratch`, `script:<id>`) */
  storageKey: string;
  context: PageContext | null;
  suggestions: HelperSuggestion[];
  introTitle: string;
  introBody: string;
  /**
   * Events of the helper's run that arrived while the page is open (`fresh`), with all of them: the page applies
   * the agent's work (a scratch it ran, files the member accepted). A run's history is never replayed.
   */
  onFresh?: (fresh: AgentEvent[], all: AgentEvent[]) => void;
  /** every read of the run's events, history included (the UI Kit card's screenshots) */
  onAll?: (all: AgentEvent[]) => void;
  /** a first message to send (or fill) in a new conversation ("Create with agent") */
  seed?: Seed;
  /** ⌘J or the top-bar Agent button on this page: show the helper */
  onFocusRequest: () => void;
}) {
  const agent = useAgent();
  const key = runKey(env.id, storageKey);
  const [runId, setRunIdState] = useState<string | null>(() => loadRun(key));
  const [fresh, setFresh] = useState(0);
  const setRunId = (id: string | null) => {
    setRunIdState(id);
    saveRun(key, id);
  };

  const seen = useRef<{ run: string | null; seq: number }>({ run: null, seq: 0 });
  const created = useRef<string | null>(null);
  const onEvents = (events: AgentEvent[], rid: string | null) => {
    if (!rid) return;
    onAll?.(events);
    const last = events.at(-1)?.seq ?? 0;
    if (seen.current.run !== rid) {
      const isNew = created.current === rid;
      // a run this helper did not just start: wait for its first page, which is history
      if (!isNew && events.length === 0) return;
      seen.current = { run: rid, seq: isNew ? 0 : last };
    }
    const fresh = events.filter((e) => e.seq > seen.current.seq);
    seen.current.seq = Math.max(seen.current.seq, last);
    if (fresh.length > 0) onFresh?.(fresh, events);
  };

  // the page owns the agent while it is open: no second conversation in the side panel
  const embed = agent?.embed;
  useEffect(() => {
    embed?.(onFocusRequest);
    return () => embed?.(null);
  }, [embed, onFocusRequest]);

  const [run, setRun] = useState<AgentRun>();
  return (
    <WorkspaceProvider value={workspace}>
      <div className="flex h-full min-h-0 min-w-0 flex-col">
        <div className="flex h-9 shrink-0 items-center gap-2 border-b ps-3 pe-1.5 text-meta">
          {runId && run ? (
            <>
              <RunStatusBadge status={run.status} />
              <span className="min-w-0 flex-1 truncate" title={run.title ?? undefined}>
                {run.title || t("agent.untitled")}
              </span>
              <Tip label={t("agent.fact_cost")}>
                <span className="shrink-0 text-muted-foreground tabular-nums">
                  {formatMicros(run.cost_micros)}
                </span>
              </Tip>
              <span className="hidden shrink-0 text-muted-foreground sm:inline">
                <Ago iso={run.updated_at} />
              </span>
            </>
          ) : (
            <span className="min-w-0 flex-1 truncate text-muted-foreground">{t("agent.new")}</span>
          )}
          <Button
            size="icon-xs"
            variant="ghost"
            aria-label={t("agent.new")}
            title={t("agent.new")}
            onClick={() => {
              setRunId(null);
              setRun(undefined);
              setFresh((n) => n + 1);
            }}
            disabled={!runId}
          >
            <Plus aria-hidden />
          </Button>
          {runId && agent && (
            <Button
              size="icon-xs"
              variant="ghost"
              aria-label={t("agent.expand")}
              onClick={() => agent.openRun(runId, { wide: true })}
            >
              <Maximize2 aria-hidden />
            </Button>
          )}
        </div>
        <Conversation
          key={runId ?? `new-${fresh}`}
          env={env}
          project={project}
          memberId={memberId}
          runId={runId}
          onRunCreated={(r) => {
            created.current = r.id;
            setRunId(r.id);
          }}
          context={context}
          compact
          suggestions={suggestions}
          introTitle={introTitle}
          introBody={introBody}
          onEvents={onEvents}
          onRun={setRun}
          seed={seed}
        />
      </div>
    </WorkspaceProvider>
  );
}
