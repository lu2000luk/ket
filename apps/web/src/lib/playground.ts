// The AI playground's pure helpers (08 §2.5 `/ai/playground`, 04 §15.2 as built Milestone F): which request
// parameters the chosen models support (their catalog capabilities), the parameter form to and from request fields,
// the message editor to and from template messages, and `{{variable}}` filling.
import { type CatalogModel, EFFORTS } from "@/lib/ai";
import type { TemplateMessage } from "@/lib/ai-obs";

export type Turn = { role: "user" | "assistant"; content: string };

/** What the chosen models accept: `null` data is a model the catalog does not describe (an alias, a free name). */
export interface ParamSupport {
  /** temperature, top P, seed, stop and the penalties */
  sampling: boolean;
  /** reasoning effort levels, lowest first; empty: no reasoning model chosen */
  efforts: string[];
  /** false: a chosen model's levels are not known, so every level is offered */
  effortsKnown: boolean;
  /** the default effort the chosen reasoning models share, if known */
  defaultEffort: string | null;
  /** JSON output (`response_format`) */
  json: boolean;
  /** the smallest known output limit, for the max tokens field */
  maxOutput: number | null;
  /** a chosen model the catalog does not describe (or none chosen yet): every control is offered and kept */
  unknown: boolean;
  /** the known models each part does not apply to, for a consequence hint */
  notFor: { sampling: string[]; efforts: string[]; json: string[] };
}

/**
 * The parameters to offer for `models` (name → catalog data or null). A model the catalog does not describe (an
 * alias, a free name) may take anything, so it gets every control; only models known not to take a field hide it.
 */
export function paramSupport(models: [string, CatalogModel["data"] | null][]): ParamSupport {
  const out: ParamSupport = {
    sampling: false,
    efforts: [],
    effortsKnown: models.length > 0,
    defaultEffort: null,
    json: false,
    maxOutput: null,
    unknown: models.length === 0,
    notFor: { sampling: [], efforts: [], json: [] },
  };
  const levels = new Set<string>();
  const defaults = new Set<string | null>();
  for (const [name, d] of models) {
    const caps = d?.capabilities;
    if (!caps) {
      out.unknown = true;
      continue;
    }
    if (caps.includes("sampling_params")) out.sampling = true;
    else out.notFor.sampling.push(name);
    if (caps.includes("reasoning")) {
      if (d.effort_levels?.length) for (const e of d.effort_levels) levels.add(e);
      else out.effortsKnown = false;
      defaults.add(d.default_effort ?? null);
    } else out.notFor.efforts.push(name);
    if (caps.includes("json_schema")) out.json = true;
    else out.notFor.json.push(name);
    if (d.max_output != null) out.maxOutput = Math.min(out.maxOutput ?? d.max_output, d.max_output);
  }
  if (out.unknown) {
    out.sampling = true;
    out.json = true;
    out.effortsKnown = false;
  }
  if (!out.effortsKnown) for (const e of EFFORTS) levels.add(e);
  out.efforts = EFFORTS.filter((e) => levels.has(e));
  const [only] = defaults;
  out.defaultEffort = defaults.size === 1 && only ? only : null;
  return out;
}

/** The parameter form: text as typed, so a half-typed number stays visible. */
export interface ParamForm {
  temperature: string;
  top_p: string;
  max_tokens: string;
  reasoning_effort: string;
  json: boolean;
  seed: string;
  stop: string;
  presence_penalty: string;
  frequency_penalty: string;
  /** fields a loaded preset or prompt set that the form has no control for; sent unchanged */
  extra: Record<string, unknown>;
}

export const EMPTY_PARAMS: ParamForm = {
  temperature: "",
  top_p: "",
  max_tokens: "",
  reasoning_effort: "",
  json: false,
  seed: "",
  stop: "",
  presence_penalty: "",
  frequency_penalty: "",
  extra: {},
};

type NumField =
  | "temperature"
  | "top_p"
  | "max_tokens"
  | "seed"
  | "presence_penalty"
  | "frequency_penalty";

const RANGES: Record<NumField, { min: number; max: number; int?: boolean; sampling: boolean }> = {
  temperature: { min: 0, max: 2, sampling: true },
  top_p: { min: 0, max: 1, sampling: true },
  max_tokens: { min: 1, max: Number.MAX_SAFE_INTEGER, int: true, sampling: false },
  seed: { min: -(2 ** 53) + 1, max: 2 ** 53 - 1, int: true, sampling: true },
  presence_penalty: { min: -2, max: 2, sampling: true },
  frequency_penalty: { min: -2, max: 2, sampling: true },
};

/** Stop sequences: one per line, at most 4 (the OpenAI limit). */
export const stopList = (s: string) =>
  s
    .split("\n")
    .map((x) => x.trim())
    .filter(Boolean)
    .slice(0, 4);

/**
 * The request fields of `form` that `support` applies to (OpenAI Chat names, `ai_playground.run` params), and the
 * fields that are not valid. Fields the chosen models do not take are left out, not sent.
 */
export function toParams(
  form: ParamForm,
  support: ParamSupport,
): { params: Record<string, unknown>; bad: NumField[] } {
  const params: Record<string, unknown> = { ...form.extra };
  const bad: NumField[] = [];
  for (const k of Object.keys(RANGES) as NumField[]) {
    const raw = form[k].trim();
    const r = RANGES[k];
    if (!raw || (r.sampling && !support.sampling)) continue;
    const n = Number(raw);
    if (Number.isNaN(n) || n < r.min || n > r.max || (r.int && !Number.isInteger(n))) bad.push(k);
    else params[k] = n;
  }
  if (support.sampling && stopList(form.stop).length) params.stop = stopList(form.stop);
  // a loaded level the known models do not list still goes to a model the catalog does not describe
  if (form.reasoning_effort && (support.unknown || support.efforts.includes(form.reasoning_effort)))
    params.reasoning_effort = form.reasoning_effort;
  if (form.json && support.json) params.response_format = { type: "json_object" };
  return { params, bad };
}

/** The form for request fields `p` (a preset's or prompt version's params). */
export function fromParams(p: Record<string, unknown> | null | undefined): ParamForm {
  const form: ParamForm = { ...EMPTY_PARAMS, extra: {} };
  for (const [k, v] of Object.entries(p ?? {})) {
    if (k in RANGES && typeof v === "number") form[k as NumField] = String(v);
    else if (k === "stop" && (typeof v === "string" || Array.isArray(v)))
      form.stop = (Array.isArray(v) ? v : [v]).map(String).join("\n");
    else if (k === "reasoning_effort" && typeof v === "string") form.reasoning_effort = v;
    else if (
      k === "response_format" &&
      typeof v === "object" &&
      v !== null &&
      (v as { type?: unknown }).type === "json_object"
    )
      form.json = true;
    else form.extra[k] = v;
  }
  return form;
}

/** The editor (system text + turns) for template messages: system and developer messages join into the system. */
export function fromTemplate(template: TemplateMessage[] | null | undefined): {
  system: string;
  turns: Turn[];
} {
  const system: string[] = [];
  const turns: Turn[] = [];
  for (const m of template ?? []) {
    if (m.role === "system" || m.role === "developer") system.push(m.content);
    else turns.push({ role: m.role === "assistant" ? "assistant" : "user", content: m.content });
  }
  return {
    system: system.join("\n\n"),
    turns: turns.length ? turns : [{ role: "user", content: "" }],
  };
}

/** The template messages of the editor; empty turns are left out. */
export function toTemplate(system: string, turns: Turn[]): TemplateMessage[] {
  return [
    ...(system.trim() ? [{ role: "system", content: system }] : []),
    ...turns.filter((x) => x.content.trim()),
  ];
}

const VAR = /\{\{\s*([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)\s*\}\}/g;

/** `{{name}}` / `{{a.b}}` placeholders of the messages, in first-use order (the server's prompt grammar). */
export function variablesOf(messages: TemplateMessage[]): string[] {
  const out: string[] = [];
  for (const m of messages)
    for (const match of m.content.matchAll(VAR)) if (!out.includes(match[1])) out.push(match[1]);
  return out;
}

/** The messages with each placeholder replaced by its value in `vars` (names without a value stay as typed). */
export function fillVariables(
  messages: TemplateMessage[],
  vars: Record<string, string>,
): TemplateMessage[] {
  return messages.map((m) => ({
    ...m,
    content: m.content.replace(VAR, (all, name: string) => (vars[name] ? vars[name] : all)),
  }));
}

/** A run id for `ai_playground.run` / `ai_playground.stream`: 16 hex characters. */
export function newRunId(): string {
  const b = new Uint8Array(8);
  crypto.getRandomValues(b);
  return Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
}

/** The SSE path of a run, below `/api/v1`. */
export const runStreamPath = (envId: string, runId: string) =>
  `/environments/${encodeURIComponent(envId)}/ai/playground/runs/${runId}/stream`;
