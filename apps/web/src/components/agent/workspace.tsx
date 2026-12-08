// The workspace an embedded agent helper works on (08 §13): the scratch in the scratchpad or the files in the
// script editor. Its page provides it around the helper's conversation: every message carries `snapshot()`, the
// composer shows `label` as the attachment, and a card can render the page's own preview (the editor diff).
// The SQL page (15 §8.2) registers its editor or builder as the page workspace instead (`usePageWorkspace`): the side
// panel's conversation attaches it, and an accepted `workspace_propose` card lands in the page through `accept`.
import {
  createContext,
  type ReactNode,
  useContext,
  useEffect,
  useRef,
  useSyncExternalStore,
} from "react";
import { CLIENT_TOOLS, type ProposalView, type RunMode } from "@/lib/agent";

export interface AgentWorkspace {
  kind: "scratch" | "script" | "sql" | "query_builder" | "ui_kit";
  /** what each message sends as `workspace` (agent.runs_create / agent.messages_send) */
  snapshot: () => Record<string, unknown>;
  /** the composer's attachment chip, e.g. "Scratch · 12 lines" */
  label: string;
  /** a card's preview in this workspace, or null for the default one */
  preview?: (p: ProposalView) => ReactNode | null;
  /** the Approve label of a card, when this workspace names it better ("Accept into editor") */
  approveLabel?: (p: ProposalView) => string | undefined;
  /** the member approved card `p`: the page applies it (an accepted `workspace_propose`) */
  accept?: (p: ProposalView) => void;
  /**
   * Runs a dashboard-side tool card (19 §12 `ui_preview_snapshot`, `ui_a11y_check`) and gives its output, which
   * the conversation sends back as the card's approval; only the UI Kit editor has it.
   */
  runTool?: (p: ProposalView) => Promise<{ text: string; image?: string }>;
}

export interface HelperSuggestion {
  label: string;
  /** the message; `send` starts the run at once in `mode`, else it fills the composer */
  text: string;
  send?: boolean;
  mode?: RunMode;
}

/**
 * Whether approving `p` can take effect here: a `workspace.propose` card lands only in a page workspace that
 * accepts it (the SQL editor or builder); elsewhere the member can only reject it, so the agent is never told
 * a change reached an editor that is not open.
 */
export const canApprove = (w: AgentWorkspace | null, p: ProposalView) =>
  !CLIENT_TOOLS.has(p.op) &&
  (p.op !== "workspace.propose" ||
    (!!w?.accept && (w.kind === "sql" || w.kind === "query_builder" || w.kind === "ui_kit")));

const WorkspaceContext = createContext<AgentWorkspace | null>(null);

export const WorkspaceProvider = WorkspaceContext.Provider;

/** The workspace of the helper this conversation runs in (null in the side panel and on the run page). */
export const useWorkspace = () => useContext(WorkspaceContext);

let page: AgentWorkspace | null = null;
const listeners = new Set<() => void>();
const subscribe = (l: () => void) => {
  listeners.add(l);
  return () => {
    listeners.delete(l);
  };
};
const setPage = (w: AgentWorkspace | null) => {
  page = w;
  for (const l of listeners) l();
};

/** The workspace the open page registered for the side panel (null when none). */
export const usePageWorkspace = () =>
  useSyncExternalStore(
    subscribe,
    () => page,
    () => page,
  );

/**
 * Registers `w` as the page workspace while the calling component is mounted. Its functions are read live, so a
 * card's preview and `accept` always see the page's current text and state.
 */
export function useRegisterPageWorkspace(w: AgentWorkspace | null) {
  const live = useRef(w);
  live.current = w;
  const kind = w?.kind;
  const label = w?.label;
  useEffect(() => {
    if (!kind) return;
    const proxy: AgentWorkspace = {
      kind,
      label: label ?? "",
      snapshot: () => live.current?.snapshot() ?? { kind },
      preview: (p) => live.current?.preview?.(p) ?? null,
      approveLabel: (p) => live.current?.approveLabel?.(p),
      accept: (p) => live.current?.accept?.(p),
      runTool: live.current?.runTool
        ? (p) => live.current?.runTool?.(p) ?? Promise.reject(new Error("gone"))
        : undefined,
    };
    setPage(proxy);
    return () => {
      if (page === proxy) setPage(null);
    };
  }, [kind, label]);
}
