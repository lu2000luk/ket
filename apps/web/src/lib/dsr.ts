// Data subject requests and their public forms (06 §5.6, 14 §13–§21) as the dashboard shows them: the codes of the Ops
// with their labels, and the draft of a form as the builder edits it.
import type { Schemas } from "@ket/api";
import { type MessageKey, t } from "@/lib/i18n";
import type { Look } from "@/lib/widgets";

export const DSR_TYPES = [
  "access",
  "erase",
  "rectify",
  "object",
  "restrict",
  "opt_out_sale",
  "limit_sensitive",
  "appeal",
  "manual",
] as const;
export const DSR_STATUSES = [
  "received",
  "resolving",
  "processing",
  "logically_complete",
  "complete",
  "failed",
  "canceled",
  "rejected",
] as const;
export const JURISDICTIONS = [
  "gdpr",
  "uk_gdpr",
  "ch_fadp",
  "ccpa",
  "us_state",
  "lgpd",
  "pipeda",
  "other",
] as const;
export const SUBMISSION_STATUSES = [
  "needs_review",
  "verified",
  "unverified",
  "accepted",
  "rejected",
  "expired",
  "spam",
] as const;
export const IDENTITY_KINDS = ["email", "app_user_id", "account_id", "phone"] as const;
export const ANSWER_KINDS = [
  "text",
  "textarea",
  "select",
  "multi_select",
  "checkbox",
  "date",
  "file",
] as const;
export const EMAIL_KINDS = [
  "verify",
  "received",
  "accepted",
  "needs_info",
  "rejected",
  "completed",
  "export_ready",
  "export_code",
] as const;

type Group = "t" | "j" | "s" | "k" | "m";
/** The label of a code: request type (`t`), jurisdiction (`j`), submission status (`s`), field kind (`k`), email (`m`). */
export const dsrLabel = (group: Group, code: string | null | undefined): string =>
  code ? t(`dsr.${group}.${code}` as MessageKey) : "—";
export const dsrOptions = (group: Group, codes: readonly string[]) =>
  codes.map((value) => ({ value, label: dsrLabel(group, value) }));

/** Submissions a member still has to decide. */
export const undecided = (status: string | null | undefined) =>
  status === "verified" || status === "needs_review";

export type Texts = Record<string, string>;
export interface RequestType {
  type: string;
  enabled?: boolean;
  label?: Texts;
  help?: Texts;
  jurisdictions?: string[] | null;
  email?: string | null;
  auto_create?: boolean;
}
export interface FormField {
  key: string;
  kind: string;
  label?: Texts;
  help?: Texts;
  required?: boolean;
  types?: string[] | null;
  options?: { value: string; label?: Texts }[];
  maps_to?: string | null;
}
export interface FormParts {
  name: string;
  slug: string;
  request_types: RequestType[];
  fields: FormField[];
  verification: {
    email: string;
    user_token: string;
    manual: boolean;
    link_ttl_s: number;
    code_ttl_s: number;
    code_attempts: number;
    expires_s: number;
  };
  jurisdictions: {
    selector: string;
    fixed: string | null;
    enabled: string[];
    notes: Record<string, Texts>;
    deadlines: Record<string, Record<string, { days: number; business?: boolean }>>;
  };
  content: Record<string, { strings?: Texts; emails?: Record<string, Texts> }>;
  locales: string[];
  theme: Pick<Look, "scheme" | "accent" | "background" | "contrast" | "radius" | "font"> & {
    logo?: string;
    logo_data?: string;
  };
  protection: {
    captcha: { integration: string | null; mode: string };
    rate: Record<string, number>;
    allowed_origins: string[];
    min_fill_s: number;
    max_answer_bytes: number;
    max_file_bytes: number;
    max_files: number;
    max_downloads: number;
  };
  routing: {
    notify: { integration: string; on: string[] }[];
    auto_create: boolean;
    assignee_member_id: string | null;
  };
}
export type DataRequestForm = Omit<Schemas["DataRequestForm"], keyof FormParts> & FormParts;
export type Submission = Schemas["DataRequestSubmission"];
export type SubmissionDetail = Schemas["DataRequestSubmissionDetail"];
export type Preview = Schemas["DsrFormsPreviewOutput"];
export type EmbedCode = Schemas["DsrFormsEmbedCodeOutput"];

/** What a panel of the builder gets: the draft, a change of one part, and the language its texts are edited in. */
export interface PartProps {
  form: DataRequestForm;
  set: <K extends keyof FormParts>(part: K, value: FormParts[K]) => void;
  locale: string;
}

/** `null` is "not set" in a stored form, and refused in the update of most settings: left out, the default applies. */
export function sendable<T>(value: T): T {
  if (Array.isArray(value)) return value.map(sendable) as T;
  if (value && typeof value === "object")
    return Object.fromEntries(
      Object.entries(value)
        .filter(([, v]) => v !== null && v !== undefined)
        .map(([k, v]) => [k, sendable(v)]),
    ) as T;
  return value;
}

/** Texts with `locale` set, or without it when `text` is empty. */
export function withText(texts: Texts | undefined, locale: string, text: string): Texts {
  const { [locale]: _, ...rest } = texts ?? {};
  return text === "" ? rest : { ...rest, [locale]: text };
}

/** A free field key from a label (`Order number` → `order_number`, then `order_number_2`). */
export function freeKey(base: string, taken: readonly string[]): string {
  const key =
    base
      .toLowerCase()
      .normalize("NFKD")
      .replace(/[̀-ͯ]/g, "")
      .replace(/[^a-z0-9]+/g, "_")
      .replace(/^[^a-z]+|_+$/g, "")
      .slice(0, 36) || "field";
  if (!taken.includes(key)) return key;
  let n = 2;
  while (taken.includes(`${key}_${n}`)) n++;
  return `${key}_${n}`;
}

/** An origin (`https://example.com`) from what was typed or pasted, null when it is none. */
export function originOf(text: string): string | null {
  const v = text.trim();
  if (!v) return null;
  try {
    const u = new URL(/^https?:\/\//i.test(v) ? v : `https://${v}`);
    return /^[\w.:[\]-]+$/.test(u.host) ? u.origin : null;
  } catch {
    return null;
  }
}

/** Whole days until `at` (negative: past it). */
export const daysLeft = (at: string, now = Date.now()) =>
  Math.ceil((Date.parse(at) - now) / 86_400_000);

/** The Liquid variables of each email (`Ket.DataRequests.Mail`). */
export const EMAIL_VARS: Record<string, string[]> = {
  verify: ["app", "request", "verify_url", "code", "valid"],
  received: ["app", "request", "deadline", "status_url"],
  accepted: ["app", "request", "deadline", "status_url"],
  needs_info: ["app", "request", "message", "deadline", "status_url"],
  rejected: ["app", "request", "reason", "status_url"],
  completed: ["app", "request", "type", "note", "no_data"],
  export_ready: ["app", "request", "deadline", "download_url"],
  export_code: ["app", "request", "code"],
};

/** The name of a language tag in English, the tag where it has none. */
export function languageName(tag: string): string {
  try {
    return new Intl.DisplayNames(["en"], { type: "language" }).of(tag) ?? tag;
  } catch {
    return tag;
  }
}
