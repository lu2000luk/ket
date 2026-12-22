// Screenshot fixtures of the data request form builder and its inbox (`/compliance/requests/…`, area `dsr`). The
// preview shows the pages recorded from the server (`e2e/dsr/pages.json`).
import { readFileSync } from "node:fs";
import { dataRequestForm, STRINGS } from "../src/test/dsr-form";
import type { Shot } from "./shots.manifest";

const at = (days: number, hours = 0) =>
  new Date(Date.now() + days * 86_400_000 + hours * 3_600_000).toISOString();

// read when a shot asks, not when the manifest loads
const html = (page: string, scheme: string) => {
  const recorded = JSON.parse(readFileSync("e2e/dsr/pages.json", "utf8")) as {
    name: string;
    body: string;
  }[];
  const css = readFileSync("../../server/priv/static/dsr/page.css", "utf8").trim();
  const body = recorded.find((r) => r.name === page)?.body ?? "";
  return (
    body
      .replace("{{page.css}}", () => css)
      .replace(/<script[^>]*><\/script>/g, "")
      // the server renders one scheme for a preview
      .replace(/\(prefers-color-scheme:\s*dark\)/g, scheme === "dark" ? "all" : "not all")
      .replace("color-scheme:light dark", `color-scheme:${scheme}`)
  );
};

const form = dataRequestForm({
  published_at: at(-4),
  updated_at: at(-1),
  protection: {
    ...dataRequestForm().protection,
    captcha: { integration: null, mode: "off" },
  },
});
const EMAIL = {
  subject: "We received your privacy request",
  body: "We received your request to {{ app }}: {{ request }}.\n\nWe will answer by {{ deadline }}. Follow it here:\n{{ status_url }}\n",
};
const VERIFY = {
  subject: "Confirm your privacy request to {{ app }}",
  body: "Someone, hopefully you, sent this request to {{ app }}: {{ request }}.\n\nConfirm it here within {{ valid }}:\n{{ verify_url }}\n\nIf this was not you, ignore this email.\n",
};

const preview = (i: Record<string, unknown>, problems: unknown[] = []) => ({
  html: html(i.page === "status" ? "status" : "form", String(i.scheme ?? "light")),
  definition: { strings: STRINGS },
  emails: [
    {
      kind: "verify",
      subject: "Confirm your privacy request to Acme",
      text: "Someone, hopefully you, sent this request to Acme: Get a copy of my data.\n\nConfirm it here within 24 hours:\nhttps://ket.example.com/p/v1/dsr/verify/…\n\nIf this was not you, ignore this email.",
      template: VERIFY,
    },
    { kind: "received", subject: EMAIL.subject, text: "…", template: EMAIL },
  ],
  missing: i.locale === "de" ? Object.keys(STRINGS).slice(2) : [],
  problems,
});

const ops = {
  "dsr_forms.get": form,
  "dsr_forms.preview": (i: Record<string, unknown>) => preview(i),
  "dsr_forms.embed_code": {
    url: form.url,
    status: "published",
    allowed_origins: form.protection.allowed_origins,
    snippets: [
      {
        kind: "script",
        title: "Script",
        language: "html",
        content: `<script src="https://ket.example.com/p/v1/dsr/widget.js"\n  data-form="${form.url}" async></script>\n<noscript><a href="${form.url}">Privacy request</a></noscript>`,
      },
      { kind: "dialog", title: "Button", language: "html", content: "…" },
      { kind: "pinned", title: "Pinned script", language: "html", content: "…" },
      { kind: "react", title: "React", language: "tsx", content: "…" },
      { kind: "js", title: "JavaScript", language: "js", content: "…" },
      { kind: "iframe", title: "iframe", language: "html", content: "…" },
      { kind: "link", title: "Link", language: "html", content: "…" },
    ],
  },
  "integrations.list": {
    integrations: [
      { id: "int_1", name: "privacy-slack", kind: "slack" },
      { id: "int_2", name: "on-call", kind: "pagerduty" },
    ],
    next: null,
  },
  "members.list": {
    members: [
      { id: "mem_1", name: "Ada Lovelace", email: "ada@acme.example" },
      { id: "mem_2", name: null, email: "privacy@acme.example" },
    ],
    next: null,
  },
};

const submission = (o: Record<string, unknown>) => ({
  id: "dss_01h455vb4pex5vsknk084sn02q",
  form_id: form.id,
  form_version: 3,
  env_id: "env_production",
  status: "needs_review",
  type: "erase",
  jurisdiction: "gdpr",
  verified_via: ["email"],
  matched: true,
  dsr_id: null,
  source: "page",
  client: { country: "DE", browser: "Firefox", captcha: "skipped" },
  locale: "en",
  reason: "a document was uploaded",
  waiting_for_reply: false,
  files: 1,
  deadline_at: at(12),
  submitted_at: at(-2),
  verified_at: at(-2),
  expires_at: null,
  closed_at: null,
  redacted_at: null,
  ...o,
});
const submissions = [
  submission({}),
  submission({
    id: "dss_01h455vb4pex5vsknk084sn03r",
    type: "rectify",
    status: "verified",
    reason: null,
    deadline_at: at(2),
    submitted_at: at(-11),
    verified_via: ["user_token"],
    source: "widget",
  }),
  submission({
    id: "dss_01h455vb4pex5vsknk084sn04s",
    type: "access",
    waiting_for_reply: true,
    reason: "the identifiers name different people",
    deadline_at: at(-1),
    submitted_at: at(-31),
    jurisdiction: "uk_gdpr",
  }),
  submission({
    id: "dss_01h455vb4pex5vsknk084sn05t",
    type: "opt_out_sale",
    status: "verified",
    reason: null,
    jurisdiction: "ccpa",
    deadline_at: at(14),
    submitted_at: at(0, -3),
  }),
];
const inbox = {
  "dsr_submissions.list": { submissions, next: null },
  "dsr_forms.list": { forms: [{ ...form, submissions: { verified: 2 } }], next: null },
  "dsr_submissions.get": {
    ...submissions[0],
    form: { id: form.id, slug: form.slug, name: form.name },
    fields: [
      {
        key: "reason",
        label: "Why are you leaving?",
        options: [{ value: "privacy", label: "Privacy" }],
      },
      { key: "details", label: "Details", options: [] },
      { key: "proof", label: "Proof of identity", options: [] },
    ],
    identity: { email: "ann@example.com", account_id: "org_4411" },
    matched_user_id: "usr_01h455vb4pex5vsknk084sn02q",
    contact_email: "ann@example.com",
    answers: {
      reason: "privacy",
      details: "Please delete everything, including the invoices of my old workspace.",
    },
    messages: [
      { from: "member", text: "Which of your two accounts is this about?", at: at(-1, -4) },
      { from: "requester", text: "Both. The old one is ann.old@example.com.", at: at(-1) },
    ],
    documents: [{ id: "1", field: "proof", type: "application/pdf", size: 182_044, url: "#" }],
  },
};

const area = "dsr";
const base = "/acme/app/production/compliance/requests";
const builder = `${base}/forms/${form.id}`;

export const DSR_FORM_SHOTS: Shot[] = [
  {
    area,
    name: "forms",
    route: `${base}/forms`,
    ops: {
      "dsr_forms.list": {
        forms: [
          { ...form, submissions: { verified: 1, needs_review: 3, accepted: 41, spam: 6 } },
          {
            ...form,
            id: "dsf_2",
            name: "California notice",
            slug: "do-not-sell",
            unpublished_changes: true,
            submissions: { accepted: 128 },
          },
          {
            ...form,
            id: "dsf_3",
            name: "In-app requests",
            slug: "in-app",
            status: "draft",
            version: 0,
            published_at: null,
            submissions: {},
          },
          {
            ...form,
            id: "dsf_4",
            name: "Old form",
            slug: "privacy-2025",
            status: "closed",
            submissions: {},
          },
        ],
        next: null,
      },
    },
  },
  {
    area,
    name: "forms-empty",
    route: `${base}/forms`,
    ops: { "dsr_forms.list": { forms: [], next: null } },
  },
  { area, name: "builder-requests", route: builder, ops, clicks: ["Erasure"], frames: true },
  {
    area,
    name: "builder-fields",
    route: `${builder}?tab=fields`,
    ops,
    clicks: ["Why are you leaving? Choice"],
    frames: true,
  },
  { area, name: "builder-verification", route: `${builder}?tab=verification`, ops, frames: true },
  { area, name: "builder-texts", route: `${builder}?tab=texts`, ops, frames: true },
  { area, name: "builder-look", route: `${builder}?tab=look`, ops, frames: true },
  { area, name: "builder-protection", route: `${builder}?tab=protection`, ops, frames: true },
  { area, name: "builder-routing", route: `${builder}?tab=routing`, ops, frames: true },
  {
    area,
    name: "builder-preview",
    route: `${builder}?tab=preview`,
    ops,
    frames: true,
    widths: [768],
  },
  {
    area,
    name: "builder-problems",
    route: builder,
    ops: {
      ...ops,
      "dsr_forms.get": { ...form, status: "draft", version: 0, published_at: null },
      "dsr_forms.preview": (i: Record<string, unknown>) =>
        preview(i, [
          { code: "no_email_channel", message: "" },
          { code: "no_requester_check", message: "" },
        ]),
    },
    click: "Publish, 2 problems",
    frames: true,
  },
  { area, name: "builder-code", route: builder, ops, click: "Get code", frames: true },
  { area, name: "inbox", route: `${base}/inbox`, ops: inbox },
  {
    area,
    name: "inbox-drawer",
    route: `${base}/inbox?submission=${submissions[0].id}`,
    ops: inbox,
    // the drawer is modal: the page behind it has no reachable heading
    waitFor: "org_4411",
  },
  {
    area,
    name: "inbox-reject",
    route: `${base}/inbox?submission=${submissions[0].id}`,
    ops: inbox,
    waitFor: "org_4411",
    play: async (page) => {
      await page.getByRole("button", { name: "Reject", exact: true }).click();
      await page.getByRole("alertdialog").waitFor();
    },
  },
  {
    area,
    name: "inbox-empty",
    route: `${base}/inbox`,
    ops: {
      "dsr_submissions.list": { submissions: [], next: null },
      "dsr_forms.list": { forms: [], next: null },
    },
  },
  {
    area,
    name: "request-manual",
    route: `${base}/dsr_9`,
    ops: {
      "dsr.get": {
        id: "dsr_9",
        env_id: "env_production",
        type: "manual",
        status: "processing",
        subject: { kind: "email", value: "ann@example.com" },
        reference: null,
        jurisdiction: "gdpr",
        submission_id: submissions[0].id,
        contact: "email",
        options: { manual: true },
        requested_by: "mem_1",
        requested_at: at(-2),
        deadline_at: at(12),
        tasks: [],
        export_ready: false,
      },
    },
  },
];
