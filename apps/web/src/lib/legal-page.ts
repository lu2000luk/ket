// A legal request page as its builder edits it (22 §16): the parts of the draft, what the preview answers, and which tab
// fixes what keeps it from being published.
import type { Schemas } from "@ket/api";
import type { Tone } from "@/components/status-badge";
import type { Texts } from "@/lib/dsr";

export type Rule = "required" | "optional" | "off";
export interface PageDocument {
  template: string;
  label: Texts;
  help: Texts;
  approval: "auto" | "review";
  /** the variables the page asks for; null: every one the template lets the public fill */
  vars: string[] | null;
}
export interface CustomField {
  key: string;
  kind: "text" | "textarea" | "select" | "checkbox";
  label: Texts;
  help: Texts;
  required: boolean;
  options: string[];
}
export const COMPANY_FIELDS = [
  "address",
  "country",
  "registration_number",
  "vat_number",
  "website",
  "signatory_title",
] as const;
export const CUSTOM_KINDS = ["text", "textarea", "select", "checkbox"] as const;

export interface PageParts {
  name: string;
  slug: string;
  documents: PageDocument[];
  fields: Record<(typeof COMPANY_FIELDS)[number], Rule>;
  custom_fields: CustomField[];
  verification: {
    email: "link" | "code";
    link_ttl_min: number;
    code_ttl_min: number;
    code_attempts: number;
    expires_days: number;
    require_domain_match: boolean;
    allowed_domains: string[];
    group_type: string | null;
    group_property: string;
  };
  protection: {
    captcha: { mode: string; integration: string | null };
    rate: Record<
      | "ip_per_hour"
      | "ip_per_day"
      | "page_per_hour"
      | "address_open"
      | "emails_per_request"
      | "emails_per_address_day",
      number
    >;
    allowed_origins: string[];
    min_fill_s: number;
    form_ttl_s: number;
    retention_days: number;
  };
  signing: {
    provider: "ket" | "default";
    countersign: "manual" | "auto";
    member_id: string | null;
    expiry_days: number | null;
  };
  /** `{locale: {key: text}}` */
  content: Record<string, Record<string, string>>;
  locales: string[];
  theme: Record<string, unknown>;
  notify: string[];
}
export type RequestPage = Omit<Required<Schemas["LegalRequestPage"]>, keyof PageParts> & PageParts;
export type PageRow = Pick<
  RequestPage,
  "id" | "name" | "slug" | "status" | "url" | "changed" | "version"
> & { published_at: string | null; requests: Record<string, number> };
export interface PagePreview {
  html: string;
  locale: string;
  missing: string[];
  /** what every text says without one of its own */
  strings: Record<string, string>;
  problems: { code: string; message: string }[];
}
export interface PagePartProps {
  page: RequestPage;
  set: <K extends keyof PageParts>(part: K, value: PageParts[K]) => void;
  locale: string;
}

export const PAGE_TABS = [
  "documents",
  "fields",
  "verification",
  "texts",
  "look",
  "protection",
  "delivery",
] as const;
export type PageTabId = (typeof PAGE_TABS)[number];

/** The tab that fixes a publish problem (`Ket.Legal.RequestForm.publish_problems/1`); "channels" is a page of its own. */
export const FIX: Record<string, PageTabId | "channels"> = {
  no_document: "documents",
  template: "documents",
  variable: "documents",
  no_signature: "documents",
  empty_variable: "fields",
  countersign: "delivery",
  no_email: "channels",
  captcha_integration: "protection",
  notify_integration: "delivery",
};

/** The texts shown first; every other one is behind the search. */
export const MAIN_TEXTS = [
  "title",
  "intro",
  "submit",
  "email_help",
  "legal",
  "sent_text",
  "check_text",
  "signed_text",
  "closed_text",
] as const;

/** `content` with `text` at `key`, or without it when it is empty: the page then falls back. */
export function withContent(
  content: PageParts["content"],
  locale: string,
  key: string,
  text: string,
): PageParts["content"] {
  const { [key]: _, ...rest } = content[locale] ?? {};
  return { ...content, [locale]: text === "" ? rest : { ...rest, [key]: text } };
}

export const PAGE_TONE: Record<RequestPage["status"], Tone> = {
  draft: "neutral",
  published: "success",
  closed: "warning",
};

export const PREVIEW_PAGES = [
  "pick",
  "form",
  "sent",
  "code",
  "verify",
  "check",
  "needs_review",
  "signing",
  "signed",
  "rejected",
  "closed",
] as const;
