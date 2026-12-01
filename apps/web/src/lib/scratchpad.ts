// Scratchpad (03 §22, 08 §13, R-23): run a script once as yourself. Op names, the run's SSE event shapes, the page
// context a run starts with, and the browser-only list of recent scratches.
import { opOf } from "@/lib/agent";
import type { OpName } from "@/lib/api";

// shortcut: the scratch Ops (#171) are cast until the regenerated OpenAPI/@ket/api routes carry them
export const SCRATCH_OPS = {
  run: "scripts.scratch_run" as OpName,
  cancel: "scripts.scratch_cancel" as OpName,
  promote: "scripts.scratch_promote" as OpName,
};

// the scratch Ops check scripts:write (03 §22: `scripts:test` is not a registered permission, so no member has it)
export const SCRATCH_PERMISSION = "scripts:write";
export const MAX_TIMEOUT_MS = 30_000;
export const DEFAULT_TIMEOUT_MS = 10_000;

export const streamPath = (envId: string, runId: string) =>
  `/environments/${encodeURIComponent(envId)}/scratch_runs/${encodeURIComponent(runId)}/stream`;

export const CONTEXT_KINDS = [
  "user",
  "event",
  "flag",
  "cohort",
  "insight",
  "crash",
  "session",
  "dataset",
] as const;
export type ContextKind = (typeof CONTEXT_KINDS)[number];
export interface ScratchContext {
  kind: ContextKind;
  id: string;
}

const isKind = (k: unknown): k is ContextKind => CONTEXT_KINDS.includes(k as ContextKind);

/** `?kind=…&id=…` of the scratchpad route; anything else is no context. */
export function parseContext(s: Record<string, unknown>): Partial<ScratchContext> {
  return isKind(s.kind) && typeof s.id === "string" && s.id && s.id.length <= 512
    ? { kind: s.kind, id: s.id }
    : {};
}

const VAR: Record<ContextKind, string> = {
  user: "u",
  event: "e",
  flag: "f",
  cohort: "c",
  insight: "i",
  crash: "x",
  session: "s",
  dataset: "d",
};

/**
 * The dataset preprocess template (04 §15.3): a `dataset.preprocess` handler tried on the dataset's first entries,
 * returned before and after. Promote it to a script and register it as `ai.dataset.preprocess` to apply it.
 */
export function datasetTemplate(id: string): string {
  return `// dataset.preprocess: gets a batch of entries ({ input | messages, variables, expected, metadata })
// and returns them transformed: map, filter (fewer) or split (more). Undefined keeps the batch.
function preprocess(entries) {
  return entries
    .filter((e) => e.expected)
    .map((e) => ({ ...e, expected: e.expected.trim() }));
}

const { dataset, entries } = await utils.scratchpad.dataset(${JSON.stringify(id)});
const sample = entries.slice(0, 10);
console.log(dataset.slug, sample.length, "entries");
return { before: sample, after: preprocess(sample) };

// To apply it: promote this scratch to a script, then register the function:
//   ai.dataset.preprocess = (ctx) => preprocess(ctx.entries);
// deploy it, and pick the script under Preprocess on the dataset page.
`;
}

/** The prefilled first lines, e.g. `const u = await utils.scratchpad.user("usr_…")`. */
export function prefill(ctx?: Partial<ScratchContext>): string {
  if (!ctx?.kind || !ctx.id) return 'console.log("hello");\nreturn { ok: true };\n';
  if (ctx.kind === "dataset") return datasetTemplate(ctx.id);
  const v = VAR[ctx.kind];
  return `const ${v} = await utils.scratchpad.${ctx.kind}(${JSON.stringify(ctx.id)});\nconsole.log(${v});\nreturn ${v};\n`;
}

/** The entity of the env page at `path` (below `base`), for the palette overlay. */
export function contextFromPath(path: string, base: string | null): ScratchContext | undefined {
  if (!base || !path.startsWith(`${base}/`)) return undefined;
  const [area, id] = path.slice(base.length + 1).split("/");
  const kind = (
    {
      users: "user",
      flags: "flag",
      cohorts: "cohort",
      insights: "insight",
      crashes: "crash",
    } as const
  )[area as "users"];
  if (!kind || !id || id === "new") return undefined;
  try {
    return { kind, id: decodeURIComponent(id) };
  } catch {
    return undefined;
  }
}

// ---- run events (03 §22) ---------------------------------------------------------------------------------------

export type EntryKind = "log" | "call" | "result" | "error" | "done";
export interface Entry {
  seq: number;
  kind: EntryKind;
  /** µs since the run started: the event's `t_us`, else when it arrived */
  t: number;
  /** ms epoch when it arrived */
  at: number;
  data: Record<string, unknown>;
}

const num = (v: unknown) => (typeof v === "number" ? v : undefined);

const obj = (d: unknown): Record<string, unknown> =>
  d && typeof d === "object" && !Array.isArray(d) ? (d as Record<string, unknown>) : { value: d };

export function toEntry(
  seq: number,
  event: string,
  data: unknown,
  startedAt: number,
  now = Date.now(),
): Entry | null {
  if (!["log", "call", "result", "error", "done"].includes(event)) return null;
  // the stream sends the run's event envelope `{id, event, ts, t_us, data}`: the payload is its `data`, `t_us` the
  // µs since the run started (a log line's from when the script logged it)
  const raw = obj(data);
  const wrapped = raw.event === event && "data" in raw;
  const d = wrapped ? obj(raw.data) : raw;
  const at = wrapped && typeof raw.ts === "number" ? raw.ts : now;
  const t =
    (wrapped ? num(raw.t_us) : undefined) ?? num(d.t_us) ?? Math.max(0, (at - startedAt) * 1000);
  return { seq, kind: event as EntryKind, t, at, data: d };
}

/** An offset from the run's start in µs, as the console's time column shows it: `0 ms`, `1.8 ms`, `197 ms`, `2.40 s`. */
export function formatOffset(us: number): string {
  const ms = us / 1000;
  if (ms < 0.05) return "0 ms";
  if (ms < 10) return `${ms.toFixed(1)} ms`;
  if (ms < 1000) return `${Math.round(ms)} ms`;
  return `${(ms / 1000).toFixed(2)} s`;
}

/** A duration in ms as people read it: `197 ms`, `2.40 s`. */
export const formatMs = (ms: number) =>
  ms < 1000 ? `${Math.round(ms)} ms` : `${(ms / 1000).toFixed(2)} s`;

/** A finished run's outcome (`status`: ok, error, timeout, killed, cancelled, build_failed). */
export const doneStatus = (d: Record<string, unknown>) => String(d.status ?? d.outcome ?? "ok");

/** A finished run's wall and CPU time in µs (`wall_ms`/`cpu_ms`, or `wall_us`/`cpu_us`). */
export function doneTimes(d: Record<string, unknown>): { wall?: number; cpu?: number } {
  const us = (ms: unknown, micros: unknown) =>
    num(micros) ?? (num(ms) === undefined ? undefined : (ms as number) * 1000);
  return { wall: us(d.wall_ms, d.wall_us), cpu: us(d.cpu_ms, d.cpu_us) };
}

/** One console line's text (the timeline's milestones; the console draws log values, results and done itself). */
export function entryText(e: Entry): string {
  const d = e.data;
  switch (e.kind) {
    case "log":
      return typeof d.message === "string" ? d.message : JSON.stringify(d.args ?? d.value ?? d);
    case "call":
      return `${String(d.op ?? "?")} → ${String(d.outcome ?? d.status ?? "ok")}`;
    case "result":
      return d.truncated ? "result (truncated)" : "result";
    case "error":
      return `${String(d.name ?? d.code ?? "error")}: ${String(d.message ?? "")}`;
    case "done": {
      const { wall } = doneTimes(d);
      return wall === undefined ? doneStatus(d) : `${doneStatus(d)} · ${formatMs(wall / 1000)}`;
    }
  }
}

/** A call's duration in µs (`us`, `dur_us`, or `duration_ms`). */
export const callDur = (d: Record<string, unknown>) =>
  num(d.us) ?? num(d.dur_us) ?? (typeof d.duration_ms === "number" ? d.duration_ms * 1000 : 0);

// ---- recent scratches (browser only, per env) -------------------------------------------------------------------

export interface Recent {
  source: string;
  lang: "ts" | "js";
  context?: ScratchContext;
  at: number;
}
const RECENT_MAX = 20;
const recentKey = (envId: string) => `ket.scratchpad.recent.${envId}`;

export function loadRecent(envId: string): Recent[] {
  try {
    const v = JSON.parse(localStorage.getItem(recentKey(envId)) ?? "[]") as unknown;
    return Array.isArray(v)
      ? v.filter((r): r is Recent => typeof r?.source === "string" && typeof r?.at === "number")
      : [];
  } catch {
    return [];
  }
}

/** Puts `r` first (dropping an older copy of the same source), keeps the newest 20; returns the list. */
export function pushRecent(envId: string, r: Recent): Recent[] {
  const list = [r, ...loadRecent(envId).filter((x) => x.source !== r.source)].slice(0, RECENT_MAX);
  try {
    localStorage.setItem(recentKey(envId), JSON.stringify(list));
  } catch {
    // storage full or blocked: the list just stays in memory for this view
  }
  return list;
}

export function clearRecent(envId: string) {
  try {
    localStorage.removeItem(recentKey(envId));
  } catch {
    // blocked storage: nothing to clear
  }
}

// --- the agent helper (08 §13) ---------------------------------------------------------------------------------

const rec = (v: unknown) =>
  v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};

/** The `scripts.scratch_run` input of an agent tool call, or null for any other call. */
export function agentScratch(payload: Record<string, unknown>): Record<string, unknown> | null {
  const input = rec(payload.input);
  const tool = typeof payload.tool === "string" ? payload.tool : "";
  if (opOf(tool, input) !== SCRATCH_OPS.run) return null;
  const args = tool === "ops_call" ? rec(input.input) : input;
  return typeof args.source === "string" ? args : null;
}

/** The run id in a `scripts.scratch_run` tool result (the model's wrapped JSON copy). */
export function scratchRunId(content: unknown): string | null {
  if (typeof content !== "string") return null;
  const m = /"run_id":"(inv_[A-Za-z0-9]+)"/.exec(content);
  return m ? m[1] : null;
}
