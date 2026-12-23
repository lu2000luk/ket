// Legal documents, signatures, public policies and request pages (plan 22 §11–§18) as the dashboard shows them: the
// answers of the Ops with their labels, the lint of a template's text and the shapes the editors work on.
import type { Schemas } from "@ket/api";
import type { EditorMarker, KexCompletion } from "@/components/editor/monaco";
import type { Tone } from "@/components/status-badge";
import { ApiError } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";

/** The server sends every property of an answer (null says "none"), which the generated types leave optional. */
type Sent<T> = T extends (infer U)[]
  ? Sent<U>[]
  : T extends object
    ? { [K in keyof T]-?: Sent<T[K]> }
    : T;

export type LegalDocument = Sent<Schemas["LegalDocument"]>;
export type DocumentDetail = Omit<
  Sent<Schemas["LegalDocumentDetail"]>,
  "document" | "envelope" | "version"
> & {
  document: LegalDocument;
  envelope: Pick<Envelope, "id" | "status" | "sent_at" | "completed_at" | "expires_at"> | null;
  version: DocumentVersion | null;
};
export type DocumentVersion = Sent<NonNullable<Schemas["LegalDocumentVersion"]>>;
export type FactChange = Sent<Schemas["LegalFactChange"]>;
export type Party = Sent<Schemas["LegalParty"]>;
export type LegalTemplate = Sent<Schemas["LegalTemplate"]>;
export interface VarSchema {
  type?: string;
  description?: string;
  default?: unknown;
  enum?: string[];
  items?: { type?: string; maxLength?: number };
  minimum?: number;
  maximum?: number;
  maxLength?: number;
  [k: string]: unknown;
}
export interface TemplateContent {
  default_locale: string;
  locales: Record<string, { title: string; body: string }>;
  vars_schema: {
    type?: string;
    properties?: Record<string, VarSchema>;
    required?: string[];
    [k: string]: unknown;
  };
  filled_by: Record<string, "owner" | "party" | "public">;
}
export type TemplateDetail = Omit<Sent<Schemas["LegalTemplateDetail"]>, "content"> & {
  content: TemplateContent;
};
export type TemplatePreview = Sent<Schemas["LegalTemplatePreview"]>;
export interface Signer {
  id: string;
  role: "owner" | "party" | "witness" | "cc";
  name: string | null;
  email: string | null;
  title: string | null;
  member_id: string | null;
  auto: boolean;
  status: string;
  position: number;
  verification: string;
  access_code: boolean;
  locked: boolean;
  reason: string | null;
  reminders: number;
  signature_kind: string | null;
  notified_at: string | null;
  opened_at: string | null;
  signed_at: string | null;
  declined_at: string | null;
}
export interface PlacedField {
  key?: string;
  /** the signer's id */
  signer?: string;
  kind: FieldKind;
  page: number;
  x: number;
  y: number;
  w: number;
  h: number;
  label?: string | null;
  required?: boolean;
}
export type Envelope = Omit<Sent<Schemas["LegalEnvelope"]>, "signers" | "fields"> & {
  signers: Signer[];
  fields: PlacedField[];
};
export type TrailEvent = Omit<
  Sent<NonNullable<Schemas["LegalEnvelopeTrail"]["events"]>[number]>,
  "details"
> & { details: Record<string, unknown> };
export type Verification = Sent<Schemas["LegalEnvelopeVerification"]>;
export type Subprocessor = Sent<NonNullable<Schemas["LegalSubprocessor"]>>;
export type Activity = Sent<NonNullable<Schemas["LegalProcessingActivity"]>>;
export type LegalSettings = Omit<
  Sent<Schemas["LegalSettings"]>,
  "company" | "page" | "signing" | "legal_bases"
> & {
  company: Record<string, string | null>;
  page: {
    theme?: Record<string, unknown> | null;
    texts?: Record<string, Record<string, string>> | null;
    allowed_origins?: string[] | null;
    subscriptions?: boolean | null;
    confirmations_per_hour?: number | null;
  };
  signing: Record<string, unknown>;
  legal_bases: Record<string, string | null>;
};
export type LegalRequest = Omit<Sent<Schemas["LegalRequest"]>, "vars" | "custom"> & {
  vars: Record<string, unknown> | null;
  custom: Record<string, unknown> | null;
};
export type AssistResult = Sent<Schemas["LegalAssistResult"]>;

export const DOC_TYPES = [
  "dpa",
  "baa",
  "subprocessors",
  "ropa",
  "privacy_policy",
  "cookie_policy",
  "terms",
  "custom",
] as const;
export const DOC_STATUSES = [
  "draft",
  "ready",
  "out_for_signature",
  "signed",
  "declined",
  "published",
  "superseded",
  "void",
  "archived",
] as const;
export const AUDIENCES = ["customer", "own", "public"] as const;
export const ENVELOPE_STATUSES = [
  "draft",
  "sent",
  "in_progress",
  "completed",
  "declined",
  "expired",
  "voided",
  "failed",
] as const;
export const REQUEST_STATUSES = [
  "needs_review",
  "unverified",
  "verified",
  "approved",
  "signing",
  "signed",
  "rejected",
  "expired",
  "spam",
] as const;
export const ROLES = ["party", "owner", "witness", "cc"] as const;
export const FIELD_KINDS = ["signature", "initials", "date_signed", "text"] as const;
export type FieldKind = (typeof FIELD_KINDS)[number];
export const LEGAL_BASES = [
  "consent",
  "contract",
  "legal_obligation",
  "vital_interests",
  "public_task",
  "legitimate_interests",
] as const;
export const MECHANISMS = ["adequacy", "sccs", "dpf", "bcr", "derogation", "none"] as const;
/** The company facts in form order (`Ket.Legal.Settings.company/0`), printed as `owner.*`. */
export const COMPANY = [
  "legal_name",
  "address",
  "country",
  "registration_number",
  "vat_number",
  "website",
  "email",
  "privacy_email",
  "signatory_name",
  "signatory_title",
  "governing_law",
  "jurisdiction",
  "dpo_name",
  "dpo_email",
  "eu_representative",
  "uk_representative",
  "supervisory_authority",
] as const;
const PARTY = [
  "legal_name",
  "address",
  "country",
  "registration_number",
  "vat_number",
  "website",
  "contact_name",
  "contact_email",
  "contacts",
  "signatory_name",
  "signatory_title",
  "signatory_email",
];
const DOC = ["number", "title", "type", "version", "locale", "date", "effective_at", "expires_at"];
/** The sections of `generated.*` (`Ket.Legal.Facts.keys/0`). */
const GENERATED = [
  "env",
  "subprocessors",
  "infrastructure",
  "transfers",
  "activities",
  "toms",
  "processing",
  "retention",
  "purposes",
  "consent",
  "cookies",
  "data_request",
  "notice",
];

type Group =
  | "type"
  | "st"
  | "aud"
  | "src"
  | "est"
  | "sst"
  | "role"
  | "kind"
  | "ev"
  | "ver"
  | "mech"
  | "basis"
  | "rst"
  | "why"
  | "step"
  | "by"
  | "co"
  | "sec"
  | "cat"
  | "broken";

/** The label of a code of the Ops; one a newer server knows shows as its words. */
export const lg = (group: Group, code: string | null | undefined): string =>
  code
    ? ((t(`lg.${group}.${code}` as MessageKey) as string | undefined) ?? code.replace(/_/g, " "))
    : "—";
export const lgOptions = (group: Group, codes: readonly string[]) =>
  codes.map((value) => ({ value, label: lg(group, value) }));

export const DOC_TONE: Record<string, Tone> = {
  draft: "neutral",
  ready: "info",
  out_for_signature: "warning",
  signed: "success",
  published: "success",
  declined: "error",
  void: "neutral",
  superseded: "neutral",
  archived: "neutral",
};
export const ENVELOPE_TONE: Record<string, Tone> = {
  draft: "neutral",
  sent: "info",
  in_progress: "info",
  completed: "success",
  declined: "error",
  expired: "warning",
  voided: "neutral",
  failed: "error",
};
export const SIGNER_TONE: Record<string, Tone> = {
  waiting: "neutral",
  notified: "info",
  opened: "info",
  verified: "info",
  signed: "success",
  declined: "error",
  copy: "neutral",
};
export const REQUEST_TONE: Record<string, Tone> = {
  needs_review: "warning",
  verified: "info",
  approved: "info",
  signing: "info",
  signed: "success",
  rejected: "error",
};

/** An envelope that can still be signed. */
export const openEnvelope = (status: string) => status === "sent" || status === "in_progress";

/** Whether this member is asked to sign `e` now. */
export const myTurn = (e: Envelope, memberId: string): Signer | undefined =>
  openEnvelope(e.status)
    ? e.signers.find(
        (s) =>
          s.member_id === memberId &&
          s.notified_at !== null &&
          !["signed", "declined"].includes(s.status),
      )
    : undefined;

// --- files ---------------------------------------------------------------------------------------------------------

export const fromBase64 = (data: string): Uint8Array<ArrayBuffer> =>
  Uint8Array.from(atob(data), (c) => c.charCodeAt(0));

export const toBase64 = (file: Blob): Promise<string> =>
  new Promise((resolve, reject) => {
    const r = new FileReader();
    r.onload = () => resolve(String(r.result).replace(/^[^,]*,/, ""));
    r.onerror = () => reject(r.error);
    r.readAsDataURL(file);
  });

/** Opens the short-lived link of a file, or saves the file the server sent inline. */
export function openFile(file: {
  url?: string | null;
  data?: string | null;
  filename: string;
  content_type?: string;
}) {
  const a = document.createElement("a");
  const blob = file.data
    ? URL.createObjectURL(
        new Blob([fromBase64(file.data)], { type: file.content_type ?? "application/pdf" }),
      )
    : null;
  a.href = blob ?? file.url ?? "";
  a.download = file.filename;
  a.rel = "noreferrer";
  a.click();
  if (blob) setTimeout(() => URL.revokeObjectURL(blob), 60_000);
}

// --- templates -----------------------------------------------------------------------------------------------------

/** What each template's text can print, for completion: names, the signature tags and a page break. */
export function templateCompletions(content: TemplateContent, audience: string): KexCompletion[] {
  const names = (root: string, keys: readonly string[]) =>
    keys.map((k) => ({ label: `${root}.${k}`, detail: lg("src", root) }));
  const vars = Object.entries(content.vars_schema?.properties ?? {}).map(([k, v]) => ({
    label: `vars.${k}`,
    detail: v?.description ?? lg("src", "vars"),
  }));
  return [
    ...vars,
    ...names("owner", COMPANY),
    ...(audience === "customer" ? names("party", PARTY) : []),
    ...names("doc", DOC),
    ...names("generated", GENERATED),
    ...(audience === "customer"
      ? SIGN_TAGS.map((s) => ({ label: s.tag, detail: s.label(), insert: s.text }))
      : []),
    { label: "pagebreak", detail: t("lgt.page_break"), insert: PAGE_BREAK },
  ];
}

export const PAGE_BREAK = "<!-- pagebreak -->";
export const SIGN_TAGS = (["party", "owner", "witness"] as const).flatMap((role) =>
  (["signature", "initials", "date_signed"] as const).map((kind) => ({
    role,
    kind,
    tag: `${kind}_${role}`,
    text: `{% ${kind} "${role}" %}`,
    label: () => `${lg("kind", kind)}: ${lg("role", role)}`,
  })),
);

export interface LintError {
  locale?: string | null;
  message: string;
}

/** The problems a refused template names (`details.errors` of the preview, the save or the publish). */
export function lintErrors(error: unknown): LintError[] {
  if (!(error instanceof ApiError) || error.status >= 500) return [];
  const list = error.details?.errors;
  return Array.isArray(list)
    ? list.filter((e): e is LintError => typeof e?.message === "string")
    : [];
}

/**
 * Where in `body` a problem is: the line it names, else the first use of the name or tag it starts with or quotes
 * outside a comment, else the first line.
 */
export function lintPlace(message: string, body: string): { line: number; col: number } {
  const at = /\bline (\d+)(?:,? col(?:umn)? (\d+))?/i.exec(message);
  if (at) return { line: Number(at[1]), col: at[2] ? Number(at[2]) : 1 };
  // comments are neither checked nor printed; blanked, their lines stay
  const text = body.replace(/<!--[\s\S]*?-->/g, (c) => c.replace(/[^\n]/g, " "));
  const tag = /^\{% (\w+) "(\w+)" %\} needs/.exec(message);
  const name = /^([a-z_]\w*(?:\.\w+)*) (?:is|cannot)\b/.exec(message)?.[1];
  const find = tag
    ? new RegExp(`\\{%-?\\s*${tag[1]}\\s*"${tag[2]}"`)
    : name && new RegExp(`(?<![\\w.])${name.replace(/\./g, "\\.")}(?!\\w)`);
  const i = find ? text.search(find) : -1;
  if (i < 0) return { line: 1, col: 1 };
  const before = text.slice(0, i).split("\n");
  return { line: before.length, col: before[before.length - 1].length + 1 };
}

/** Markers of the editor for the problems of `locale`; those of the whole template (no locale) go under the editor. */
export const lintMarkers = (errors: LintError[], locale: string, body: string): EditorMarker[] =>
  errors
    .filter((e) => e.locale === locale)
    .map((e) => ({ ...lintPlace(e.message, body), message: e.message }));

/** A kind a member can choose for a variable, from its schema. */
export const VAR_KINDS = ["text", "long", "number", "bool", "choice", "list"] as const;
export type VarKind = (typeof VAR_KINDS)[number] | "json";

export function varKind(s: VarSchema | undefined): VarKind {
  if (!s) return "text";
  if (Array.isArray(s.enum)) return "choice";
  if (s.type === "integer" || s.type === "number") return "number";
  if (s.type === "boolean") return "bool";
  if (s.type === "array" && (s.items?.type ?? "string") === "string") return "list";
  if (s.type === "string" || s.type === undefined)
    return (s.maxLength ?? 0) > 300 || String(s.default ?? "").length > 80 ? "long" : "text";
  return "json";
}

/** The schema of a new or changed variable; what fits the new kind is kept. */
export function varSchema(kind: VarKind, from: VarSchema = {}): VarSchema {
  const base = { ...(from.description && { description: from.description }) };
  switch (kind) {
    case "number":
      return { type: "integer", ...base };
    case "bool":
      return { type: "boolean", ...base, default: false };
    case "choice":
      return { type: "string", ...base, enum: from.enum ?? [t("lgt.first_choice")] };
    case "list":
      return { type: "array", ...base, items: { type: "string", maxLength: 500 }, default: [] };
    case "long":
      return { type: "string", ...base, maxLength: 2000 };
    case "text":
      return { type: "string", ...base, maxLength: 300 };
    default:
      return from;
  }
}

/** Renames a variable in the schema, who fills it and every text. */
export function renameVar(c: TemplateContent, from: string, to: string): TemplateContent {
  const move = <T>(o: Record<string, T> | undefined): Record<string, T> =>
    Object.fromEntries(Object.entries(o ?? {}).map(([k, v]) => [k === from ? to : k, v]));
  const use = new RegExp(`(?<![\\w.])vars\\.${from}(?!\\w)`, "g");
  return {
    ...c,
    vars_schema: {
      ...c.vars_schema,
      properties: move(c.vars_schema.properties),
      ...(c.vars_schema.required && {
        required: c.vars_schema.required.map((k) => (k === from ? to : k)),
      }),
    },
    filled_by: move(c.filled_by),
    locales: Object.fromEntries(
      Object.entries(c.locales).map(([l, v]) => [
        l,
        { ...v, body: v.body.replace(use, `vars.${to}`) },
      ]),
    ),
  };
}

/** Uses of `vars.<name>` over every text. */
export const varUses = (c: TemplateContent, name: string): number =>
  Object.values(c.locales).reduce(
    (n, l) => n + [...l.body.matchAll(new RegExp(`(?<![\\w.])vars\\.${name}(?!\\w)`, "g"))].length,
    0,
  );

/** The text of a new template: enough to render, with both signature blocks when a customer signs it. */
export function starter(type: string, audience: string, name: string): TemplateContent {
  const signed = audience === "customer";
  const body = signed
    ? `# {{ doc.title }}\n\nBetween **{{ owner.legal_name }}** and **{{ party.legal_name }}**, dated {{ doc.date }}.\n\n## 1. Subject\n\n1.1 \n\n## Signatures\n\n**{{ owner.legal_name }}**\n\n{% signature "owner" %}\n\n{% date_signed "owner" %}\n\n**{{ party.legal_name }}**\n\n{% signature "party" %}\n\n{% date_signed "party" %}\n`
    : `# {{ doc.title }}\n\n{{ owner.legal_name }}, {{ doc.date }}\n\n## 1. ${type === "terms" ? "Scope" : "Who we are"}\n\n`;
  return {
    default_locale: "en",
    locales: { en: { title: name, body } },
    vars_schema: { type: "object", properties: {} },
    filled_by: {},
  };
}

/** Hunks of a stored diff as the text `UnifiedDiff` draws. */
export const unified = (
  hunks: {
    lines: string[];
    old_start: number;
    old_lines: number;
    new_start: number;
    new_lines: number;
  }[],
): string =>
  hunks
    .map((h) =>
      [`@@ -${h.old_start},${h.old_lines} +${h.new_start},${h.new_lines} @@`, ...h.lines].join(
        "\n",
      ),
    )
    .join("\n");

/** An HTML fragment of a document on its own white page, for a frame without scripts. */
export const paper = (html: string, lang?: string | null) =>
  /<html[\s>]/i.test(html)
    ? html
    : `<!doctype html><html${lang ? ` lang="${lang}"` : ""}><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><style>
:root{color-scheme:light}body{margin:0 auto;max-width:46rem;padding:40px 44px 56px;background:#fff;color:#1c1917;font:14px/1.6 "Inter Variable",Inter,system-ui,sans-serif;overflow-wrap:anywhere}
h1{font-size:24px;line-height:1.25;letter-spacing:-.02em;margin:0 0 20px}h2{font-size:17px;margin:32px 0 8px}h3{font-size:14px;margin:24px 0 6px}p,ul,ol{margin:0 0 12px}
table{border-collapse:collapse;width:100%;margin:0 0 16px;font-size:12.5px}th,td{border:1px solid #d6d3d1;padding:6px 8px;text-align:start;vertical-align:top}th{background:#f5f5f4}
a{color:inherit}hr{border:0;border-top:1px dashed #a8a29e;margin:32px 0}img{max-width:100%}.ket-field{display:inline-block;min-width:180px;padding:14px 10px 4px;border-bottom:1px solid #78716c;background:#f5f5f4;color:#78716c;font-size:11px}.ket-pagebreak{margin:40px -44px}@media(max-width:480px){body{padding:24px 18px}}
</style></head><body>${html}</body></html>`;

/** A page's name for its address and a template's key. */
export const slugged = (name: string, max = 64) =>
  name
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, max)
    .replace(/-+$/, "");

/** `2027-03-01` in the reader's words, without shifting it to another day. */
const day = new Intl.DateTimeFormat("en", { dateStyle: "medium", timeZone: "UTC" });
export const formatDay = (iso: string | null | undefined) =>
  iso ? day.format(new Date(iso.length === 10 ? `${iso}T00:00:00Z` : iso)) : "—";
