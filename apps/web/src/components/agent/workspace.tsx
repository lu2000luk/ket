// The workspace an embedded agent helper works on (08 §13): the scratch in the scratchpad or the files in the
// script editor. Its page provides it around the helper's conversation: every message carries `snapshot()`, the
// composer shows `label` as the attachment, and a card can render the page's own preview (the editor diff).
import { createContext, type ReactNode, useContext } from "react";
import type { ProposalView, RunMode } from "@/lib/agent";

export interface AgentWorkspace {
  kind: "scratch" | "script";
  /** what each message sends as `workspace` (agent.runs_create / agent.messages_send) */
  snapshot: () => Record<string, unknown>;
  /** the composer's attachment chip, e.g. "Scratch · 12 lines" */
  label: string;
  /** a card's preview in this workspace, or null for the default one */
  preview?: (p: ProposalView) => ReactNode | null;
  /** the Approve label of a card, when this workspace names it better ("Accept into editor") */
  approveLabel?: (p: ProposalView) => string | undefined;
}

export interface HelperSuggestion {
  label: string;
  /** the message; `send` starts the run at once in `mode`, else it fills the composer */
  text: string;
  send?: boolean;
  mode?: RunMode;
}

const WorkspaceContext = createContext<AgentWorkspace | null>(null);

export const WorkspaceProvider = WorkspaceContext.Provider;

/** The workspace of the helper this conversation runs in (null in the side panel and on the run page). */
export const useWorkspace = () => useContext(WorkspaceContext);
