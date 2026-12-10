// Feedback, cluster, survey and settings shapes of the feedback Ops (06 §3) and the helpers the feedback pages
// share: sentiment option validation (06 §3.6, the same rules as Ket.Feedback.Sentiment) and survey math.
import type { BadgeProps } from "@/components/ui/badge";
import type { External } from "@/lib/forms";

export const STATUSES = ["new", "triaged", "in_progress", "closed", "spam"] as const;
export type Status = (typeof STATUSES)[number];
export const BUILTIN_KINDS = ["bug", "idea", "praise", "question", "other"];
export const SOURCES = ["widget", "api", "crash_dialog", "survey", "estimated", "email"];

export interface SentimentOption {
  value: string;
  label: string;
  icon?: string | null;
  score: number;
}

export interface FeedbackItem {
  id: string;
  env_id: string;
  source: string;
  kind: string;
  status: Status;
  priority: number | null;
  category: string | null;
  tags: string[];
  assignee_member_id: string | null;
  message: string | null;
  rating: number | null;
  rating_scale: number | null;
  sentiment: { value: string; label: string; score: number } | null;
  estimated_score: number | null;
  email: string | null;
  url: string | null;
  user_id: string | null;
  app_user_id: string | null;
  anonymous_id: string | null;
  identity_verified: boolean;
  session_id: string | null;
  crash_id: string | null;
  issue_id: string | null;
  event_id: string | null;
  ai_conversation_id: string | null;
  ai_message_id: string | null;
  ai_request_id: string | null;
  has_screenshot: boolean;
  screenshot_url?: string | null;
  metadata: Record<string, unknown>;
  ai: {
    category: string | null;
    sentiment_value: string | null;
    sentiment_score: number | null;
    urgency: number | null;
    summary: string | null;
    language: string | null;
  } | null;
  cluster_id: string | null;
  survey_id: string | null;
  ai_triaged_at: string | null;
  inserted_at: string;
  updated_at: string;
}

export interface FeedbackPage {
  feedback: FeedbackItem[];
  next: string | null;
}

export interface Cluster {
  id: string;
  env_id: string;
  title: string;
  summary: string | null;
  size: number;
  status: "open" | "closed" | "merged";
  title_edited: boolean;
  issue_id: string | null;
  merged_into_id: string | null;
  inserted_at: string;
  updated_at: string;
}

export interface FeedbackSettingsFields {
  sentiment_options?: SentimentOption[] | null;
  kinds?: string[] | null;
  email_field?: boolean | null;
  screenshots?: boolean | null;
  consent_text?: string | null;
  ai_triage?: boolean | null;
  ai_triage_daily_cap?: number | null;
  cluster_threshold?: number | null;
  survey_cooldown_days?: number | null;
  /** the widgets' look (widget studio, `@ket/ui` `Look`) */
  look?: import("@ket/ui/feedback").Look | null;
}

export interface FeedbackSettings {
  project_id: string;
  env_id: string | null;
  scope: "project" | "env";
  stored: FeedbackSettingsFields;
  effective: FeedbackSettingsFields & { version?: string };
  source: "env" | "project" | "builtin";
}

export const QUESTION_TYPES = [
  "nps",
  "csat",
  "ces",
  "rating",
  "single_choice",
  "multi_choice",
  "open_text",
] as const;
export type BuiltinType = (typeof QUESTION_TYPES)[number];
/** A built-in type, or a survey kit's custom input type (19 §9.2). */
export type QuestionType = BuiltinType | `custom:${string}`;

export const isCustom = (type: string): type is `custom:${string}` => type.startsWith("custom:");

/** A survey kit's custom input type (`kit_custom` of a kit version's output). */
export interface CustomType {
  label: string;
  settings_schema?: JsonSchema | null;
  value_schema?: unknown;
}

/** The JSON Schema parts the settings form reads. */
export interface JsonSchema {
  type?: string | string[];
  title?: string;
  description?: string;
  enum?: unknown[];
  properties?: Record<string, JsonSchema>;
  required?: string[];
  items?: JsonSchema;
  minimum?: number;
  maximum?: number;
}

export interface Question {
  id: string;
  type: QuestionType;
  prompt: string;
  required?: boolean;
  scale?: number;
  low_label?: string;
  high_label?: string;
  choices?: { value: string; label: string }[];
  sentiment_options?: SentimentOption[];
  /** choice questions: an "Other" choice (value `other`) with a text field */
  other?: boolean;
  /** multi_choice: an exclusive "None of these" (value `none`) */
  none?: boolean;
  /** rating: numbers (default) or stars */
  display?: "numbers" | "stars";
  /** open_text */
  placeholder?: string;
  logic?: LogicRule[];
  /** custom types: the question's settings and the kit's answer schema */
  settings?: Record<string, unknown>;
  value_schema?: unknown;
}

export type LogicOp =
  | "answered"
  | "skipped"
  | "eq"
  | "neq"
  | "lt"
  | "lte"
  | "gt"
  | "gte"
  | "is"
  | "is_not";

/** After its question: when `if` (with `value`) holds, go to `goto` (a later question id or "end"). */
export interface LogicRule {
  if: LogicOp;
  value?: number | string;
  goto: string;
}

export type SurveyStatus = "draft" | "active" | "paused" | "completed";

export interface SurveyState {
  env_id: string;
  survey_id: string;
  status: SurveyStatus;
  targeting: { when?: string | null; percentage?: number } | null;
  starts_at: string | null;
  ends_at: string | null;
  updated_at: string | null;
}

export interface Survey {
  id: string;
  project_id: string;
  key: string;
  name: string;
  description: string | null;
  type: string | null;
  questions: Question[];
  /** the UI Kit template and input kit that render it (19 §9.2) */
  ui?: { template?: string; kit?: string } | null;
  archived: boolean;
  /** set while the survey's questions and responses come from a form platform (14 §10) */
  external?: External | null;
  states?: SurveyState[];
  inserted_at: string;
  updated_at: string;
}

export interface QuestionResult {
  id: string;
  type: string;
  answered: number;
  distribution?: Record<string, number>;
  promoters?: number;
  passives?: number;
  detractors?: number;
  nps?: number | null;
  csat?: number | null;
  average?: number | null;
}

export interface SurveyResults {
  survey_id: string;
  responses: number;
  /** test responses (surveys.submit_test), left out of the rest unless include_test */
  test_responses?: number;
  questions: QuestionResult[];
  sentiment: { average_score: number | null; counts: Record<string, number> };
}

export interface Member {
  id: string;
  email: string;
  name: string | null;
}

export function statusVariant(s: string): BadgeProps["variant"] {
  if (s === "new") return "info";
  if (s === "in_progress") return "warning";
  if (s === "closed") return "success";
  if (s === "spam") return "error";
  return "secondary";
}

/** Badge tone of a 0..1 sentiment score: worst third red, best third green. */
export function scoreVariant(score: number | null | undefined): BadgeProps["variant"] {
  if (score == null) return "outline";
  if (score < 1 / 3) return "error";
  if (score > 2 / 3) return "success";
  return "secondary";
}

// --- sentiment options (06 §3.6) --------------------------------------------------------------------------------

export const VALUE_RE = /^[a-z][a-z0-9_]{0,31}$/;
export const BUILTIN_OPTIONS: SentimentOption[] = [
  { value: "negative", label: "Negative", icon: "thumbs-down", score: 0 },
  { value: "neutral", label: "Neutral", icon: null, score: 0.5 },
  { value: "positive", label: "Positive", icon: "thumbs-up", score: 1 },
];

export type OptionError =
  | "count"
  | "value"
  | "value_dup"
  | "label"
  | "icon"
  | "score"
  | "score_dup";

/**
 * Problems of an option list, by row (`-1` for the whole list); empty when it is valid. Mirrors
 * Ket.Feedback.Sentiment.validate/1: 2..10 options, value unique and matching the pattern, label 1..40, icon ≤ 16,
 * score finite in [0, 1] and unique.
 */
export function validateOptions(opts: SentimentOption[]): { row: number; error: OptionError }[] {
  const out: { row: number; error: OptionError }[] = [];
  if (opts.length < 2 || opts.length > 10) out.push({ row: -1, error: "count" });
  const values = new Set<string>();
  const scores = new Set<number>();
  opts.forEach((o, row) => {
    if (!VALUE_RE.test(o.value)) out.push({ row, error: "value" });
    else if (values.has(o.value)) out.push({ row, error: "value_dup" });
    values.add(o.value);
    const label = o.label.trim();
    if (label.length < 1 || [...label].length > 40) out.push({ row, error: "label" });
    if (o.icon && [...o.icon].length > 16) out.push({ row, error: "icon" });
    if (!Number.isFinite(o.score) || o.score < 0 || o.score > 1) out.push({ row, error: "score" });
    else if (scores.has(o.score)) out.push({ row, error: "score_dup" });
    scores.add(o.score);
  });
  return out;
}

/** The list as the Op takes it: trimmed labels, empty icons dropped. */
export function cleanOptions(opts: SentimentOption[]): SentimentOption[] {
  return opts.map((o) => {
    const icon = o.icon?.trim();
    return { value: o.value, label: o.label.trim(), ...(icon ? { icon } : {}), score: o.score };
  });
}

/** Thumbs widgets show the lowest- and highest-score options (06 §3.6). */
export function thumbs(opts: SentimentOption[]): [SentimentOption, SentimentOption] | null {
  if (opts.length < 2) return null;
  const sorted = [...opts].sort((a, b) => a.score - b.score);
  return [sorted[0], sorted[sorted.length - 1]];
}

// --- surveys ----------------------------------------------------------------------------------------------------

/** The answer scale of a scored question, low to high; null for choice and text questions. */
export function scaleOf(q: Pick<Question, "type" | "scale">): number[] | null {
  const range = (lo: number, hi: number) => Array.from({ length: hi - lo + 1 }, (_, i) => lo + i);
  if (q.type === "nps") return range(0, 10);
  if (q.type === "csat") return range(1, 5);
  if (q.type === "ces") return range(1, 7);
  if (q.type === "rating") return range(1, q.scale ?? 5);
  return null;
}

/** The values a choice question takes: its choices, then `other` / `none` when offered. */
export function choiceValues(q: Question): string[] {
  return [
    ...(q.choices ?? []).map((c) => c.value),
    ...(q.other ? ["other"] : []),
    ...(q.type === "multi_choice" && q.none ? ["none"] : []),
  ];
}

/**
 * Distribution bars in answer order: the scale for scored questions, the choices (then Other, None and unknown
 * answers) else. `reserved` labels the `other` / `none` values.
 */
export function distributionRows(
  q: Question | undefined,
  r: QuestionResult,
  reserved: { other: string; none: string } = { other: "Other", none: "None of these" },
): [string, number][] {
  const d = r.distribution ?? {};
  const scale = q ? scaleOf(q) : null;
  const keys = scale ? scale.map(String) : q ? choiceValues(q) : [];
  for (const k of Object.keys(d)) if (!keys.includes(k)) keys.push(k);
  const label = (k: string) =>
    q?.choices?.find((c) => c.value === k)?.label ??
    (k === "other" || k === "none" ? reserved[k] : k);
  return keys.map((k) => [label(k), d[k] ?? 0]);
}

/** The logic operators a question type takes, in menu order. */
export function logicOps(type: QuestionType): LogicOp[] {
  if (type === "open_text" || isCustom(type)) return ["answered", "skipped"];
  if (type === "single_choice" || type === "multi_choice")
    return ["is", "is_not", "answered", "skipped"];
  return ["eq", "neq", "lt", "lte", "gt", "gte", "answered", "skipped"];
}

/** Whether operator `op` compares against a value. */
export const opTakesValue = (op: LogicOp) => op !== "answered" && op !== "skipped";

/** A question id from its prompt (`how_likely_are_you`), unique among `taken`; `fallback` when nothing is left. */
export function idFromPrompt(prompt: string, taken: Set<string>, fallback: string): string {
  const base =
    prompt
      .toLowerCase()
      .normalize("NFKD")
      .replace(/[^a-z0-9]+/g, "_")
      .replace(/^[^a-z]+/, "")
      .slice(0, 28)
      .replace(/_+$/, "") || fallback;
  let id = base;
  for (let n = 2; taken.has(id); n++) id = `${base}_${n}`;
  return id;
}

/** A blank question of `type` with id `id`. */
export function newQuestion(type: QuestionType, id: string): Question {
  const q: Question = { id, type, prompt: "", required: type !== "open_text" };
  if (isCustom(type)) q.settings = {};
  if (type === "rating") q.scale = 5;
  if (type === "single_choice" || type === "multi_choice")
    q.choices = [
      { value: "option_1", label: "" },
      { value: "option_2", label: "" },
    ];
  return q;
}

/** A question id not used in `qs` (`q1`, `q2`, …). */
export function nextQuestionId(qs: Question[]): string {
  const used = new Set(qs.map((q) => q.id));
  let n = qs.length + 1;
  while (used.has(`q${n}`)) n++;
  return `q${n}`;
}

/** First problem of a question list (client-side, before surveys.create/update); null when it can be sent. */
export function questionsProblem(qs: Question[]): { index: number; problem: string } | null {
  if (qs.length < 1 || qs.length > 20) return { index: -1, problem: "count" };
  const ids = new Set<string>();
  for (const [index, q] of qs.entries()) {
    if (!VALUE_RE.test(q.id) || ids.has(q.id)) return { index, problem: "id" };
    ids.add(q.id);
    if (q.prompt.trim() === "") return { index, problem: "prompt" };
    if (q.type === "single_choice" || q.type === "multi_choice") {
      const cs = q.choices ?? [];
      const vs = new Set(cs.map((c) => c.value));
      if (cs.length < 2 || cs.length > 20 || vs.size !== cs.length)
        return { index, problem: "choices" };
      if (cs.some((c) => !VALUE_RE.test(c.value) || c.label.trim() === ""))
        return { index, problem: "choices" };
    }
    if (q.other && (q.choices ?? []).some((c) => c.value === "other"))
      return { index, problem: "choices" };
    if (q.type === "multi_choice" && q.none && (q.choices ?? []).some((c) => c.value === "none"))
      return { index, problem: "choices" };
    if (logicProblem(qs, index)) return { index, problem: "logic" };
    // only rating/csat send overrides (cleanQuestion), so a hidden stale override never blocks Save
    if (
      (q.type === "rating" || q.type === "csat") &&
      q.sentiment_options &&
      validateOptions(q.sentiment_options).length > 0
    )
      return { index, problem: "sentiment" };
  }
  return null;
}

/** Whether a logic rule of question `i` no longer fits: a target not after it, or a value it cannot take. */
function logicProblem(qs: Question[], i: number): boolean {
  return (qs[i].logic ?? []).some((r) => !ruleFits(qs, i, r));
}

function ruleFits(qs: Question[], i: number, r: LogicRule): boolean {
  const q = qs[i];
  const scale = scaleOf(q);
  return (
    logicOps(q.type).includes(r.if) &&
    (r.goto === "end" || qs.slice(i + 1).some((x) => x.id === r.goto)) &&
    (!opTakesValue(r.if) ||
      (scale ? scale.includes(r.value as number) : choiceValues(q).includes(r.value as string)))
  );
}

/**
 * Drops the logic rules a reorder, delete or option change broke (a target no longer after the question, a value
 * it no longer takes), so the editor never holds a rule Save would refuse. Unchanged questions keep their identity.
 */
export function fitLogic<T extends Question>(qs: T[]): T[] {
  let changed = false;
  const out = qs.map((q, i) => {
    if (!q.logic?.length) return q;
    const logic = q.logic.filter((r) => ruleFits(qs, i, r));
    if (logic.length === q.logic.length) return q;
    changed = true;
    return { ...q, logic: logic.length ? logic : undefined };
  });
  return changed ? out : qs;
}

/** Keeps only the fields a question type takes, so a type change does not send stale ones. */
export function cleanQuestion(q: Question): Question {
  const out: Question = { id: q.id, type: q.type, prompt: q.prompt.trim(), required: !!q.required };
  const scored = scaleOf(q) !== null;
  const choice = q.type === "single_choice" || q.type === "multi_choice";
  if (q.type === "rating") out.scale = q.scale ?? 5;
  if (q.type === "rating" && q.display === "stars") out.display = "stars";
  if (scored && q.low_label?.trim()) out.low_label = q.low_label.trim();
  if (scored && q.high_label?.trim()) out.high_label = q.high_label.trim();
  if (choice)
    out.choices = (q.choices ?? []).map((c) => ({ value: c.value, label: c.label.trim() }));
  if (choice && q.other) out.other = true;
  if (q.type === "multi_choice" && q.none) out.none = true;
  if (q.type === "open_text" && q.placeholder?.trim()) out.placeholder = q.placeholder.trim();
  if (isCustom(q.type)) {
    out.settings = q.settings ?? {};
    if (q.value_schema !== undefined) out.value_schema = q.value_schema;
  }
  if ((q.type === "rating" || q.type === "csat") && q.sentiment_options)
    out.sentiment_options = cleanOptions(q.sentiment_options);
  if (q.logic?.length)
    out.logic = q.logic.map((r) =>
      opTakesValue(r.if) ? { if: r.if, value: r.value, goto: r.goto } : { if: r.if, goto: r.goto },
    );
  return out;
}

/** A `[a-z][a-z0-9_-]` survey key from a name. */
export function keyFromName(name: string): string {
  const k = name
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^[^a-z]+/, "")
    .replace(/-+$/, "")
    .slice(0, 64);
  return k;
}

export const memberName = (m: Member | undefined, id: string) => m?.name || m?.email || id;

/** A row checkbox label: messages run to 10,000 chars, a screen reader needs the start only. */
export function rowLabel(text: string): string {
  return text.length > 60 ? `${text.slice(0, 60)}…` : text;
}
