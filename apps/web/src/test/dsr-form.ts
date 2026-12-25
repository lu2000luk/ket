// One data request form as `dsr_forms.get` returns it, every default filled in: for the builder's tests and screenshots.
import type { DataRequestForm } from "@/lib/dsr";
import { DSR_TYPES, JURISDICTIONS } from "@/lib/dsr";

export const STRINGS: Record<string, string> = {
  title: "Privacy request",
  intro_md: "Ask what we store about you, or ask us to change how we use it.",
  legal_md: "",
  success_md: "We received your request.",
  check_email: "Check your email to confirm your request.",
  closed_md: "This form is closed. Contact us directly to make a privacy request.",
  submit: "Send request",
  request_type: "What would you like to do?",
  jurisdiction: "Where do you live?",
  "field.email": "Email address",
  "field.details": "Details",
  "field.correction": "What is wrong, and what is the correct value?",
  "type.access": "Get a copy of my data",
  "type.erase": "Delete my data",
  "type.rectify": "Correct my data",
  "type.object": "Object to the use of my data",
  "type.restrict": "Restrict the use of my data",
  "type.opt_out_sale": "Do not sell or share my personal information",
  "type.limit_sensitive": "Limit the use of my sensitive personal information",
  "type.appeal": "Appeal a decision",
  "type.manual": "Something else",
  "error.required": "Fill in this field.",
  "error.captcha": "Confirm that you are not a robot.",
};

export function dataRequestForm(over: Partial<DataRequestForm> = {}): DataRequestForm {
  return {
    id: "dsf_01h455vb4pex5vsknk084sn02q",
    env_id: "env_production",
    slug: "privacy",
    name: "Privacy requests",
    status: "published",
    version: 3,
    unpublished_changes: false,
    url: "https://ket.example.com/p/v1/dsr/acme/app/privacy",
    created_by: "mem_1",
    published_at: "2026-12-10T10:00:00.000000Z",
    inserted_at: "2026-12-01T10:00:00.000000Z",
    updated_at: "2026-12-10T10:00:00.000000Z",
    missing: {},
    problems: [],
    request_types: DSR_TYPES.map((type) => ({
      type,
      enabled: type !== "appeal" && type !== "manual",
      label: {},
      help: (type === "erase"
        ? { en: "You lose your account and your order history." }
        : {}) as Record<string, string>,
      jurisdictions:
        type === "opt_out_sale" || type === "limit_sensitive" ? ["ccpa", "us_state"] : null,
      email: type === "opt_out_sale" ? "off" : null,
      auto_create: type !== "erase" && type !== "rectify",
    })),
    fields: [
      { key: "email", kind: "email", required: true, label: {}, help: {}, types: null },
      {
        key: "correction",
        kind: "textarea",
        required: true,
        label: {},
        help: { en: "Name the field and both values." },
        types: ["rectify"],
      },
      {
        key: "reason",
        kind: "select",
        required: false,
        label: { en: "Why are you leaving?", de: "Warum gehen Sie?" },
        help: {},
        types: ["erase"],
        options: [
          { value: "unused", label: { en: "I do not use it any more" } },
          { value: "privacy", label: { en: "Privacy" } },
        ],
      },
      {
        key: "proof",
        kind: "file",
        required: false,
        label: { en: "Proof of identity" },
        help: { en: "Only if we asked for it." },
        types: ["erase"],
      },
    ],
    verification: {
      email: "link",
      user_token: "optional",
      manual: false,
      link_ttl_s: 86_400,
      code_ttl_s: 900,
      code_attempts: 5,
      expires_s: 604_800,
    },
    jurisdictions: {
      selector: "geo",
      fixed: null,
      enabled: [...JURISDICTIONS],
      notes: { ccpa: { en: "You may name an authorized agent." } },
      deadlines: { access: { gdpr: { days: 14 } } },
    },
    content: {
      en: {
        strings: {
          title: "Your data at Acme",
          intro_md:
            "Ask for a copy of your data, have it corrected or deleted. We answer within one month.",
        },
      },
      de: { strings: { title: "Ihre Daten bei Acme", submit: "Anfrage senden" } },
    },
    locales: ["en", "de"],
    theme: { accent: "#047857", radius: 8 },
    protection: {
      captcha: { integration: "cap", mode: "suspicious" },
      rate: {
        ip_per_hour: 5,
        ip_per_day: 20,
        subject_open: 3,
        subject_per_30_days: 10,
        form_per_hour: 500,
        emails_per_submission: 3,
        emails_per_address_day: 10,
      },
      allowed_origins: ["https://acme.example", "https://shop.acme.example"],
      min_fill_s: 3,
      max_answer_bytes: 65_536,
      max_file_bytes: 10_485_760,
      max_files: 3,
      max_downloads: 5,
    },
    routing: {
      notify: [{ integration: "privacy-slack", on: ["needs_review"] }],
      auto_create: true,
      assignee_member_id: null,
    },
    ...over,
  };
}
