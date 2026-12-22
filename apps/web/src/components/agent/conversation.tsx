// One agent conversation, shared by the side panel and the full run page (07 §5.13): the live thread of a run, its
// commands (send, decide, approve all, undo, stop) and the composer. Without a run it is the "new conversation"
// state: suggestions for the current page and a composer that starts a run.
import { useQuery } from "@tanstack/react-query";
import { CheckCheck, Sparkles } from "lucide-react";
import { type ReactNode, useEffect, useMemo, useRef, useState } from "react";
import { loadMarkdown } from "@/components/git/highlight";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import {
  type AgentEvent,
  type AgentRun,
  type AgentSettings,
  buildThread,
  CLIENT_TOOLS,
  isWaiting,
  isWorking,
  type PageContext,
  prefs,
  RISKY,
  type RunMode,
  useRunEvents,
} from "@/lib/agent";
import { opQuery, useApi, useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import { useActiveInsertTarget, withInsertTarget } from "@/lib/insert-target";
import { can, envSwitch, type MeEnv, type MeProject } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { Composer, type SendOptions } from "./composer";
import { ThreadView } from "./thread";
import { canApprove, type HelperSuggestion, useWorkspace } from "./workspace";

export interface Seed {
  text: string;
  /** start the run right away (a quick action) instead of filling the box */
  send?: boolean;
  context?: PageContext | null;
  /** the composer's placeholder for this seed ("What should this export contain?") */
  placeholder?: string;
  n: number;
}

export function Conversation({
  env,
  project,
  memberId,
  runId,
  onRunCreated,
  context,
  seed,
  compact,
  intro = true,
  header,
  suggestions,
  introTitle,
  introBody,
  onEvents,
  onRun,
}: {
  env: MeEnv;
  project: MeProject;
  memberId: string;
  runId: string | null;
  onRunCreated: (run: AgentRun) => void;
  context: PageContext | null;
  seed?: Seed;
  compact?: boolean;
  /** the "New conversation" heading over the suggestions */
  intro?: boolean;
  /** above the thread (the panel's run line) */
  header?: (run: AgentRun | undefined) => ReactNode;
  /** an embedded helper's own suggestions instead of the generic ones (08 §13) */
  suggestions?: HelperSuggestion[];
  introTitle?: string;
  introBody?: string;
  /** every time the run's events grow: the helper's page reads the agent's work back */
  onEvents?: (events: AgentEvent[], runId: string | null) => void;
  /** the run as last read (an embedded helper's bar) */
  onRun?: (run: AgentRun | undefined) => void;
}) {
  const api = useApi();
  const workspace = useWorkspace();
  const target = useActiveInsertTarget();
  const live = useRunEvents(api, env.id, runId);
  // biome-ignore lint/correctness/useExhaustiveDependencies: per new event batch
  useEffect(() => {
    onEvents?.(live.events, runId);
  }, [live.events, runId]);
  const thread = useMemo(() => buildThread(live.events), [live.events]);
  const run = runId ? live.run : undefined;
  // biome-ignore lint/correctness/useExhaustiveDependencies: per read of the run
  useEffect(() => {
    onRun?.(run);
  }, [run]);
  // before the first answer: its text is never shown as plain first
  useEffect(() => void loadMarkdown().catch(() => {}), []);
  const settings = useQuery({
    ...opQuery<AgentSettings>(api, "agent.settings_get", { env_id: env.id }),
    retry: false,
  });
  const [busy, setBusy] = useState<string | null>(null);
  // a suggestion that fills the composer instead of sending
  const [fill, setFill] = useState<{ text: string; n: number }>();

  const create = useOpMutation<AgentRun>("agent.runs_create");
  const message = useOpMutation<AgentRun>("agent.messages_send");
  const decide = useOpMutation<AgentRun>("agent.proposals_decide");
  const undo = useOpMutation<AgentRun>("agent.proposals_undo");
  const cancel = useOpMutation<AgentRun>("agent.runs_cancel");

  const canWrite = can(project, "agent:write");
  const own = !run || run.member_id === memberId;
  const working = isWorking(run?.status);
  const canAct = own && !working && canWrite;

  const send = (text: string, o: SendOptions) => {
    // an editor on the page (an insert target) rides along as `selection`, unless the page sent a workspace
    const pc = workspace ? o.pageContext : withInsertTarget(o.pageContext);
    if (!runId) {
      create.mutate(
        {
          env_id: env.id,
          message: text,
          mode: o.mode,
          model_mode: o.modelMode,
          ...(o.planFirst ? { plan_first: true } : {}),
          ...(pc ? { page_context: pc } : {}),
          ...(workspace ? { workspace: workspace.snapshot() } : {}),
        },
        { onSuccess: (r) => onRunCreated(r), onError: (e) => toast.error(e) },
      );
      return;
    }
    message.mutate(
      {
        env_id: env.id,
        run_id: runId,
        message: text,
        ...(pc ? { page_context: pc } : {}),
        ...(workspace ? { workspace: workspace.snapshot() } : {}),
      },
      { onSuccess: live.refresh, onError: (e) => toast.error(e) },
    );
  };

  const doUndo = (id: string, confirm?: string) => {
    if (!runId) return;
    setBusy(id);
    undo.mutate(
      { env_id: env.id, run_id: runId, proposal_id: id, ...(confirm ? { confirm } : {}) },
      {
        onSuccess: () => toast.success(t("agent.undo_done")),
        onError: (e) => toast.error(e),
        onSettled: () => {
          setBusy(null);
          live.refresh();
        },
      },
    );
  };

  const decideOne = (
    id: string,
    decision: "approve" | "reject",
    extra: { note?: string; confirm?: string; output?: { text: string; image?: string } } = {},
  ) =>
    runId
      ? decide.mutateAsync({ env_id: env.id, run_id: runId, proposal_id: id, decision, ...extra })
      : Promise.reject(new Error("no run"));

  const onDecide = async (
    id: string,
    decision: "approve" | "reject",
    extra?: { note?: string; confirm?: string },
  ) => {
    setBusy(id);
    try {
      await decideOne(id, decision, extra);
      const p = thread.pending.find((x) => x.id === id);
      if (decision === "approve" && p) workspace?.accept?.(p);
      // 07 §5.13: Undo in a toast right after an apply that can be undone
      if (decision === "approve" && p && (p.undo === "inverse" || p.undo === "soft_delete"))
        toast.undo(t("agent.applied_toast"), () => doUndo(id));
      else if (decision === "reject") toast.success(t("agent.rejected_toast"));
    } catch (e) {
      toast.error(e);
    } finally {
      setBusy(null);
      live.refresh();
    }
  };

  // 07 §5.7: one decision per card, in order, stopping at the first failure
  const approveAll = async () => {
    for (const p of batch) {
      setBusy(p.id);
      try {
        await decideOne(p.id, "approve");
        workspace?.accept?.(p);
      } catch (e) {
        toast.error(e);
        break;
      }
    }
    setBusy(null);
    live.refresh();
  };

  const stop = () =>
    runId &&
    cancel.mutate(
      { env_id: env.id, run_id: runId },
      { onSuccess: live.refresh, onError: (e) => toast.error(e) },
    );

  const noModels = settings.data && !settings.data.smart.available && !settings.data.fast.available;
  // typed, destructive and data-egress cards are approved one at a time, after reading them
  const batch = thread.pending.filter(
    (p) => p.policy !== "card_typed" && !RISKY.has(p.risk) && canApprove(workspace, p),
  );
  // dashboard-side tool cards are answered by the editor, not counted as the member's
  const single = thread.pending.filter((p) => !CLIENT_TOOLS.has(p.op)).length - batch.length;

  // 19 §12: the open UI Kit editor runs its dashboard-side tool cards itself and answers each with the output
  const ranTools = useRef(new Set<string>());
  // cards whose answer did not reach the server: the card offers Retry and Reject
  const [failedTools, setFailedTools] = useState<ReadonlySet<string>>(new Set());
  const retryTool = (id: string) => {
    ranTools.current.delete(id);
    setFailedTools((s) => new Set([...s].filter((x) => x !== id)));
  };
  // biome-ignore lint/correctness/useExhaustiveDependencies: per pending list, with the current workspace
  useEffect(() => {
    const runTool = workspace?.runTool;
    if (!runTool || !runId || !canAct) return;
    for (const p of thread.pending) {
      if (!CLIENT_TOOLS.has(p.op) || ranTools.current.has(p.id)) continue;
      ranTools.current.add(p.id);
      runTool(p)
        .then(
          (output) => decideOne(p.id, "approve", { output }),
          (e) => decideOne(p.id, "reject", { note: errorMessage(e) }),
        )
        .catch((e) => {
          setFailedTools((s) => new Set(s).add(p.id));
          toast.error(e);
        })
        .finally(() => live.refresh());
    }
  }, [thread.pending, runId, canAct, failedTools]);

  // the thread follows new content while the member is at its end; a turn that ends on cards scrolls to the first
  const end = useRef<HTMLDivElement>(null);
  const atEnd = useRef(true);
  useEffect(() => {
    const el = end.current;
    if (!el || typeof IntersectionObserver === "undefined") return;
    const io = new IntersectionObserver(([e]) => {
      atEnd.current = e.isIntersecting;
    });
    io.observe(el);
    return () => io.disconnect();
  }, []);
  const firstPending = thread.pending[0]?.id;
  const shownPending = useRef<string | undefined>(undefined);
  // a past conversation opens at its end, like any chat
  const opened = useRef<string | null>(null);
  // biome-ignore lint/correctness/useExhaustiveDependencies: runs per new event and per first pending card
  useEffect(() => {
    if (firstPending && firstPending !== shownPending.current) {
      shownPending.current = firstPending;
      opened.current = runId;
      document
        .querySelector(`[data-proposal-id="${CSS.escape(firstPending)}"]`)
        ?.scrollIntoView?.({ block: "start" });
    } else if (runId && opened.current !== runId && live.events.length > 0) {
      opened.current = runId;
      end.current?.scrollIntoView?.({ block: "end" });
    } else if (working && atEnd.current) end.current?.scrollIntoView?.({ block: "end" });
  }, [live.events.length, firstPending]);

  // a quick action that sends at once
  const sentSeed = useRef(0);
  // biome-ignore lint/correctness/useExhaustiveDependencies: fires per seed, with the current page and role
  useEffect(() => {
    if (!seed?.send || runId || seed.n === sentSeed.current) return;
    sentSeed.current = seed.n;
    // a quick action only reads (explain a chart, summarise): page data can carry injected text
    send(seed.text, {
      mode: "ask",
      modelMode: prefs.modelMode(),
      planFirst: false,
      pageContext: seed.context ?? context,
    });
  }, [seed]);

  // a past run that is opening: its bar has its final height (approvals or not) from the first paint
  const [openedWith] = useState(runId);
  const opening =
    !!runId && runId === openedWith && !live.error && (!run || live.events.length === 0);

  const composer = (
    <Composer
      kind={runId ? "reply" : "new"}
      onSend={send}
      onStop={stop}
      working={working}
      sending={create.isPending || message.isPending}
      stopping={cancel.isPending}
      canWrite={canWrite}
      production={!envSwitch(env, "agent_auto_mode")}
      settings={settings.data}
      context={context}
      runMode={run?.mode}
      runModel={run?.model_mode}
      placeholder={
        run?.status === "awaiting_input" ? t("agent.placeholder_answer") : seed?.placeholder
      }
      seed={fill ?? (seed && !seed.send ? { text: seed.text, n: seed.n } : undefined)}
      compact={compact}
      autoFocus={!runId}
      attachment={workspace?.label ?? target?.label}
    />
  );

  return (
    <div className="flex min-h-0 min-w-0 flex-1 flex-col">
      <div className={cn(compact && "min-h-0 flex-1 overflow-y-auto px-4 py-4")}>
        {header?.(run)}
        {!runId ? (
          noModels ? (
            <EmptyState
              variant="first-run"
              level={2}
              icon={<Sparkles aria-hidden />}
              title={t("agent.no_models_title")}
              description={t("agent.no_models_body")}
            />
          ) : (
            <Suggestions
              context={context}
              intro={intro}
              custom={suggestions}
              introTitle={introTitle}
              introBody={introBody}
              onFill={(text) => setFill((f) => ({ text, n: (f?.n ?? 0) + 1 }))}
              onPick={(text, mode = "ask") =>
                send(text, {
                  // a write mode only for a member who may write (OD-73)
                  mode: canWrite ? mode : "ask",
                  modelMode: prefs.modelMode(),
                  planFirst: false,
                  pageContext: context,
                })
              }
            />
          )
        ) : live.error && live.events.length === 0 ? (
          <QueryError error={live.error} retry={live.refresh} className="" />
        ) : (
          <ThreadView
            thread={thread}
            status={run?.status}
            env={env}
            compact={compact}
            reconnecting={!!live.error}
            actions={{
              canAct,
              busy,
              several: batch.length > 1,
              onDecide,
              failedTools,
              onRetryTool: retryTool,
              onUndo: doUndo,
              onAnswer: (a) => send(a, noOpts),
            }}
          />
        )}
        <div ref={end} aria-hidden className={cn("h-px", !compact && "scroll-mb-48")} />
      </div>
      <div
        className={cn(
          "flex shrink-0 flex-col gap-2",
          compact ? "border-t p-3" : "sticky bottom-0 bg-background pt-4 pb-1",
        )}
      >
        {canAct && isWaiting(run?.status) && batch.length > 1 && (
          <div className="flex min-w-0 items-center gap-2 rounded-lg border border-warning/48 bg-warning/4 px-3 py-2">
            <span className="min-w-0 flex-1 text-body">
              {t("agent.approve_all_n", { n: batch.length })}
              {single > 0 && (
                <span className="block text-meta text-muted-foreground">
                  {t("agent.approve_all_skipped", { n: single })}
                </span>
              )}
            </span>
            <Button size="sm" onClick={approveAll} disabled={!!busy}>
              <CheckCheck aria-hidden className="size-4" />
              {t("agent.approve_all")}
            </Button>
          </div>
        )}
        {opening ? <div aria-busy="true" className="h-28" /> : (own || !run) && composer}
      </div>
    </div>
  );
}

const noOpts: SendOptions = {
  mode: "ask",
  modelMode: "smart",
  planFirst: false,
  pageContext: null,
};

function Suggestions({
  context,
  intro,
  custom,
  introTitle,
  introBody,
  onPick,
  onFill,
}: {
  context: PageContext | null;
  intro: boolean;
  custom?: HelperSuggestion[];
  introTitle?: string;
  introBody?: string;
  onPick: (text: string, mode?: RunMode) => void;
  onFill: (text: string) => void;
}) {
  const insights = context?.route.startsWith("/insights") && context.entity_type !== "insight";
  const list: [label: string, run: () => void][] = custom
    ? custom.map((c): [string, () => void] => [
        c.label,
        () => (c.send ? onPick(c.text, c.mode) : onFill(c.text)),
      ])
    : [
        ...(context?.entity_type === "insight"
          ? [
              [t("agent.explain_chart"), () => onPick(t("agent.explain_prompt"))] as [
                string,
                () => void,
              ],
            ]
          : []),
        ...(insights
          ? [
              [t("agent.ask_insight"), () => onFill(t("agent.ask_insight_seed"))] as [
                string,
                () => void,
              ],
            ]
          : []),
        ...[t("agent.suggest_week"), t("agent.suggest_flags"), t("agent.suggest_issues")].map(
          (s) => [s, () => onPick(s)] as [string, () => void],
        ),
      ];
  return (
    <div className="flex min-w-0 flex-col gap-4">
      {intro && (
        <div className="flex flex-col gap-1">
          <span className="flex size-9 items-center justify-center rounded-lg border bg-muted">
            <Sparkles aria-hidden className="size-4 text-muted-foreground" />
          </span>
          {introTitle && <h2 className="pt-2 text-section">{introTitle}</h2>}
          <p className={cn("text-meta text-muted-foreground", !introTitle && "pt-2")}>
            {introBody ?? t("agent.subtitle")}
          </p>
        </div>
      )}
      <div className="flex flex-col gap-1.5">
        <h3 className="text-micro text-muted-foreground">{t("agent.suggestions")}</h3>
        {list.map(([label, run]) => (
          <button
            key={label}
            type="button"
            className="rounded-lg border bg-card px-3 py-2 text-left text-body outline-none hover:bg-accent/50 focus-visible:ring-2 focus-visible:ring-ring"
            onClick={run}
          >
            {label}
          </button>
        ))}
      </div>
    </div>
  );
}
