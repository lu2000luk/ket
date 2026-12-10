// Form platform sources of a survey (14 Part B): the mapping a survey keeps of its platform form and the checks the
// server runs on it (Ket.Feedback.Imports.entry_error/1, unique ids, one respondent, 1-20 mapped questions), so the
// editor shows a problem before Save.

export const PLATFORMS: Record<string, string> = {
  typeform: "Typeform",
  google_forms: "Google Forms",
  tally: "Tally",
  jotform: "Jotform",
  surveymonkey: "SurveyMonkey",
  formbricks: "Formbricks",
  limesurvey: "LimeSurvey",
  fillout: "Fillout",
  form_webhook: "Form webhook",
};
export const platformName = (kind: string | null | undefined) =>
  kind ? (PLATFORMS[kind] ?? kind) : "";

/** Ket question types a platform question can map to, then the two that import nothing as an answer. */
export const MAPPED_TYPES = [
  "nps",
  "csat",
  "ces",
  "rating",
  "single_choice",
  "multi_choice",
  "open_text",
] as const;
export const ENTRY_TYPES = [...MAPPED_TYPES, "respondent", "skip"] as const;
export type EntryType = (typeof ENTRY_TYPES)[number];

export interface FormChoice {
  label: string;
  value: string;
}

/** One platform question and what it becomes in Ket. */
export interface MappingEntry {
  ref: string;
  type: string;
  id?: string | null;
  title?: string | null;
  /** the platform's question kind (read only) */
  kind?: string | null;
  low?: number | null;
  high?: number | null;
  choices?: FormChoice[] | null;
}

export interface Respondent {
  param: string;
  kind: "app_user_id" | "distinct_id" | "email";
  signed: boolean;
}

/** `surveys.external`: the survey's link to its platform form. */
export interface External {
  integration: string;
  kind: string;
  form_id: string;
  title?: string | null;
  url?: string | null;
  link_url?: string | null;
  prefill_url?: string | null;
  mapping: MappingEntry[];
  respondent: Respondent;
  store_respondent_email?: boolean;
  pending?: string[];
  changed?: string[];
  push?: { status: string; url?: string; error?: string; at?: string };
  last_response_at?: string | null;
  last_error?: string | null;
  linked_at?: string;
}

const ID = /^[a-z][a-z0-9_]{0,31}$/;
const PARAM = /^[A-Za-z][A-Za-z0-9_.-]{0,63}$/;

export const isMapped = (e: Pick<MappingEntry, "type">) =>
  (MAPPED_TYPES as readonly string[]).includes(e.type);

const points = (e: MappingEntry) =>
  Number.isInteger(e.low) && Number.isInteger(e.high) ? (e.high ?? 0) - (e.low ?? 0) + 1 : null;

/** Why entry `e` cannot be imported as its type, or null. */
export function entryError(e: MappingEntry): string | null {
  if (e.type === "skip" || e.type === "respondent") return null;
  if (!isMapped(e)) return `unknown type ${e.type}`;
  if (!e.id || !ID.test(e.id))
    return "the id starts with a letter: lowercase letters, digits and _";
  const n = points(e);
  switch (e.type) {
    case "nps":
      return e.low === 0 && e.high === 10 ? null : "NPS needs a 0-10 scale";
    case "csat":
      return n === 5 ? null : "CSAT needs a 5-point scale";
    case "ces":
      return n === 7 ? null : "Effort needs a 7-point scale";
    case "rating":
      return n !== null && n >= 2 && n <= 10 ? null : "a rating needs 2 to 10 points";
    case "single_choice":
    case "multi_choice": {
      const cs = e.choices ?? [];
      if (cs.length < 2 || cs.length > 20) return "a choice question needs 2 to 20 choices";
      return cs.every((c) => ID.test(c.value)) ? null : "invalid choice value";
    }
    default:
      return null;
  }
}

/** The type a platform question can take: the ones its scale or choices fit, plus open text, respondent, skip. */
export function typesFor(e: MappingEntry): EntryType[] {
  return ENTRY_TYPES.filter(
    (t) =>
      ["open_text", "respondent", "skip"].includes(t) ||
      entryError({ ...e, type: t, id: "x" }) === null,
  );
}

export interface MappingProblems {
  /** per platform ref */
  entries: Record<string, string>;
  /** about the whole mapping */
  mapping: string | null;
}

export function mappingProblems(entries: MappingEntry[]): MappingProblems {
  const out: Record<string, string> = {};
  for (const e of entries) {
    const p = entryError(e);
    if (p) out[e.ref] = p;
  }
  const mapped = entries.filter(isMapped);
  const seen = new Map<string, string>();
  for (const e of mapped) {
    if (!e.id) continue;
    if (seen.has(e.id)) out[e.ref] ??= `the id ${e.id} is taken`;
    else seen.set(e.id, e.ref);
  }
  let mapping: string | null = null;
  if (mapped.length === 0) mapping = "map at least one question of the form";
  else if (mapped.length > 20) mapping = "at most 20 questions can be mapped";
  else if (entries.filter((e) => e.type === "respondent").length > 1)
    mapping = "at most one question holds the respondent";
  return { entries: out, mapping };
}

export const respondentProblem = (r: Respondent): string | null =>
  PARAM.test(r.param)
    ? null
    : "letters, digits, _ . - and up to 64 characters, starting with a letter";

/** A Ket id from a platform title: the server's proposal shape, for a type switched in the editor. */
export function slug(title: string | null | undefined, taken: Set<string>): string {
  const base =
    (title ?? "")
      .toLowerCase()
      .normalize("NFKD")
      .replace(/[^a-z0-9]+/g, "_")
      .replace(/^_+|_+$/g, "")
      .replace(/^[^a-z]+/, "")
      .slice(0, 28) || "q";
  let id = base;
  for (let n = 2; taken.has(id); n++) id = `${base.slice(0, 28)}_${n}`;
  return id;
}

/** What `surveys.link_form` / `surveys.update_mapping` take: the editable fields only. */
export const mappingInput = (entries: MappingEntry[]) =>
  entries.map((e) => ({
    ref: e.ref,
    type: e.type,
    ...(isMapped(e) ? { id: e.id ?? "" } : {}),
    ...(e.title ? { title: e.title } : {}),
    ...(e.type.endsWith("_choice") && e.choices?.length ? { choices: e.choices } : {}),
  }));
