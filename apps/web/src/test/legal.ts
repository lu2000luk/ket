// The legal Ops' answers for tests and screenshots (22 §27): each starts from the example of the Op in the server's
// OpenAPI file, which the server checks against its own schemas, so a changed answer shows here.
import { readFileSync } from "node:fs";
import type {
  DocumentDetail,
  Envelope,
  LegalDocument,
  LegalRequest,
  LegalSettings,
  LegalTemplate,
  Party,
  TemplateDetail,
} from "@/lib/legal";
import type { PageRow, RequestPage } from "@/lib/legal-page";

type Json = Record<string, unknown>;
const SERVER = "../../server/priv";

let examples: Map<string, string> | null = null;
/** The example answer of Op `name`, with the ids of the mocked org. */
export function example<T = Json>(name: string): T {
  if (!examples) {
    examples = new Map();
    const spec = JSON.parse(readFileSync(`${SERVER}/openapi/ket.json`, "utf8")) as {
      paths: Record<string, Record<string, Json>>;
    };
    for (const op of Object.values(spec.paths).flatMap((m) => Object.values(m))) {
      const ok = Object.entries((op.responses ?? {}) as Record<string, Json>).find(([code]) =>
        code.startsWith("2"),
      )?.[1] as { content?: Record<string, { examples?: Record<string, { value: unknown }> }> };
      const first = Object.values(ok?.content?.["application/json"]?.examples ?? {})[0];
      if (first) examples.set(String(op.operationId), JSON.stringify(first.value));
    }
  }
  const text = examples.get(name);
  if (!text) throw new Error(`no example of ${name} in ket.json`);
  return JSON.parse(
    text
      .replaceAll(/env_[0-9a-z]{26}/g, "env_production")
      .replaceAll(/prj_[0-9a-z]{26}/g, "prj_app")
      .replaceAll(/mem_[0-9a-z]{26}/g, "mem_1"),
  ) as T;
}

/** `iso` days from now, so that ages and deadlines read the same on every day. */
export const at = (days: number) => new Date(Date.now() + days * 86_400_000).toISOString();
const id = (prefix: string, n: number) =>
  `${prefix}_01h455vb4pex5vsknk084sn${String(n).padStart(2, "0")}q`;

/** A built-in template's text as the server ships it. */
export const builtin = (name: string) =>
  readFileSync(`${SERVER}/legal/templates/${name}.md`, "utf8")
    .replaceAll("\r\n", "\n")
    .replace(/^---\n[\s\S]*?\n---\n/, "");

const DPA_HTML = `<h1>Data Processing Agreement</h1>
<p>Agreement DPA-2026-0001, version 2. Dated 10 December 2026.</p>
<p><strong>Between</strong></p>
<p>(1) <strong>Example GmbH</strong>, Beispielweg 1, 10115 Berlin, registration number HRB 12345 (the "<strong>Controller</strong>"); and</p>
<p>(2) <strong>Acme Ltd</strong>, 1 Main Street, Dublin 1, Ireland (the "<strong>Processor</strong>"),</p>
<h2>1. Definitions and scope</h2>
<p>1.1 This agreement (the "<strong>DPA</strong>") forms part of the agreement under which the Processor provides the Services to the Controller and applies to all personal data the Processor processes on behalf of the Controller to provide the Example service.</p>
<h2>2. Instructions</h2>
<p>2.1 The Processor processes Personal Data only on documented instructions from the Controller, including with regard to transfers of Personal Data to a third country or an international organisation.</p>
<h2>5. Sub-processors</h2>
<table><thead><tr><th>Sub-processor</th><th>Purpose</th><th>Location</th></tr></thead><tbody><tr><td>OpenAI</td><td>AI features</td><td>US</td></tr><tr><td>Slack Technologies, LLC</td><td>alert notifications</td><td>US</td></tr></tbody></table>`;

export const document = (over: Partial<LegalDocument> = {}): LegalDocument => ({
  ...example<{ document: LegalDocument }>("legal_documents.get").document,
  created_at: at(-12),
  updated_at: at(-3),
  ...over,
});

export const documents = (): LegalDocument[] => [
  document({ facts_changed: true, current_version: 2 }),
  document({
    id: id("lgd", 11),
    number: "DPA-2026-0002",
    party_name: "Northwind Traders International Holdings B.V.",
    status: "out_for_signature",
    updated_at: at(-0.2),
  }),
  document({
    id: id("lgd", 12),
    number: "NDA-2026-0007",
    title: "Mutual NDA",
    type: "custom",
    party_name: "Contoso Ltd",
    status: "signed",
    updated_at: at(-6),
    expires_at: "2028-12-10",
  }),
  document({
    id: id("lgd", 13),
    number: "SUB-2026-0001",
    title: "Sub-processors",
    type: "subprocessors",
    audience: "public",
    party_id: null,
    party_name: null,
    status: "published",
    slug: "subprocessors",
    public_url: "https://ket.example.com/p/v1/legal/acme/app/subprocessors",
    published_at: at(-20),
    published_version: 1,
    updated_at: at(-20),
  }),
  document({
    id: id("lgd", 14),
    number: "BAA-2026-0001",
    title: "Business Associate Agreement",
    type: "baa",
    party_name: "Fabrikam Health",
    status: "draft",
    current_version: 0,
    updated_at: at(-9),
  }),
];

export const detail = (over: Partial<DocumentDetail> = {}): DocumentDetail => {
  const d = example<DocumentDetail>("legal_documents.get");
  return {
    ...d,
    document: document({ current_version: 2 }),
    html: DPA_HTML,
    markdown: "# Data Processing Agreement\n\nBetween Example GmbH and Acme Ltd",
    version: d.version && { ...d.version, version: 2, created_at: at(-3) },
    ...over,
  };
};

export const template = (over: Partial<TemplateDetail> = {}): TemplateDetail => ({
  ...example<TemplateDetail>("legal_templates.get"),
  created_at: at(-40),
  updated_at: at(-5),
  ...over,
});

const row = (over: Partial<TemplateDetail>) => {
  const {
    content: _,
    envs: __,
    shown_version: ___,
    ...r
  } = template(over) as TemplateDetail & Json;
  return r as LegalTemplate;
};
const shipped = (key: string, type: string, name: string, audience: string) =>
  row({
    id: key,
    key,
    type,
    name,
    audience,
    source: "builtin",
    created_at: null,
    updated_at: null,
    created_by: null,
  } as unknown as Partial<TemplateDetail>);

export const templates = () => [
  row({ has_draft: true, draft_note: "Shorter term" }),
  row({
    id: id("lgt", 21),
    key: "enterprise-dpa",
    name: "Enterprise DPA",
    type: "dpa",
    source: "repo",
    version: null,
  } as unknown as Partial<TemplateDetail>),
  shipped("ket-dpa", "dpa", "Data processing agreement", "customer"),
  shipped("ket-baa", "baa", "Business associate agreement", "customer"),
  shipped("ket-privacy-policy", "privacy_policy", "Privacy policy", "public"),
  shipped("ket-cookie-policy", "cookie_policy", "Cookie policy", "public"),
  shipped("ket-subprocessors", "subprocessors", "Sub-processor list", "public"),
];

export const party = (over: Partial<Party> = {}): Party => ({
  ...example<Party>("legal_parties.get"),
  created_at: at(-60),
  updated_at: at(-12),
  ...over,
});
export const parties = () => [
  party(),
  party({
    id: id("lgp", 31),
    legal_name: "Northwind Traders International Holdings B.V.",
    country: "NL",
    website: "https://northwind.example",
    group_type: "company",
    group_key: "northwind",
    signatory: { email: "v.dijk@northwind.example", name: "Vera van Dijk", title: "COO" },
  }),
  party({
    id: id("lgp", 32),
    legal_name: "Contoso Ltd",
    country: "GB",
    website: null,
    notices: false,
    signatory: null,
  } as Partial<Party>),
];

export const envelope = (over: Partial<Envelope> = {}): Envelope => {
  const e = example<Envelope>("legal_envelopes.get");
  return {
    ...e,
    created_at: at(-2),
    sent_at: at(-2),
    expires_at: at(12),
    updated_at: at(-1),
    signers: e.signers.map((s, i) =>
      i === 0
        ? { ...s, status: "opened", notified_at: at(-2), opened_at: at(-1), reminders: 1 }
        : { ...s, name: "Ada Lovelace", email: "ada@example.com" },
    ),
    ...over,
  };
};
/** Everybody else signed: the member signed in (mem_1) is next. */
export const envelopeAwaitingMe = () => {
  const e = envelope();
  return {
    ...e,
    status: "in_progress" as Envelope["status"],
    signers: e.signers.map((s, i) =>
      i === 0
        ? { ...s, status: "signed" as const, signed_at: at(-0.5), signature_kind: "drawn" as const }
        : { ...s, status: "notified" as const, notified_at: at(-0.5) },
    ),
  };
};
export const envelopes = (): Envelope[] => [
  envelopeAwaitingMe(),
  envelope({
    id: id("lge", 41),
    document_number: "DPA-2026-0002",
    created_at: at(-1),
  }),
  envelope({
    id: id("lge", 42),
    document_number: "NDA-2026-0007",
    document_title: "Mutual NDA",
    status: "completed",
    completed_at: at(-6),
    closed_at: at(-6),
    certificate: true,
    signers: envelope().signers.map((s) => ({
      ...s,
      status: "signed" as const,
      signed_at: at(-6),
    })),
  }),
  envelope({
    id: id("lge", 43),
    document_number: "MSA-2026-0003",
    document_title: "Master services agreement with a title that is longer than its column",
    status: "declined",
    closed_at: at(-9),
  }),
  envelope({ id: id("lge", 44), status: "draft", sent_at: null }),
];

export const trail = () => {
  const [e] = example<{ events: Json[] }>("legal_envelopes.trail").events;
  const hash = (n: number) => String(e.hash).slice(n) + String(e.hash).slice(0, n);
  const by = (seq: number, kind: string, days: number, signer: boolean, details = {}) => ({
    ...e,
    seq,
    kind,
    at: at(days),
    hash: hash(seq),
    details,
    ...(signer || kind === "notified"
      ? { ...(!signer && { actor: "system", ip: null, browser: null, country: null }) }
      : {
          actor: "mem_1",
          signer_id: null,
          ip: null,
          browser: null,
          country: null,
          user_agent: null,
        }),
  });
  return {
    events: [
      by(1, "created", -2, false),
      by(2, "sent", -2, false),
      by(3, "notified", -2, false),
      by(4, "opened", -1, true),
      by(5, "signed", -0.5, true, { signature: "drawn" }),
    ],
    next: null,
  };
};

export const settings = (over: Partial<LegalSettings> = {}): LegalSettings => ({
  ...example<LegalSettings>("legal_settings.get"),
  ...over,
});

export const requestPage = (over: Partial<RequestPage> = {}): RequestPage => {
  const p = example<RequestPage>("legal_request_pages.get");
  return {
    ...p,
    documents: [
      ...p.documents,
      { template: "ket-baa", label: {}, help: {}, approval: "auto", vars: null },
    ] as RequestPage["documents"],
    published_at: at(-8),
    updated_at: at(-1),
    ...over,
  };
};
export const requestPages = (): PageRow[] => {
  const [p] = example<{ pages: PageRow[] }>("legal_request_pages.list").pages;
  return [
    { ...p, published_at: at(-8), changed: true },
    {
      ...p,
      id: id("lrp", 51),
      name: "NDA for partners",
      slug: "nda",
      status: "draft",
      version: 0,
      published_at: null,
      requests: {},
    } as PageRow,
  ];
};
/** The texts the server puts on a request page, as far as a test needs them. */
export const STRINGS: Record<string, string> = {
  title: "Request an agreement",
  intro: "Tell us who signs. You get the agreement by email.",
  submit: "Request the agreement",
};

export const requests = (): LegalRequest[] => {
  const [doc, objection] = example<{ requests: Json[] }>("legal_requests.list").requests;
  return [
    { ...doc, created_at: at(-0.3), verified_at: at(-0.3) },
    { ...objection, id: id("lrq", 61), created_at: at(-1) },
    {
      ...doc,
      id: id("lrq", 62),
      status: "signed",
      reason: null,
      name: "Vera van Dijk",
      email: "v.dijk@northwind.example",
      party_name: "Northwind Traders International Holdings B.V.",
      party_id: id("lgp", 31),
      document_id: id("lgd", 11),
      company: { legal_name: "Northwind Traders International Holdings B.V.", country: "NL" },
      created_at: at(-9),
      decided_at: at(-8),
    },
    {
      ...doc,
      id: id("lrq", 63),
      status: "unverified",
      reason: null,
      verified_at: null,
      name: "Bo Li",
      email: "bo@contoso.example",
      company: { legal_name: "Contoso Ltd", country: "GB" },
      created_at: at(-0.1),
    },
  ] as unknown as LegalRequest[];
};

export const subprocessors = () => {
  const s = example<Json & { entries: Json[]; pending: Json[] }>("subprocessors.list");
  const [ai] = s.entries;
  return {
    ...s,
    entries: [
      ai,
      {
        ...ai,
        key: "integration: Slack Technologies, LLC",
        name: "Slack Technologies, LLC",
        host: "hooks.slack.com",
        category: "integration",
        purpose: "alert notifications",
        data: "alert texts and names of members",
        change: null,
        overridden: ["purpose"],
        since: "2026-05-02",
      },
      {
        ...ai,
        key: "hosting: Hetzner Online GmbH",
        name: "Hetzner Online GmbH",
        host: null,
        category: "hosting",
        purpose: "servers",
        data: "all data",
        country: "DE",
        mechanism: null,
        transfer: false,
        change: null,
        source: "manual",
        dpa_url: null,
        since: "2026-01-15",
      },
      {
        ...ai,
        key: "integration: Example CRM",
        name: "Example CRM",
        host: "api.crm.example",
        category: "integration",
        purpose: "customer records",
        country: null,
        mechanism: null,
        transfer: null,
        missing: ["country", "mechanism"],
        change: null,
        dpa_url: null,
        since: "2026-11-20",
      },
    ],
  };
};

export const ropa = () => {
  const r = example<Json & { activities: Json[]; measures: Json[] }>("ropa.get");
  const [crash] = r.activities;
  return {
    ...r,
    activities: [
      {
        ...crash,
        key: "events",
        name: "Product analytics",
        data: "events, device details and user ids",
        purpose: "to understand how the product is used",
        recipients: "none",
        transfers: "none",
        retention: "365 days",
      },
      crash,
      {
        ...crash,
        key: "manual_1",
        name: "Customer support",
        data: "names, email addresses and messages",
        purpose: "to answer questions",
        legal_basis: "contract, Art 6(1)(b)",
        recipients: "Example Helpdesk Inc.",
        source: "manual",
        retention: "2 years after the last message",
      },
    ],
    measures: [
      ...r.measures,
      {
        gdpr: "Art 32(1)(b)",
        measures: ["Roles and per-project grants", "Audit log of every change"],
        title: "Access control",
      },
    ],
  };
};

/** Answers of every Op the legal pages read. */
export const legalOps = (): Record<string, (i: Json) => unknown> => ({
  "legal_documents.list": (i) => ({
    documents: documents().filter(
      (d) =>
        (!i.type || d.type === i.type) &&
        (!i.audience || d.audience === i.audience) &&
        (!i.status || d.status === i.status),
    ),
    next: null,
  }),
  "legal_documents.get": () => detail(),
  "legal_documents.versions": () => {
    const [v] = example<{ versions: Json[] }>("legal_documents.versions").versions;
    return {
      versions: [
        { ...v, version: 2, created_at: at(-3), note: "48 hours for breach notices" },
        { ...v, id: id("ldv", 71), created_at: at(-12) },
      ],
      next: null,
    };
  },
  "legal_documents.diff": () => example("legal_documents.diff"),
  "legal_documents.public_url": () => example("legal_documents.public_url"),
  "legal_templates.list": () => ({ templates: templates(), next: null }),
  "legal_templates.get": (i) =>
    String(i.id).startsWith("ket-")
      ? template({
          ...(templates().find((x) => x.id === i.id) as Partial<TemplateDetail>),
          content: {
            ...template().content,
            locales: {
              en: { title: "Data Processing Agreement", body: builtin("dpa") },
            },
          } as TemplateDetail["content"],
        })
      : template(),
  "legal_templates.versions": () => example("legal_templates.versions"),
  "legal_templates.diff": () => example("legal_templates.diff"),
  "legal_templates.preview": () => example("legal_templates.preview"),
  "legal_parties.list": () => ({ parties: parties(), next: null }),
  "legal_parties.get": (i) => parties().find((p) => p.id === i.id) ?? party(),
  "legal_envelopes.list": () => ({ envelopes: envelopes(), next: null }),
  "legal_envelopes.get": () => envelopeAwaitingMe(),
  "legal_envelopes.trail": () => trail(),
  "legal_envelopes.verify": () => example("legal_envelopes.verify"),
  "legal_settings.get": () => settings(),
  "legal_request_pages.list": () => ({ pages: requestPages(), next: null }),
  "legal_request_pages.get": () => requestPage(),
  "legal_request_pages.embed_code": () => example("legal_request_pages.embed_code"),
  "legal_request_pages.preview": () => ({
    html: "<!doctype html><html><head></head><body><h1>Request an agreement</h1></body></html>",
    locale: "en",
    strings: STRINGS,
    missing: [],
    problems: [],
  }),
  "legal_requests.list": (i) => ({
    requests: requests().filter((r) => !i.status || r.status === i.status),
    next: null,
  }),
  "legal_requests.get": (i) => requests().find((r) => r.id === i.id) ?? requests()[0],
  "subprocessors.list": () => subprocessors(),
  "subprocessors.publish_notice": () => ({
    ...example<Json>("subprocessors.publish_notice"),
    published: false,
    effective_at: at(30).slice(0, 10),
  }),
  "subprocessor_subscribers.list": () => {
    const [s] = example<{ subscribers: Json[] }>("subprocessor_subscribers.list").subscribers;
    return {
      subscribers: [
        { ...s, created_at: at(-9), confirmed_at: at(-9) },
        {
          ...s,
          id: id("sps", 81),
          email: "legal@northwind.example",
          locale: "de",
          status: "pending",
          confirmed_at: null,
          created_at: at(-1),
        },
      ],
      next: null,
    };
  },
  "ropa.get": () => ropa(),
  "members.list": () => ({
    members: [
      { id: "mem_1", name: "Ada Lovelace", email: "ada@example.com" },
      { id: "mem_2", name: "Grace Hopper", email: "grace@example.com" },
    ],
    next: null,
  }),
  "integrations.list": () => ({
    integrations: [
      { id: "int_1", name: "privacy-slack", kind: "slack" },
      { id: "int_2", name: "docusign-eu", kind: "docusign" },
    ],
    next: null,
  }),
});

/** A small PDF of `pages` A4 pages with a few lines of text, base64. */
export function pdf(pages: string[][]): string {
  const objects = [
    "<</Type/Catalog/Pages 2 0 R>>",
    `<</Type/Pages/Kids[${pages.map((_, i) => `${4 + i * 2} 0 R`).join(" ")}]/Count ${pages.length}>>`,
    "<</Type/Font/Subtype/Type1/BaseFont/Times-Roman>>",
    ...pages.flatMap((lines, i) => {
      const text = lines
        .map(
          (l, n) => `BT /F1 ${n === 0 && i === 0 ? 18 : 11} Tf 60 ${770 - n * 24} Td (${l}) Tj ET`,
        )
        .join("\n");
      return [
        `<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 842]/Resources<</Font<</F1 3 0 R>>>>/Contents ${5 + i * 2} 0 R>>`,
        `<</Length ${text.length}>>stream\n${text}\nendstream`,
      ];
    }),
  ];
  let out = "%PDF-1.4\n";
  const at = objects.map((o, i) => {
    const here = out.length;
    out += `${i + 1} 0 obj\n${o}\nendobj\n`;
    return `${String(here).padStart(10, "0")} 00000 n \n`;
  });
  const xref = out.length;
  out += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n${at.join("")}trailer\n<</Size ${objects.length + 1}/Root 1 0 R>>\nstartxref\n${xref}\n%%EOF`;
  return btoa(out);
}
