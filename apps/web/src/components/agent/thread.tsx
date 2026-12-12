// The agent conversation (07 §5.13): member messages, the agent's answers, tool cards (collapsed), approval cards
// (preview, Approve / Reject, typed confirmation for irreversible changes, Undo once applied), questions, the plan
// and the run's end notes. `role="log"` announces completed blocks only.
import {
  Check,
  CircleAlert,
  CircleCheck,
  CircleDashed,
  CircleDot,
  CircleHelp,
  CircleX,
  ListTodo,
  LoaderCircle,
  Undo2,
  Wrench,
} from "lucide-react";
import { type KeyboardEvent, useId, useState } from "react";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Input } from "@/components/ui/input";
import { Spinner } from "@/components/ui/spinner";
import {
  CLIENT_TOOLS,
  type PlanItem,
  type ProposalView,
  RISKY,
  type RunStatus,
  type Thread,
  type ThreadItem,
} from "@/lib/agent";
import { type MessageKey, t } from "@/lib/i18n";
import { envSwitch, type MeEnv } from "@/lib/session";
import { cn } from "@/lib/utils";
import {
  AgentMarkdown,
  DocsCitations,
  docsCitations,
  InputTable,
  JsonBlock,
  opSummary,
  ProposalPreview,
  ProposalStatusBadge,
  RiskBadge,
  toolDigest,
  untrustedValue,
  WORKSPACE_PROPOSE,
} from "./parts";
import { canApprove, useWorkspace } from "./workspace";

export interface ThreadActions {
  /** whether this member may decide and undo (the run's own member, not working) */
  canAct: boolean;
  /** several cards wait: "Approve all" is the primary action, each card's Approve is secondary */
  several?: boolean;
  busy?: string | null;
  onDecide: (
    id: string,
    decision: "approve" | "reject",
    extra?: { note?: string; confirm?: string },
  ) => void;
  /** dashboard-side tool cards whose answer failed to reach the server */
  failedTools?: ReadonlySet<string>;
  onRetryTool?: (id: string) => void;
  /** `confirm` = the environment slug, for an inverse that is destructive or irreversible */
  onUndo: (id: string, confirm?: string) => void;
  onAnswer: (text: string) => void;
}

export function ThreadView({
  thread,
  status,
  env,
  actions,
  compact,
  reconnecting,
}: {
  thread: Thread;
  status?: RunStatus;
  env: MeEnv;
  actions: ThreadActions;
  /** the side panel: tighter spacing */
  compact?: boolean;
  /** the last read failed and is being retried */
  reconnecting?: boolean;
}) {
  return (
    <div className={cn("flex min-w-0 flex-col", compact ? "gap-4" : "gap-5")}>
      {thread.plan.length > 0 && <PlanView items={thread.plan} compact={compact} />}
      <div
        role="log"
        aria-live="polite"
        className={cn("flex min-w-0 flex-col", compact ? "gap-4" : "gap-5")}
      >
        {thread.items.map((item) => (
          <Item key={item.key} item={item} env={env} actions={actions} />
        ))}
      </div>
      {status === "running" && (
        <p className="flex items-center gap-2 text-meta text-muted-foreground" role="status">
          <Spinner className="size-3" />
          {t("agent.thinking")}
        </p>
      )}
      {reconnecting && (
        <p className="flex items-center gap-2 text-meta text-warning-foreground" role="status">
          <CircleAlert aria-hidden className="size-3 shrink-0" />
          {t("agent.reconnecting")}
        </p>
      )}
    </div>
  );
}

function Item({ item, env, actions }: { item: ThreadItem; env: MeEnv; actions: ThreadActions }) {
  switch (item.kind) {
    case "user":
      return (
        <div className="flex justify-end">
          <div className="max-w-[85%] whitespace-pre-wrap break-words rounded-xl bg-gray-200 px-3 py-2 text-body">
            {item.answer && (
              <span className="mb-0.5 block text-meta text-muted-foreground">
                {t("agent.answer")}
              </span>
            )}
            {item.text}
          </div>
        </div>
      );
    case "text":
      return <AgentMarkdown text={item.text} />;
    case "tool":
      if (item.proposal && CLIENT_TOOLS.has(item.proposal.op))
        return <ClientToolCard item={item} proposal={item.proposal} actions={actions} />;
      if (item.proposal)
        return <ProposalCard proposal={item.proposal} env={env} actions={actions} />;
      if (item.ask) return <AskCard ask={item.ask} answered={!!item.result} actions={actions} />;
      return <ToolCard item={item} />;
    case "status":
      return (
        <p className="flex items-center gap-2 border-t pt-3 text-meta text-muted-foreground">
          <CircleDot aria-hidden className="size-3 shrink-0" />
          {t(`agent.run.${item.status}` as MessageKey)}
          {item.reason && <span className="min-w-0 truncate">· {item.reason}</span>}
        </p>
      );
    case "error":
      return (
        <div className="flex items-start gap-2 rounded-lg border border-destructive/32 bg-destructive/4 px-3 py-2 text-body">
          <CircleAlert aria-hidden className="mt-0.5 size-4 shrink-0 text-destructive-foreground" />
          <div className="min-w-0">
            <p className="break-words">{item.message}</p>
            <p className="font-mono text-mono text-muted-foreground">
              {[item.code, item.upstream?.code, item.upstream?.param].filter(Boolean).join(" · ")}
            </p>
          </div>
        </div>
      );
  }
}

// --- tool card -------------------------------------------------------------------------------------------------

function ToolCard({ item }: { item: Extract<ThreadItem, { kind: "tool" }> }) {
  const r = item.result;
  const Icon = !r ? LoaderCircle : r.ok ? CircleCheck : CircleX;
  const digest = r?.ok ? toolDigest(item.op, r.content) : null;
  const cites = r?.ok ? docsCitations(item.op, r.content) : [];
  const card = (
    <Disclosure
      className="rounded-lg border bg-card"
      triggerClassName={cn(
        "gap-2 rounded-lg px-3 text-body hover:bg-accent/50 focus-visible:ring-offset-0",
        digest ? "min-h-9 py-1.5" : "h-9",
      )}
      panelClassName="flex min-w-0 flex-col gap-2 border-t px-3 py-3"
      title={
        <>
          <Wrench aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
          {/* what the call found reads under its Op: a result, an error, a pass count */}
          <span className="flex min-w-0 flex-1 flex-col">
            <span className="truncate font-mono text-mono">{item.op}</span>
            {digest && (
              <span
                className={cn(
                  "truncate text-meta",
                  digest.tone === "error"
                    ? "text-destructive-foreground"
                    : digest.tone === "success"
                      ? "text-success-foreground"
                      : "text-muted-foreground",
                )}
                title={digest.text}
              >
                {digest.text}
              </span>
            )}
          </span>
          {item.risk !== "read" && <RiskBadge risk={item.risk} />}
          {/* workspace and dashboard-side cards report 0: the member's time, not a tool's */}
          {r && r.ms > 0 && (
            <span className="shrink-0 text-meta text-muted-foreground tabular-nums">
              {t("agent.ms", { n: r.ms })}
            </span>
          )}
          <Icon
            aria-label={
              !r
                ? t("agent.tool_running")
                : r.ok
                  ? t("agent.status.applied")
                  : t("agent.status.failed")
            }
            className={cn(
              "size-3.5 shrink-0",
              !r && "animate-spin text-muted-foreground motion-reduce:animate-none",
              r?.ok && "text-success-foreground",
              r && !r.ok && "text-destructive-foreground",
            )}
          />
        </>
      }
    >
      <p className="text-meta text-muted-foreground">{opSummary(item.op)}</p>
      {Object.keys(item.input).length > 0 && (
        <>
          <h4 className="text-micro text-muted-foreground">{t("agent.tool_input")}</h4>
          <InputTable input={item.input} />
        </>
      )}
      {r && (
        <>
          <h4 className="text-micro text-muted-foreground">{t("agent.tool_result")}</h4>
          <p className={cn("break-words text-body", !r.ok && "text-destructive-foreground")}>
            {r.summary}
          </p>
          {r.content && <JsonBlock value={untrustedValue(r.content)} className="max-h-48" />}
        </>
      )}
    </Disclosure>
  );
  // a docs answer links the pages it read (30 §14.2), visible without opening the card
  if (!cites.length) return card;
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      {card}
      <DocsCitations citations={cites} />
    </div>
  );
}

// --- dashboard-side tool (19 §12) ------------------------------------------------------------------------------

/**
 * A `ui_preview_snapshot` or `ui_a11y_check` call: the open UI Kit editor answers it on its own, so it reads as a
 * tool call with its screenshot; anywhere else the member can only decline it.
 */
function ClientToolCard({
  item,
  proposal,
  actions,
}: {
  item: Extract<ThreadItem, { kind: "tool" }>;
  proposal: ProposalView;
  actions: ThreadActions;
}) {
  const workspace = useWorkspace();
  const image = item.result?.image;
  const waiting = proposal.status === "pending" && !item.result;
  const failed = actions.failedTools?.has(proposal.id) ?? false;
  return (
    <div className="flex min-w-0 flex-col gap-2">
      <ToolCard item={item} />
      {image && (
        <img
          src={image}
          alt={t("agent.snapshot_alt", {
            device: String(proposal.input.device ?? ""),
            scheme: String(proposal.input.scheme ?? ""),
          })}
          className="max-h-48 max-w-full self-start rounded-lg border object-contain"
        />
      )}
      {waiting && (!workspace?.runTool || failed) && actions.canAct && (
        <div className="flex min-w-0 items-center gap-2 text-meta text-muted-foreground">
          <span className="min-w-0 flex-1">
            {t(failed ? "agent.client_failed" : "agent.client_elsewhere")}
          </span>
          {failed && actions.onRetryTool && (
            <Button size="xs" variant="outline" onClick={() => actions.onRetryTool?.(proposal.id)}>
              {t("agent.client_retry")}
            </Button>
          )}
          <Button
            size="xs"
            variant="outline"
            disabled={actions.busy === proposal.id}
            onClick={() =>
              actions.onDecide(proposal.id, "reject", {
                note: failed ? "the editor's answer failed" : "the UI Kit editor is not open",
              })
            }
          >
            {t("agent.reject")}
          </Button>
        </div>
      )}
    </div>
  );
}

// --- approval card ---------------------------------------------------------------------------------------------

export function ProposalCard({
  proposal,
  env,
  actions,
}: {
  proposal: ProposalView;
  env: MeEnv;
  actions: ThreadActions;
}) {
  const [rejecting, setRejecting] = useState(false);
  const [note, setNote] = useState("");
  const [typed, setTyped] = useState("");
  const [undoing, setUndoing] = useState(false);
  const [undoTyped, setUndoTyped] = useState("");
  const id = useId();
  const workspace = useWorkspace();
  const approveLabel = workspace?.approveLabel?.(proposal) ?? t("agent.approve");
  const approvable = canApprove(workspace, proposal);
  const risky = RISKY.has(proposal.risk);
  const undoCall = proposal.undoCall;
  const undoNeedsTyping = undoCall?.risk === "destructive" || undoCall?.risk === "irreversible";
  const pending = proposal.status === "pending";
  const needsTyping = proposal.policy === "card_typed";
  const typedOk = !needsTyping || typed === env.slug;
  const busy = actions.busy === proposal.id;
  const canDecide = pending && actions.canAct && !busy;

  const approve = () => {
    if (canDecide && typedOk && approvable)
      actions.onDecide(proposal.id, "approve", needsTyping ? { confirm: typed } : undefined);
  };
  const reject = () => {
    if (!canDecide) return;
    actions.onDecide(proposal.id, "reject", note.trim() ? { note: note.trim() } : undefined);
    setRejecting(false);
  };
  // 07 §5.13: `a` approves, `r` rejects while the card (not one of its fields) is focused; a destructive,
  // egress or irreversible card takes Shift+A so a stray key does not apply it
  const onKey = (e: KeyboardEvent<HTMLElement>) => {
    if (e.target !== e.currentTarget || e.metaKey || e.ctrlKey || e.altKey) return;
    if (risky ? e.key === "A" && e.shiftKey : e.key === "a") {
      e.preventDefault();
      approve();
    } else if (e.key === "r" && canDecide) {
      e.preventDefault();
      setRejecting(true);
    }
  };

  return (
    <article
      aria-labelledby={`${id}-title`}
      aria-keyshortcuts={pending ? (risky ? "Shift+A r" : "a r") : undefined}
      title={
        pending && actions.canAct
          ? t(risky ? "agent.card_keys_risky" : "agent.card_keys")
          : undefined
      }
      tabIndex={pending ? 0 : undefined}
      onKeyDown={onKey}
      data-status={proposal.status}
      data-proposal-id={proposal.id}
      className={cn(
        "flex min-w-0 scroll-mt-56 flex-col gap-3 rounded-xl border bg-card p-3 outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background",
        pending && "border-warning/48",
      )}
    >
      <header className="flex min-w-0 flex-wrap items-center gap-2">
        <h3 id={`${id}-title`} className="min-w-0 flex-1 text-section">
          {pending
            ? t("agent.proposal_title", { summary: opSummary(proposal.op) })
            : opSummary(proposal.op)}
        </h3>
        <ProposalStatusBadge status={proposal.status} />
      </header>
      <div className="flex min-w-0 flex-wrap items-center gap-2">
        <RiskBadge risk={proposal.risk} />
        <span
          data-env-kind={env.kind}
          className={cn(
            "inline-flex h-5 items-center gap-1.5 rounded-sm border px-1.5 font-medium text-micro",
            envSwitch(env, "production_warnings") &&
              "border-destructive/40 text-destructive-foreground",
          )}
        >
          <span aria-hidden className="size-1.5 rounded-full bg-(--env-accent)" />
          {env.name}
        </span>
        <code className="min-w-0 truncate font-mono text-mono text-muted-foreground">
          {proposal.op}
        </code>
      </div>
      <ProposalPreview proposal={proposal} />
      {/* an accepted workspace change is an edit in the page, undone there */}
      {proposal.op !== WORKSPACE_PROPOSE && (
        <p
          className={cn(
            "flex items-center gap-1.5 text-meta",
            proposal.undo === "irreversible"
              ? "text-destructive-foreground"
              : "text-muted-foreground",
          )}
        >
          {proposal.undo === "irreversible" ? (
            <CircleAlert aria-hidden className="size-3 shrink-0" />
          ) : (
            <Undo2 aria-hidden className="size-3 shrink-0" />
          )}
          {t(`agent.undo.${proposal.undo}` as MessageKey)}
        </p>
      )}
      {pending && actions.canAct && (
        // sticky: a long diff never pushes Approve / Reject out of the thread's view
        <div className="-mx-3 -mb-3 sticky -bottom-3 z-10 flex min-w-0 flex-col gap-2 rounded-b-xl border-t bg-card p-3">
          {needsTyping && (
            <div className="flex min-w-0 flex-col gap-1">
              <label htmlFor={`${id}-typed`} className="text-meta text-muted-foreground">
                {t("agent.typed_label", { slug: env.slug })}
              </label>
              <Input
                id={`${id}-typed`}
                size="sm"
                value={typed}
                autoComplete="off"
                spellCheck={false}
                className="font-mono"
                onChange={(e) => setTyped(e.target.value)}
                aria-invalid={typed !== "" && !typedOk}
              />
            </div>
          )}
          {rejecting ? (
            <div className="flex min-w-0 flex-col gap-2">
              <Input
                size="sm"
                autoFocus
                placeholder={t("agent.reject_reason")}
                aria-label={t("agent.reject_reason")}
                value={note}
                maxLength={500}
                onChange={(e) => setNote(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === "Enter") reject();
                  if (e.key === "Escape") setRejecting(false);
                }}
              />
              <div className="flex justify-end gap-2">
                <Button size="sm" variant="ghost" onClick={() => setRejecting(false)}>
                  {t("agent.cancel")}
                </Button>
                <Button
                  size="sm"
                  variant="destructive-outline"
                  onClick={reject}
                  disabled={!canDecide}
                >
                  {t("agent.reject_confirm")}
                </Button>
              </div>
            </div>
          ) : (
            <div className="flex justify-end gap-2">
              <Button
                size="sm"
                variant="outline"
                onClick={() => setRejecting(true)}
                disabled={!canDecide}
              >
                <CircleX aria-hidden className="size-4" />
                {t("agent.reject")}
              </Button>
              {approvable ? (
                <Button
                  size="sm"
                  variant={actions.several ? "outline" : "default"}
                  onClick={approve}
                  disabled={!canDecide || !typedOk}
                  loading={busy}
                >
                  <Check aria-hidden className="size-4" />
                  {approveLabel}
                </Button>
              ) : (
                <span className="self-center text-micro text-muted-foreground">
                  {t(
                    "files" in proposal.input
                      ? "agent.workspace_elsewhere_ui_kit"
                      : "agent.workspace_elsewhere",
                  )}
                </span>
              )}
            </div>
          )}
        </div>
      )}
      {proposal.status === "applied" &&
        proposal.undoAvailable &&
        actions.canAct &&
        (undoing && undoCall ? (
          // 07 §5.7: what the undo will run, and its risk, before it runs
          <div className="flex min-w-0 flex-col gap-2 border-t pt-3">
            <div className="flex min-w-0 flex-wrap items-center gap-2 text-meta text-muted-foreground">
              <span>{t("agent.undo_preview")}</span>
              <code className="min-w-0 truncate font-mono text-mono text-foreground">
                {undoCall.op}
              </code>
              <RiskBadge risk={undoCall.risk} />
            </div>
            {Object.keys(undoCall.input).length > 0 && <InputTable input={undoCall.input} />}
            {undoNeedsTyping && (
              <div className="flex min-w-0 flex-col gap-1">
                <label htmlFor={`${id}-undo-typed`} className="text-meta text-muted-foreground">
                  {t("agent.undo_typed_label", { slug: env.slug })}
                </label>
                <Input
                  id={`${id}-undo-typed`}
                  size="sm"
                  value={undoTyped}
                  autoComplete="off"
                  spellCheck={false}
                  className="font-mono"
                  onChange={(e) => setUndoTyped(e.target.value)}
                  aria-invalid={undoTyped !== "" && undoTyped !== env.slug}
                />
              </div>
            )}
            <div className="flex justify-end gap-2">
              <Button size="sm" variant="ghost" onClick={() => setUndoing(false)}>
                {t("agent.cancel")}
              </Button>
              <Button
                size="sm"
                variant={undoNeedsTyping ? "destructive" : "default"}
                onClick={() => {
                  actions.onUndo(proposal.id, undoNeedsTyping ? undoTyped : undefined);
                  setUndoing(false);
                }}
                loading={busy}
                disabled={!!actions.busy || (undoNeedsTyping && undoTyped !== env.slug)}
              >
                <Undo2 aria-hidden className="size-4" />
                {t("agent.undo_confirm")}
              </Button>
            </div>
          </div>
        ) : (
          <div className="flex items-center justify-between gap-2 border-t pt-3">
            {proposal.summary && (
              <span className="min-w-0 truncate text-meta text-muted-foreground">
                {proposal.summary}
              </span>
            )}
            <Button
              size="sm"
              variant="outline"
              className="ms-auto"
              onClick={() => (undoCall ? setUndoing(true) : actions.onUndo(proposal.id))}
              loading={busy}
              disabled={!!actions.busy}
            >
              <Undo2 aria-hidden className="size-4" />
              {t("agent.undo")}
            </Button>
          </div>
        ))}
      {(proposal.status === "failed" || proposal.status === "undo_failed") && proposal.summary && (
        <p className="break-words border-t pt-3 text-body text-destructive-foreground">
          {proposal.summary}
        </p>
      )}
    </article>
  );
}

// --- question --------------------------------------------------------------------------------------------------

function AskCard({
  ask,
  answered,
  actions,
}: {
  ask: { text: string; choices: string[] };
  answered: boolean;
  actions: ThreadActions;
}) {
  return (
    <div className="flex min-w-0 flex-col gap-3 rounded-xl border border-info/40 bg-card p-3">
      <p className="flex items-start gap-2 text-body">
        <CircleHelp aria-hidden className="mt-0.5 size-4 shrink-0 text-info-foreground" />
        <span className="min-w-0 whitespace-pre-wrap break-words">{ask.text}</span>
      </p>
      {ask.choices.length > 0 && !answered && actions.canAct && (
        <fieldset className="flex flex-wrap gap-2">
          <legend className="sr-only">{t("agent.choose")}</legend>
          {ask.choices.map((c) => (
            <Button key={c} size="sm" variant="outline" onClick={() => actions.onAnswer(c)}>
              {c}
            </Button>
          ))}
        </fieldset>
      )}
    </div>
  );
}

// --- plan ------------------------------------------------------------------------------------------------------

const PLAN_ICON = { todo: CircleDashed, doing: LoaderCircle, done: CircleCheck, skipped: CircleX };

export function PlanView({ items, compact }: { items: PlanItem[]; compact?: boolean }) {
  const done = items.filter((i) => i.status === "done").length;
  return (
    <Disclosure
      defaultOpen
      className={cn(
        "sticky z-10 rounded-xl border bg-card/95 backdrop-blur",
        // the panel's scroller pads its top by 16: stick at its edge, not 16 below with messages showing above
        compact ? "-top-4" : "top-0",
      )}
      triggerClassName="h-10 gap-2 rounded-xl px-3 text-section focus-visible:ring-offset-0"
      panelClassName="px-3 pt-0 pb-3"
      title={
        <>
          <ListTodo aria-hidden className="size-4 shrink-0 text-muted-foreground" />
          {t("agent.plan")}
          <span className="ms-auto font-normal text-meta text-muted-foreground tabular-nums">
            {t("agent.plan_done", { done, total: items.length })}
          </span>
        </>
      }
    >
      <ol aria-label={t("agent.plan")} className="flex flex-col gap-1">
        {items.map((i) => {
          const Icon = PLAN_ICON[i.status] ?? CircleDashed;
          return (
            <li key={i.id} className="flex items-start gap-2 text-body">
              <Icon
                aria-label={t(`agent.plan_status.${i.status}` as MessageKey)}
                className={cn(
                  "mt-0.5 size-3.5 shrink-0",
                  i.status === "done" && "text-success-foreground",
                  i.status === "doing" && "text-info-foreground",
                  (i.status === "todo" || i.status === "skipped") && "text-muted-foreground",
                )}
              />
              <span
                className={cn(
                  "min-w-0 break-words",
                  i.status === "done" && "text-muted-foreground",
                  i.status === "skipped" && "text-muted-foreground line-through",
                )}
              >
                {i.text}
              </span>
            </li>
          );
        })}
      </ol>
    </Disclosure>
  );
}
