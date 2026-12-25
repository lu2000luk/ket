// Screenshot fixtures of the legal dashboard (`/compliance/legal`, area `legal`, roadmap #430). The request page's
// preview shows the page recorded from the server (`e2e/sign/requests.json`).
import { readFileSync } from "node:fs";
import { mockError } from "@ket/api/mock";
import type { Page } from "@playwright/test";
import {
  builtin,
  detail,
  document,
  envelope,
  example,
  legalOps,
  pdf,
  requestPage,
  requests,
  template,
} from "../src/test/legal";
import type { Shot } from "./shots.manifest";

const area = "legal";
const base = "/acme/app/production/compliance/legal";

let form = "";
// read when a shot asks, not when the manifest loads
const html = (scheme: string) => {
  if (!form) {
    const flows = JSON.parse(readFileSync("e2e/sign/requests.json", "utf8")) as {
      exchanges: { body: string }[];
    }[];
    form = flows[0].exchanges[0].body;
  }
  const css = readFileSync("../../server/priv/static/legal/page.css", "utf8").trim();
  return (
    form
      .replace("{{page.css}}", () => css)
      .replace(/<script[^>]*><\/script>/g, "")
      // the server renders one scheme for a preview
      .replace(/\(prefers-color-scheme:\s*dark\)/g, scheme === "dark" ? "all" : "not all")
      .replace("color-scheme:light dark", `color-scheme:${scheme}`)
  );
};

const file = () =>
  pdf([
    [
      "Data Processing Agreement",
      "Agreement DPA-2026-0001, version 2. Dated 10 December 2026.",
      "(1) Example GmbH, Beispielweg 1, 10115 Berlin (the Controller); and",
      "(2) Acme Ltd, 1 Main Street, Dublin 1, Ireland (the Processor)",
    ],
    ["Signatures", "Signed for the Controller", "", "", "", "Signed for the Processor"],
  ]);
const download = () => ({
  filename: "DPA-2026-0001.pdf",
  content_type: "application/pdf",
  data: file(),
  sha256: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
});

const ops = {
  ...legalOps(),
  "legal_documents.download": download,
  "legal_envelopes.download": download,
  "legal_request_pages.preview": (i: Record<string, unknown>) => ({
    html: html(String(i.scheme ?? "light")),
    locale: "en",
    strings: { title: "Request an agreement", intro: "Tell us who signs.", submit: "Send request" },
    missing: [],
    problems: [],
  }),
  "legal_templates.preview": () => ({
    ...example("legal_templates.preview"),
    html: detail().html,
    title: "Data Processing Agreement",
    missing: ["party.legal_name", "party.address"],
  }),
};
const dpa = {
  ...ops,
  "legal_templates.versions": () => {
    const [v] = example<{ versions: Record<string, unknown>[] }>(
      "legal_templates.versions",
    ).versions;
    return {
      versions: [
        { ...v, version: 3, note: "48 hours for breach notices" },
        { ...v, version: 2, note: null },
        v,
      ],
      next: null,
    };
  },
  "legal_templates.get": () =>
    template({
      type: "dpa",
      name: "Enterprise DPA",
      key: "enterprise-dpa",
      has_draft: true,
      version: 3,
      content: {
        default_locale: "en",
        filled_by: { services: "party", subprocessor_notice_days: "owner", include_scc: "owner" },
        locales: {
          en: { title: "Data Processing Agreement", body: builtin("dpa") },
          de: { title: "Auftragsverarbeitungsvertrag", body: "# {{ doc.title }}\n" },
        },
        vars_schema: {
          type: "object",
          properties: {
            services: {
              type: "string",
              description: "The services you provide",
              default: "the services described in the Main Agreement",
              maxLength: 1000,
            },
            subprocessor_notice_days: {
              type: "integer",
              description: "Days of notice before a new sub-processor",
              default: 30,
            },
            include_scc: {
              type: "boolean",
              description: "Standard contractual clauses",
              default: true,
            },
          },
          required: ["services"],
        },
      } as never,
    }),
};
const empty = (name: string, key: string) => ({ ...ops, [name]: { [key]: [], next: null } });
const doc = `${base}/documents/${document().id}`;
const tpl = `${base}/templates/${template().id}`;
const env = `${base}/signatures/${envelope().id}`;
const page = `${base}/pages/${requestPage().id}`;
const s = (name: string, route: string, over: Partial<Shot> = {}): Shot => ({
  area,
  name,
  route,
  ops,
  ...over,
});
const rowMenu = (text: string) => async (p: Page) => {
  await p.getByText(text).first().click({ button: "right" });
  await p.getByRole("menu").waitFor();
};

export const LEGAL_SHOTS: Shot[] = [
  s("documents", base),
  s("documents-menu", base, { play: rowMenu("NDA-2026-0007"), widths: [1280] }),
  s("documents-empty", base, {
    ops: empty("legal_documents.list", "documents"),
    widths: [1280, 768],
  }),
  s("document-new", base, { click: "New document" }),
  s("document", doc, { frames: true }),
  s("document-facts", doc, {
    frames: true,
    ops: {
      ...ops,
      "legal_documents.get": detail({
        document: document({ facts_changed: true, current_version: 2 }),
        facts_changes: example<{ changes: never[] }>("legal_facts.diff").changes,
      }),
    },
  }),
  s("document-versions", `${doc}?tab=versions`),
  s("parties", `${base}/parties`),
  s("templates", `${base}/templates`),
  s("template-editor", tpl, { ops: dpa, frames: true }),
  s("template-lint", tpl, {
    frames: true,
    ops: {
      ...dpa,
      "legal_templates.preview": () => {
        throw mockError("invalid_input", "the template has 2 problems", {
          status: 422,
          details: {
            errors: [
              { locale: "en", message: "vars.main_agreement is not a variable of this template" },
              { locale: "de", message: "vars.dienste is not a variable of this template" },
            ],
          },
        });
      },
    },
  }),
  s("template-variables", tpl, { ops: dpa, frames: true, clicks: ["Variables (3)"] }),
  s("template-versions", `${tpl}?tab=versions`, { ops: dpa }),
  s("template-settings", `${tpl}?tab=settings`, { ops: dpa }),
  s("signatures", `${base}/signatures`),
  s("signature-new", `${base}/signatures/new?document=${document().id}`, { frames: true }),
  s("signature-fields", `${base}/signatures/new?document=${document().id}`, {
    frames: true,
    ops: {
      ...ops,
      "legal_documents.get": () => {
        const d = detail();
        return { ...d, html: null, fields: [], version: { ...d.version, source: "uploaded" } };
      },
    },
    clicks: ["Place signature blocks"],
  }),
  s("envelope", env, { frames: true }),
  s("pages", `${base}/pages`),
  s("page-documents", page, { frames: true }),
  s("page-fields", `${page}?tab=fields`, { frames: true }),
  s("page-verification", `${page}?tab=verification`, { frames: true, widths: [1280, 768] }),
  s("page-texts", `${page}?tab=texts`, { frames: true, widths: [1280, 768] }),
  s("page-look", `${page}?tab=look`, { frames: true, widths: [1280] }),
  s("page-protection", `${page}?tab=protection`, { frames: true, widths: [1280, 768] }),
  s("page-delivery", `${page}?tab=delivery`, { frames: true, widths: [1280, 768] }),
  s("page-preview", `${page}?tab=preview`, { frames: true, widths: [768] }),
  s("page-code", page, { frames: true, click: "Get code", widths: [1280, 768] }),
  s("requests", `${base}/requests`),
  // the drawer is modal: the page behind it has no reachable heading
  s("request", `${base}/requests?request=${requests()[0].id}`, { waitFor: "HRB 12345" }),
  s("subprocessors", `${base}/subprocessors`),
  s("subprocessors-notify", `${base}/subprocessors`, {
    play: async (p) => {
      await p.getByRole("button", { name: "Publish and notify" }).first().click();
      await p.getByRole("alertdialog").waitFor();
    },
  }),
  s("subscribers", `${base}/subprocessors?view=subscribers`, { widths: [1280, 768] }),
  s("ropa", `${base}/ropa`),
  s("policies", `${base}/policies`),
  s("settings", `${base}/settings`),
];
