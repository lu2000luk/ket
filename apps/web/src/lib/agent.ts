// The dashboard agent's client side (07 §5.12, §5.13, #111): run and event shapes of the agent.* Ops, the thread
// built from a run's events, the page context sent with a message and the member's remembered choices.
import { useQueryClient } from "@tanstack/react-query";
import { useCallback, useEffect, useRef, useState } from "react";
import { type Api, ApiError, invalidateOp, useOpQuery } from "@/lib/api";

export type RunStatus =
  | "running"
  | "awaiting_approval"
  | "awaiting_input"
  | "completed"
  | "stopped_limit"
  | "cancelled"
  | "failed"
  | "interrupted";
export type RunMode = "ask" | "propose" | "auto" | "dry_run";
export type ModelMode = "fast" | "smart";
export type Risk = "read" | "write" | "destructive" | "egress" | "irreversible";

export interface AgentRun {
  id: string;
  env_id: string;
  member_id: string | null;
  status: RunStatus;
  mode: RunMode;
  plan_first: boolean;
  model_mode: ModelMode;
  model_alias: string;
  title: string | null;
  last_seq: number;
  turns: number;
  tool_calls: number;
  input_tokens: number;
  output_tokens: number;
  cache_read_tokens: number;
  cost_micros: number;
  budget_micros: number;
  shared: boolean;
  pending: Record<string, unknown> | null;
  error: { code?: string; message?: string } | null;
  /** the request that started the run (`req_…`), when one did */
  request_id?: string | null;
  inserted_at: string;
  updated_at: string;
  completed_at: string | null;
}

export interface AgentEvent {
  seq: number;
  at: number;
  type: string;
  payload: Record<string, unknown>;
}

export interface EventsPage {
  run: AgentRun;
  events: AgentEvent[];
  last_seq: number;
}

export interface ModelView {
  alias: string;
  source: "alias" | "default";
  effort: string;
  provider_slug: string | null;
  upstream_model: string | null;
  available: boolean;
  error: string | null;
}
export type AgentSettings = Record<"smart" | "fast" | "small", ModelView>;

/** A run that is producing events (poll it); waiting and finished runs only change on a member command. */
export const isWorking = (s: RunStatus | undefined) => s === "running";
export const isWaiting = (s: RunStatus | undefined) =>
  s === "awaiting_approval" || s === "awaiting_input";

// --- the thread ------------------------------------------------------------------------------------------------

export type ProposalStatus =
  | "pending"
  | "applied"
  | "rejected"
  | "failed"
  | "expired"
  | "undone"
  | "undo_failed";

export interface ProposalView {
  id: string;
  op: string;
  input: Record<string, unknown>;
  risk: Risk;
  policy: string;
  dryRun: Record<string, unknown> | null;
  undo: "inverse" | "soft_delete" | "none" | "irreversible";
  status: ProposalStatus;
  summary?: string;
  undoAvailable: boolean;
  /** when a pending card stops being decidable (ms) */
  expiresAt?: number;
  /** the inverse call an Undo runs, once applied */
  undoCall?: { op: string; input: Record<string, unknown>; risk: Risk };
}

/** Risks a member approves one card at a time, never in a batch or with a bare key. */
export const RISKY = new Set<Risk>(["destructive", "egress", "irreversible"]);

export interface ToolResult {
  ok: boolean;
  summary: string;
  content?: string;
  ms: number;
  code?: string;
  /** a screenshot a dashboard-side tool returned (19 §12 `ui_preview_snapshot`), a data URL */
  image?: string;
}

export type ThreadItem =
  | { kind: "user"; key: string; text: string; at: number; answer?: boolean }
  | { kind: "text"; key: string; text: string; at: number }
  | {
      kind: "tool";
      key: string;
      callId: string;
      tool: string;
      /** the Op behind the call (ops_call's `name`), or the agent-local tool */
      op: string;
      input: Record<string, unknown>;
      risk: Risk;
      at: number;
      result?: ToolResult;
      proposal?: ProposalView;
      ask?: { text: string; choices: string[]; allowFreeText: boolean };
    }
  | { kind: "status"; key: string; status: RunStatus; reason?: string; at: number }
  | {
      kind: "error";
      key: string;
      code: string;
      message: string;
      retryable: boolean;
      /** The provider's own error code and rejected param, when the model call failed upstream. */
      upstream?: { code: string; param: string };
      at: number;
    };

export interface PlanItem {
  id: string;
  text: string;
  status: "todo" | "doing" | "done" | "skipped";
}

export interface Thread {
  items: ThreadItem[];
  plan: PlanItem[];
  pending: ProposalView[];
  /** the question a run in `awaiting_input` waits on */
  ask?: { text: string; choices: string[] };
}

const str = (v: unknown, d = "") => (typeof v === "string" ? v : d);
const obj = (v: unknown) =>
  v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};

/** The Op a tool call reaches: `flags_list` → `flags.list`; `ops_call` → its `name`. */
export function opOf(tool: string, input: Record<string, unknown>): string {
  if (tool === "ops_call" && typeof input.name === "string") return input.name;
  if (tool.startsWith("agent_") || tool === "result_get" || CLIENT_TOOLS.has(tool)) return tool;
  const i = tool.indexOf("_");
  return i > 0 ? `${tool.slice(0, i)}.${tool.slice(i + 1)}` : tool;
}

const FINAL_NOTE = new Set<RunStatus>(["stopped_limit", "cancelled", "failed", "interrupted"]);

/** The thread a run's events draw (07 §5.13): messages, tool cards, proposal cards, plan and question. */
export function buildThread(events: AgentEvent[], now = Date.now()): Thread {
  const items: ThreadItem[] = [];
  const tools = new Map<string, Extract<ThreadItem, { kind: "tool" }>>();
  let plan: PlanItem[] = [];
  let ask: Thread["ask"];

  for (const e of events) {
    const p = e.payload ?? {};
    const key = `e${e.seq}`;
    switch (e.type) {
      case "msg.user":
        items.push({ kind: "user", key, text: str(p.text), at: e.at, answer: !!p.answer_to });
        if (p.answer_to) ask = undefined;
        break;
      case "text.done":
        items.push({ kind: "text", key, text: str(p.text), at: e.at });
        break;
      case "tool.start": {
        const input = obj(p.input);
        const tool = str(p.tool);
        if (tool === "agent_plan") break;
        const item = {
          kind: "tool" as const,
          key,
          callId: str(p.call_id),
          tool,
          op: opOf(tool, input),
          input: tool === "ops_call" ? obj(input.input) : input,
          risk: (str(p.risk, "read") as Risk) ?? "read",
          at: e.at,
        };
        tools.set(item.callId, item);
        items.push(item);
        break;
      }
      case "tool.result": {
        const t = tools.get(str(p.call_id));
        if (t)
          t.result = {
            ok: p.ok === true,
            summary: str(p.summary),
            content: str(p.content) || undefined,
            ms: typeof p.ms === "number" ? p.ms : 0,
            code: str(p.code) || undefined,
            image: /^data:image\/(png|jpeg|webp);base64,/.test(str(p.image))
              ? str(p.image)
              : undefined,
          };
        break;
      }
      case "proposal.created": {
        const pr = obj(p.proposal);
        const t = tools.get(str(pr.call_id));
        if (t)
          t.proposal = {
            id: str(pr.proposal_id),
            op: str(pr.op, t.op),
            input: obj(pr.input),
            risk: str(pr.risk, "write") as Risk,
            policy: str(pr.policy, "card"),
            dryRun: pr.dry_run ? obj(pr.dry_run) : null,
            undo: str(pr.undo, "none") as ProposalView["undo"],
            status: "pending",
            undoAvailable: false,
            expiresAt: Date.parse(str(pr.expires_at)) || undefined,
          };
        break;
      }
      case "proposal.resolved": {
        const t = items.find(
          (i): i is Extract<ThreadItem, { kind: "tool" }> =>
            i.kind === "tool" && i.proposal?.id === p.proposal_id,
        );
        if (t?.proposal)
          t.proposal = {
            ...t.proposal,
            status: str(p.status, "applied") as ProposalStatus,
            summary: str(p.summary) || t.proposal.summary,
            undoAvailable: p.undo_available === true,
            undoCall: p.undo_op
              ? {
                  op: str(p.undo_op),
                  input: obj(p.undo_input),
                  risk: str(p.undo_risk, "write") as Risk,
                }
              : t.proposal.undoCall,
          };
        break;
      }
      case "plan.updated":
        plan = Array.isArray(p.items) ? (p.items as PlanItem[]) : [];
        break;
      case "ask": {
        const t = tools.get(str(p.call_id));
        const q = {
          text: str(p.text),
          choices: Array.isArray(p.choices) ? (p.choices as string[]) : [],
          allowFreeText: p.allow_free_text !== false,
        };
        if (t) t.ask = q;
        ask = { text: q.text, choices: q.choices };
        break;
      }
      case "error":
        items.push({
          kind: "error",
          key,
          code: str(p.code),
          message: str(p.message),
          retryable: p.retryable === true,
          upstream: p.upstream
            ? { code: str(obj(p.upstream).code), param: str(obj(p.upstream).param) }
            : undefined,
          at: e.at,
        });
        break;
      case "run.status": {
        const s = str(p.status) as RunStatus;
        if (FINAL_NOTE.has(s))
          items.push({
            kind: "status",
            key,
            status: s,
            reason: str(p.reason) || undefined,
            at: e.at,
          });
        if (s === "running" || FINAL_NOTE.has(s) || s === "completed") ask = undefined;
        break;
      }
    }
  }

  // a card whose run moved on without a decision (a message, a cancel) reads as not applied
  const pending: ProposalView[] = [];
  for (const i of items)
    if (i.kind === "tool" && i.proposal?.status === "pending") {
      if (i.result) i.proposal = { ...i.proposal, status: "rejected" };
      // the server answers a decision past the card's expiry `gone`: no Approve on it
      else if (i.proposal.expiresAt !== undefined && i.proposal.expiresAt <= now)
        i.proposal = { ...i.proposal, status: "expired" };
      else pending.push(i.proposal);
    }

  return { items, plan, pending, ask };
}

// --- page context (07 §5.6) -------------------------------------------------------------------------------------

export interface PageContext {
  route: string;
  entity_type?: string;
  entity_id?: string;
}

const ENTITIES: Record<string, string> = {
  insights: "insight",
  flags: "flag",
  issues: "issue",
  scripts: "script",
  users: "user",
  cohorts: "cohort",
  crashes: "crash",
  feedback: "feedback",
  surveys: "survey",
  releases: "release",
  connectors: "connector",
  webhooks: "webhook",
};

/** What the member is looking at, from the path below the env (`/insights/ins_1` → insight ins_1). */
export function pageContext(pathname: string, base: string | null): PageContext | null {
  if (!base || !pathname.startsWith(base)) return null;
  const rest = pathname.slice(base.length) || "/";
  const [area, id] = rest.split("/").filter(Boolean);
  if (area === "agent") return null;
  const type = area && ENTITIES[area];
  return type && id && id !== "new"
    ? { route: rest, entity_type: type, entity_id: decodeURIComponent(id) }
    : { route: rest };
}

// --- remembered choices (08 §2.8 allowed keys: per-viewer conveniences only) ------------------------------------

const get = (k: string) => {
  try {
    return localStorage.getItem(k);
  } catch {
    return null;
  }
};
const put = (k: string, v: string | null) => {
  try {
    if (v === null) localStorage.removeItem(k);
    else localStorage.setItem(k, v);
  } catch {
    // storage blocked: the choice lasts for this page only
  }
};

export const prefs = {
  open: () => get("ket:agent:open") === "1",
  setOpen: (v: boolean) => put("ket:agent:open", v ? "1" : null),
  /** the member's last Fast / Smart choice (OD-66: Smart initially) */
  modelMode: (): ModelMode => (get("ket:agent:model") === "fast" ? "fast" : "smart"),
  setModelMode: (m: ModelMode) => put("ket:agent:model", m),
  panelRun: (envId: string) => get(`ket:agent:run:${envId}`),
  setPanelRun: (envId: string, id: string | null) => put(`ket:agent:run:${envId}`, id),
};

/** The Ops of `events`' successful write tool calls; `starts` keeps call ids → Op across polls. */
export function appliedWrites(events: AgentEvent[], starts: Map<string, string>): string[] {
  const ops: string[] = [];
  for (const e of events) {
    const p = e.payload ?? {};
    if (e.type === "tool.start" && str(p.risk, "read") !== "read")
      starts.set(str(p.call_id), opOf(str(p.tool), obj(p.input)));
    if (e.type === "tool.result" && p.ok === true) {
      const op = starts.get(str(p.call_id));
      if (op) ops.push(op);
    }
  }
  return ops;
}

// --- live events ------------------------------------------------------------------------------------------------

const PAGE = 500;

/**
 * A run and its events, read on from the last seq. shortcut: polls `agent.events_list` every second while the run
 * works instead of joining the `agent:<id>` channel; switch when the dashboard gets a socket client.
 */
export function useRunEvents(api: Api, envId: string, runId: string | null) {
  const [state, setState] = useState<{ run?: AgentRun; events: AgentEvent[]; error?: unknown }>({
    events: [],
  });
  const [tick, setTick] = useState(0);
  const seq = useRef(0);
  const current = useRef(runId);
  const qc = useQueryClient();
  const writes = useRef(new Map<string, string>());

  if (current.current !== runId) {
    current.current = runId;
    seq.current = 0;
  }

  // biome-ignore lint/correctness/useExhaustiveDependencies: `tick` re-reads after a command
  useEffect(() => {
    if (!runId) {
      setState({ events: [] });
      return;
    }
    if (seq.current === 0) setState({ events: [] });
    let live = true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let failures = 0;
    const poll = async () => {
      const fromStart = seq.current === 0;
      try {
        let out: EventsPage;
        // every page first, then one update: listeners treat the first update as the run's history (review M4)
        const fresh: AgentEvent[] = [];
        let after = seq.current;
        do {
          out = await api.op<EventsPage>("agent.events_list", {
            env_id: envId,
            run_id: runId,
            after_seq: after,
            limit: PAGE,
          });
          if (!live) return;
          fresh.push(...out.events.filter((e) => e.seq > after));
          after = Math.max(after, out.last_seq);
        } while (out.events.length === PAGE);
        seq.current = after;
        // a write the agent ran while this page is open refreshes its object and the "Changed by the agent"
        // lines (a child Op such as script_versions.create changes its script's); the history read on first load
        // changed nothing new
        const applied = appliedWrites(fresh, writes.current);
        if (!fromStart && applied.length) {
          for (const op of applied) void invalidateOp(qc, op);
          void qc.invalidateQueries({ queryKey: ["agent.changes_get"] });
        }
        const run = out.run;
        setState((s) => ({
          run,
          events: fresh.length ? [...s.events, ...fresh] : s.events,
        }));
        failures = 0;
        setState((s) => (s.error ? { ...s, error: undefined } : s));
        if (isWorking(out.run.status)) timer = setTimeout(poll, 1000);
      } catch (error) {
        if (!live) return;
        setState((s) => ({ ...s, error }));
        // a network blip or a 5xx (a deploy): keep reading, backing off to 30 s; a 4xx is final
        if (error instanceof ApiError && error.status >= 400 && error.status < 500) return;
        failures += 1;
        timer = setTimeout(poll, Math.min(30_000, 1000 * 2 ** failures));
      }
    };
    void poll();
    return () => {
      live = false;
      clearTimeout(timer);
    };
  }, [api, envId, runId, tick, qc]);

  const refresh = useCallback(() => setTick((n) => n + 1), []);
  return { ...state, refresh };
}

/** µUSD as dollars: `$0.0042`, `$1.20`. */
export function formatMicros(m: number): string {
  const usd = m / 1_000_000;
  return `$${usd < 0.01 && usd > 0 ? usd.toFixed(4) : usd.toFixed(2)}`;
}

/** A run, re-read every 2 s while it works (the run page's header and facts; the thread polls its own events). */
export function useRun(envId: string, runId: string) {
  return useOpQuery<AgentRun>(
    "agent.runs_get",
    { env_id: envId, run_id: runId },
    { refetchInterval: (q) => (isWorking(q.state.data?.status) ? 2000 : false) },
  );
}

// --- embedded helpers (08 §13) ---------------------------------------------------------------------------------

export const VERSION_CREATE = "script_versions.create";

/** The UI Kit editor's dashboard-side tools (19 §12): cards the open editor answers, not the member. */
export const CLIENT_TOOLS = new Set(["ui_preview_snapshot", "ui_a11y_check"]);
export const textFiles = (v: unknown): Record<string, string> | null => {
  if (!v || typeof v !== "object" || Array.isArray(v)) return null;
  const out: Record<string, string> = {};
  for (const [k, x] of Object.entries(v)) if (typeof x === "string") out[k] = x;
  return out;
};

/** The files of the applied `script_versions.create` card `proposalId`, from the run's events. */
export function acceptedFiles(
  all: AgentEvent[],
  proposalId: string,
): Record<string, string> | null {
  for (const e of all) {
    const p = (e.payload.proposal ?? {}) as Record<string, unknown>;
    if (e.type === "proposal.created" && p.proposal_id === proposalId && p.op === VERSION_CREATE)
      return textFiles((p.input as Record<string, unknown> | undefined)?.files);
  }
  return null;
}
