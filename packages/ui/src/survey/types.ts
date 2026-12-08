// Survey definitions as `/f/v1/evaluate` (`include: ["surveys"]`) serves them (06 §3.5), the answers a response
// carries, and the logic walk. `path` follows the same rules as the server's `Ket.Feedback.Surveys.path/2`: after
// each question its first rule that holds jumps forward (or ends the survey), else the next question follows.

export type QuestionType =
  | "nps"
  | "csat"
  | "ces"
  | "rating"
  | "single_choice"
  | "multi_choice"
  | "open_text"
  /** a UI Kit kit's custom input type (19 §9.2) */
  | `custom:${string}`;

export interface LogicRule {
  if: "answered" | "skipped" | "eq" | "neq" | "lt" | "lte" | "gt" | "gte" | "is" | "is_not";
  /** The score (eq … gte) or choice value (is, is_not) compared. */
  value?: number | string;
  /** A later question's id, or "end". */
  goto: string;
}

export interface SurveyQuestion {
  id: string;
  type: QuestionType;
  prompt: string;
  required?: boolean;
  /** rating: 2..10 (default 5). */
  scale?: number;
  low_label?: string;
  high_label?: string;
  choices?: { value: string; label: string }[];
  /** Choice questions: an "Other" choice (value "other") with a text field, answered as `"<id>.other"`. */
  other?: boolean;
  /** multi_choice: an exclusive "None of these" (value "none"). */
  none?: boolean;
  /** rating: numbers (default) or stars. */
  display?: "numbers" | "stars";
  /** open_text. */
  placeholder?: string;
  logic?: LogicRule[];
  /** custom types: the question's settings and the answer's JSON Schema */
  settings?: Record<string, unknown>;
  value_schema?: unknown;
}

/** One survey in the SDK form (what `/f/v1/evaluate` returns under `surveys`). */
export interface SurveyDef {
  id: string;
  key?: string;
  name?: string;
  description?: string | null;
  questions: SurveyQuestion[];
}

/** A custom type's answer is any JSON value its kit's value schema allows. */
export type Answer = number | string | string[] | boolean | Record<string, unknown> | unknown[];
/** `{question_id: answer}`; an Other choice's text under `"<id>.other"`. */
export type Answers = Record<string, Answer>;

/** Where a survey's response goes: `@ket/js` sends it as a `ket.feedback` item with `source = "survey"`. */
export interface SurveyClient {
  submit(survey: SurveyDef, answers: Answers): Promise<unknown>;
}

/** The answer scale of a scored question, low to high; null for choice and text questions. */
export function scaleOf(q: Pick<SurveyQuestion, "type" | "scale">): number[] | null {
  const range = (lo: number, hi: number) => Array.from({ length: hi - lo + 1 }, (_, i) => lo + i);
  if (q.type === "nps") return range(0, 10);
  if (q.type === "csat") return range(1, 5);
  if (q.type === "ces") return range(1, 7);
  if (q.type === "rating") return range(1, q.scale ?? 5);
  return null;
}

/** Whether rule `r` holds for answer `v` (undefined: not answered). */
export function holds(r: LogicRule, v: Answer | undefined): boolean {
  if (r.if === "answered") return v !== undefined;
  if (r.if === "skipped") return v === undefined;
  if (v === undefined) return false;
  const x = r.value;
  switch (r.if) {
    case "is":
      return Array.isArray(v) ? v.includes(x as string) : v === x;
    case "is_not":
      return !holds({ ...r, if: "is" }, v);
    case "eq":
      return v === x;
    case "neq":
      return v !== x;
    case "lt":
      return typeof v === "number" && v < (x as number);
    case "lte":
      return typeof v === "number" && v <= (x as number);
    case "gt":
      return typeof v === "number" && v > (x as number);
    case "gte":
      return typeof v === "number" && v >= (x as number);
  }
}

/** The index of the question after `i` for these answers, or -1 when the survey ends there. */
export function nextIndex(qs: SurveyQuestion[], i: number, answers: Answers): number {
  const rule = (qs[i].logic ?? []).find((r) => holds(r, answers[qs[i].id]));
  if (!rule) return i + 1 < qs.length ? i + 1 : -1;
  if (rule.goto === "end") return -1;
  const j = qs.findIndex((q, k) => k > i && q.id === rule.goto);
  return j;
}

/** The ids of the questions a respondent with `answers` is shown, in order. */
export function path(qs: SurveyQuestion[], answers: Answers): string[] {
  const out: string[] = [];
  for (let i = qs.length ? 0 : -1; i >= 0; i = nextIndex(qs, i, answers)) out.push(qs[i].id);
  return out;
}

/** The answers that reach the server: those on the path, and an Other text only with Other picked. */
export function pathAnswers(qs: SurveyQuestion[], answers: Answers): Answers {
  const seen = new Set(path(qs, answers));
  const out: Answers = {};
  for (const [k, v] of Object.entries(answers)) {
    const base = k.endsWith(".other") ? k.slice(0, -6) : null;
    if (base === null) {
      if (seen.has(k)) out[k] = v;
    } else if (seen.has(base)) {
      const a = answers[base];
      if (a === "other" || (Array.isArray(a) && a.includes("other"))) out[k] = v;
    }
  }
  return out;
}
