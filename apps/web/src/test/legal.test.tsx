// The legal dashboard (roadmap #430, 22 §27) against the mocked API: every route renders, the template editor shows the
// server's problems where they are, the request page builder sends what changed, dangerous steps are asked first.
import { fireEvent, render, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { describe, expect, it, vi } from "vitest";
import { VariablesPanel } from "@/components/legal/template-editor";
import { ApiError, type OpName } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  lg,
  lintErrors,
  lintMarkers,
  lintPlace,
  renameVar,
  type TemplateContent,
  varUses,
} from "@/lib/legal";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import {
  document,
  envelope,
  legalOps,
  requestPage,
  requests,
  STRINGS,
  template,
  templates,
} from "@/test/legal";
import { renderRoute } from "@/test/render";

type Marker = { line: number; col: number; message: string };
vi.mock("@/components/editor", () => ({
  CodeEditor: (p: {
    value: string;
    label: string;
    readOnly?: boolean;
    markers?: Marker[];
    onChange?: (v: string) => void;
  }) => (
    <>
      <textarea
        aria-label={p.label}
        value={p.value}
        readOnly={p.readOnly}
        onChange={(e) => p.onChange?.(e.target.value)}
      />
      <output aria-label="markers">
        {(p.markers ?? []).map((m) => `${m.line}:${m.col} ${m.message}`).join("|")}
      </output>
    </>
  ),
  DiffEditor: () => null,
}));

const base = "/acme/app/production/compliance/legal";
const PERMS = [
  "compliance:read",
  "legal:read",
  "legal:write",
  "legal:admin",
  "legal:delete",
  "pii:read",
  "members:read",
  "integrations:read",
];
type Handler = (input: Record<string, unknown>) => unknown;
const api = (over: Partial<Record<string, Handler>> = {}, perms = PERMS) =>
  mockApi({
    requests: signedIn(
      me({
        orgs: [org("acme", [project("app", [env("production", "production")], perms)], "owner")],
      }),
    ),
    ops: { ...legalOps(), ...over } as Partial<Record<OpName, Handler>>,
  });
const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls
    .filter((c) => c.kind === "op" && c.name === name)
    .map((c) => c.input as Record<string, unknown>);

describe("every page renders", () => {
  it.each([
    ["", "Legal", "Northwind Traders International Holdings B.V."],
    [`/documents/${document().id}`, "Data Processing Agreement", "DPA-2026-0001"],
    [`/documents/${document().id}?tab=versions`, "Data Processing Agreement", "Version 1"],
    ["/parties", "Legal", "Contoso Ltd"],
    ["/templates", "Legal", "Enterprise DPA"],
    [`/templates/${template().id}`, "Mutual NDA", "acme-nda"],
    [`/templates/${template().id}?tab=versions`, "Mutual NDA", "First version"],
    [`/templates/${template().id}?tab=settings`, "Mutual NDA", "Type"],
    ["/signatures", "Legal", "Mutual NDA"],
    [`/signatures/${envelope().id}`, "Data Processing Agreement", "Erika Muster"],
    ["/pages", "Legal", "NDA for partners"],
    [`/pages/${requestPage().id}`, "DPA requests", "Data processing agreement"],
    ["/requests?status=all", "Legal", "v.dijk@northwind.example"],
    ["/subprocessors", "Legal", "Hetzner Online GmbH"],
    ["/subprocessors?view=subscribers", "Legal", "legal@northwind.example"],
    ["/ropa", "Legal", "Customer support"],
    ["/policies", "Legal", "Privacy policy"],
    ["/settings", "Legal", "Seal"],
  ])("%s", async (path, title, text) => {
    const a = api();
    const v = renderRoute(base + path, { api: a });
    expect(await v.findByRole("heading", { level: 1, name: title })).toBeTruthy();
    expect((await v.findAllByText(text)).length).toBeGreaterThan(0);
    // an Op without a fixture would show here
    await waitFor(() => expect(v.queryByText(/unmocked/)).toBeNull());
  });

  it("asks for the permission instead of showing an empty page", async () => {
    const a = api({}, ["compliance:read"]);
    const v = renderRoute(base, { api: a });
    expect(await v.findByText(t("state.no_access"))).toBeTruthy();
    expect(calls(a, "legal_documents.list")).toEqual([]);
  });

  it("hides what a reader cannot do", async () => {
    const v = renderRoute(`${base}/templates/${template().id}`, {
      api: api({}, ["compliance:read", "legal:read"]),
    });
    await v.findByRole("heading", { level: 1, name: "Mutual NDA" });
    expect(v.queryByRole("button", { name: "Publish" })).toBeNull();
    expect(
      (v.getByRole("textbox", { name: "Text in Markdown" }) as HTMLTextAreaElement).readOnly,
    ).toBe(true);
  });
});

describe("template lint", () => {
  const body = "# {{ doc.title }}\n<!-- {{ vars.term }} -->\nFor {{ vars.term }} months\n";

  it("finds the place of a problem", () => {
    expect(lintPlace("unexpected tag on line 3, col 5", body)).toEqual({ line: 3, col: 5 });
    // the use in the comment is not the one
    expect(lintPlace("vars.term is not a variable", body)).toEqual({ line: 3, col: 8 });
    expect(
      lintPlace('{% signature "party" %} needs a width', 'a\n{% signature "party" %}'),
    ).toEqual({
      line: 2,
      col: 1,
    });
    expect(lintPlace("something else", body)).toEqual({ line: 1, col: 1 });
  });

  it("marks only the language in the editor and takes problems from refusals alone", () => {
    const errors = [
      { locale: "en", message: "vars.term is not a variable" },
      { locale: "de", message: "vars.x is not a variable" },
      { message: "the default language has no text" },
    ];
    expect(lintMarkers(errors, "en", body)).toHaveLength(1);
    expect(lintErrors(new ApiError(422, "invalid_input", "no", { errors }))).toEqual(errors);
    expect(lintErrors(new ApiError(502, "upstream", "no", { errors }))).toEqual([]);
    expect(lintErrors(new Error("no"))).toEqual([]);
  });

  it("renames a variable everywhere it is used", () => {
    const c = renameVar(template().content, "months", "term");
    expect(varUses(c, "months")).toBe(0);
    expect(varUses(c, "term")).toBe(1);
    expect(Object.keys(c.vars_schema.properties ?? {})).toEqual(["term"]);
    expect(c.filled_by).toEqual({ term: "owner" });
  });
});

describe("the template editor", () => {
  const path = `${base}/templates/${template().id}`;
  const refuse = (message: string) => () => {
    throw new ApiError(422, "invalid_input", "the template has 1 problem", {
      errors: [{ locale: "en", message }],
    });
  };

  it("underlines what the preview refuses, and a save sends the whole text", async () => {
    const a = api({
      "legal_templates.preview": (i) =>
        JSON.stringify(i.content).includes("vars.nope")
          ? refuse("vars.nope is not a variable of this template")()
          : { html: "<p>ok</p>", locale: "en", markdown: "ok", missing: [], fields: [], pdf: null },
      "legal_templates.update": (i) => ({ ...template(), content: i.content, has_draft: true }),
      "legal_templates.publish": () => ({ ...template(), version: 2 }),
    });
    const v = renderRoute(path, { api: a });
    const text = await v.findByRole("textbox", { name: "Text in Markdown" });
    fireEvent.change(text, { target: { value: "# NDA\n\nFor {{ vars.nope }}\n" } });
    await waitFor(
      () =>
        expect(v.getByLabelText("markers").textContent).toBe(
          "3:8 vars.nope is not a variable of this template",
        ),
      { timeout: 3000 },
    );
    // said under the editor too, with the line
    expect(within(v.getByRole("list", { name: "Problems" })).getByText(/line 3/i)).toBeTruthy();
    fireEvent.change(text, { target: { value: "# NDA\n\nFor {{ vars.months }}\n" } });
    await waitFor(() => expect(v.getByLabelText("markers").textContent).toBe(""), {
      timeout: 3000,
    });
    // publishing saves first
    await v.user.click(v.getByRole("button", { name: "Publish" }));
    const dialog = await v.findByRole("dialog");
    await v.user.click(within(dialog).getByRole("button", { name: "Publish" }));
    await waitFor(() => expect(calls(a, "legal_templates.publish")).toHaveLength(1));
    const [sent] = calls(a, "legal_templates.update") as { content: { locales: unknown } }[];
    expect(sent.content.locales).toEqual({
      en: { title: "Mutual NDA", body: "# NDA\n\nFor {{ vars.months }}\n" },
    });
  });

  it("a refused save keeps the text and shows the problems", async () => {
    const a = api({ "legal_templates.update": refuse("vars.months cannot be a list") });
    const v = renderRoute(path, { api: a });
    const text = await v.findByRole("textbox", { name: "Text in Markdown" });
    fireEvent.change(text, { target: { value: "{{ vars.months }}" } });
    await v.user.click(v.getByRole("button", { name: "Save draft" }));
    await waitFor(() =>
      expect(v.getByLabelText("markers").textContent).toBe("1:4 vars.months cannot be a list"),
    );
    expect((text as HTMLTextAreaElement).value).toBe("{{ vars.months }}");
  });

  it("says it is not legal advice, and a built-in template is copied to be edited", async () => {
    const v = renderRoute(`${base}/templates/ket-dpa`, { api: api() });
    expect(await v.findByText(/^A starting point, not legal advice/)).toBeTruthy();
    expect(
      (v.getByRole("textbox", { name: "Text in Markdown" }) as HTMLTextAreaElement).readOnly,
    ).toBe(true);
    expect(v.getByRole("button", { name: "Duplicate to edit" })).toBeTruthy();
    expect(v.queryByRole("button", { name: "Save draft" })).toBeNull();
  });
});

function Variables({
  start,
  onContent,
}: {
  start: TemplateContent;
  onContent: (c: TemplateContent) => void;
}) {
  const [content, setContent] = useState(start);
  return (
    <VariablesPanel
      content={content}
      onChange={(c) => {
        setContent(c);
        onContent(c);
      }}
      readOnly={false}
    />
  );
}

describe("the variables of a template", () => {
  it("a deleted row takes its open form along, a rename keeps it", async () => {
    const text = (v: string) => ({ type: "string", description: v });
    const start = {
      ...template().content,
      filled_by: {},
      vars_schema: { properties: { one: text("1"), two: text("2"), three: text("3") } },
    } as unknown as TemplateContent;
    let now = start;
    const user = userEvent.setup();
    const v = render(<Variables start={start} onContent={(c) => (now = c)} />);
    const names = () => v.queryAllByRole("textbox", { name: "Name" }) as HTMLInputElement[];
    await user.click(v.getByRole("button", { name: /^two/ }));
    await user.clear(names()[0]);
    await user.type(names()[0], "second");
    await user.tab();
    expect(Object.keys(now.vars_schema.properties ?? {})).toEqual(["one", "second", "three"]);
    expect(names().map((x) => x.value)).toEqual(["second"]);
    await user.click(v.getByRole("button", { name: t("lgt.var_actions", { name: "second" }) }));
    await user.click(await v.findByRole("menuitem", { name: /Delete/ }));
    const ask = await v.findByRole("alertdialog");
    await user.click(within(ask).getByRole("button", { name: /Delete/ }));
    await waitFor(() =>
      expect(Object.keys(now.vars_schema.properties ?? {})).toEqual(["one", "three"]),
    );
    expect(names()).toEqual([]);
    await user.click(v.getByRole("button", { name: /^three/ }));
    expect(names().map((x) => x.value)).toEqual(["three"]);
  });
});

describe("an envelope", () => {
  const path = `${base}/signatures/${envelope().id}`;
  const saved = () => {
    const e = envelope({ status: "draft", sent_at: null, provider: "ket", embedded: false });
    return { ...e, signers: e.signers.map((s) => ({ ...s, access_code: false })) };
  };
  const edit = async (over: Partial<Record<string, Handler>> = {}) => {
    const a = api({
      "legal_envelopes.get": saved,
      "legal_envelopes.update": saved,
      ...over,
    });
    const v = renderRoute(path, { api: a });
    await v.findByRole("form", { name: t("lge.editor") });
    return { a, v };
  };
  const pick = async (v: ReturnType<typeof renderRoute>, name: string) => {
    await v.user.click(v.getByRole("combobox", { name: t("lge.provider") }));
    await v.user.click(await v.findByRole("option", { name }));
  };

  it("sends the signers again with a new provider, and only a service signs inside an app", async () => {
    const { a, v } = await edit();
    const embed = t("common.add_field", { label: t("lge.embedded") });
    expect(v.queryByRole("button", { name: embed })).toBeNull();
    await v.user.click(
      v.getByRole("button", { name: t("common.add_field", { label: t("lge.provider") }) }),
    );
    await pick(v, "docusign-eu");
    await v.user.click(v.getByRole("button", { name: embed }));
    await pick(v, "Ket");
    expect(v.queryByRole("switch", { name: t("lge.embedded") })).toBeNull();
    await pick(v, "docusign-eu");
    await v.user.click(v.getByRole("button", { name: t("lgd.save_draft") }));
    await waitFor(() => expect(calls(a, "legal_envelopes.update")).toHaveLength(1));
    const [sent] = calls(a, "legal_envelopes.update");
    expect(sent).toMatchObject({ provider: "int_2", embedded: false });
    expect(sent.signers).toHaveLength(2);
  });

  it("undo puts back the removed signer alone", async () => {
    const { v } = await edit();
    const mails = () =>
      (v.queryAllByRole("textbox", { name: t("lgp.email") }) as HTMLInputElement[]).map(
        (x) => x.value,
      );
    await v.user.click(v.getByRole("button", { name: t("lge.add_signer") }));
    await v.user.click(await v.findByRole("menuitem", { name: "Witness" }));
    const before = mails();
    const [first] = saved().signers;
    await v.user.click(
      v.getByRole("button", { name: t("lge.signer_actions", { name: "Witness" }) }),
    );
    await v.user.click(await v.findByRole("menuitem", { name: t("lge.remove_signer") }));
    await waitFor(() => expect(mails()).toHaveLength(before.length - 1));
    fireEvent.change(v.getByDisplayValue(first.email ?? ""), {
      target: { value: "new@x.example" },
    });
    await v.user.click(await v.findByRole("button", { name: t("toast.undo") }));
    await waitFor(() => expect(mails()).toHaveLength(before.length));
    expect(mails()).toEqual(before.map((m) => (m === first.email ? "new@x.example" : m)));
  });

  it("asks before unsaved changes are left", async () => {
    const { v } = await edit();
    const [first] = saved().signers;
    fireEvent.change(v.getByDisplayValue(first.email ?? ""), {
      target: { value: "new@x.example" },
    });
    void v.router.navigate({ to: `${base}/signatures` as "/" });
    const ask = await v.findByRole("alertdialog");
    expect(within(ask).getByText(t("dsrf.leave_title"))).toBeTruthy();
    expect(v.router.state.location.pathname).toBe(path);
    await v.user.click(within(ask).getByRole("button", { name: t("dsrf.leave") }));
    await waitFor(() => expect(v.router.state.location.pathname).toBe(`${base}/signatures`));
  });

  it("asks before another tab drops the details of a document", async () => {
    const v = renderRoute(`${base}/documents/${document().id}?tab=details`, { api: api() });
    const title = await v.findByRole("textbox", { name: t("lgd.title") });
    fireEvent.change(title, { target: { value: "Another title" } });
    await v.user.click(v.getByRole("link", { name: t("lgd.tab_versions") }));
    const ask = await v.findByRole("alertdialog");
    await v.user.click(within(ask).getByRole("button", { name: t("common.cancel") }));
    expect((title as HTMLInputElement).value).toBe("Another title");
    expect(v.router.state.location.search).toEqual({ tab: "details" });
  });

  it.each([
    [false, "ket"],
    [false, "int_2"],
    [true, "int_2"],
  ])("a signing link is there only for embedded signing (%s, %s)", async (embedded, provider) => {
    const v = renderRoute(path, {
      api: api({ "legal_envelopes.get": () => envelope({ embedded, provider }) }),
    });
    const [first] = envelope().signers;
    const row = (await v.findByText(first.name ?? "")).closest("li") as HTMLElement;
    fireEvent.contextMenu(row);
    if (embedded) expect(await v.findByRole("menuitem", { name: t("lge.copy_link") })).toBeTruthy();
    else {
      expect(await v.findByRole("menuitem", { name: t("lge.remind_one") })).toBeTruthy();
      expect(v.queryByRole("menuitem", { name: t("lge.copy_link") })).toBeNull();
    }
  });

  it("names every step the server writes for a signature service", () => {
    expect(lg("ev", "delivered")).not.toBe("delivered");
    expect(lg("ev", "failed")).not.toBe("failed");
  });
});

describe("the request page builder", () => {
  const path = `${base}/pages/${requestPage().id}`;

  it("previews and sends only the changed part; publishing saves it first", async () => {
    const stored = requestPage();
    const a = api({
      "legal_request_pages.update": (i) => ({ ...stored, ...i, changed: true }),
      "legal_request_pages.publish": () => ({ ...stored, version: 2 }),
    });
    const v = renderRoute(`${path}?tab=fields`, { api: a });
    const publish = await v.findByRole("button", { name: "Publish" });
    expect(publish.hasAttribute("disabled")).toBe(true);
    const vat = await v.findByRole("group", { name: "VAT number" });
    await v.user.click(within(vat).getByRole("button", { name: "Required" }));
    await waitFor(() => {
      const last = calls(a, "legal_request_pages.preview").at(-1) as {
        draft?: Record<string, unknown>;
      };
      expect(last.draft).toEqual({ fields: { ...stored.fields, vat_number: "required" } });
    });
    await v.user.click(publish);
    await waitFor(() => expect(calls(a, "legal_request_pages.publish")).toHaveLength(1));
    const [sent] = calls(a, "legal_request_pages.update");
    expect(Object.keys(sent).sort()).toEqual(["fields", "id", "project_id"]);
  });

  it("offers a document and takes one away", async () => {
    const stored = requestPage();
    const a = api({
      "legal_request_pages.update": (i) => ({ ...stored, ...i }),
      "legal_templates.list": () => ({ templates: templates(), next: null }),
    });
    const v = renderRoute(path, { api: a });
    await v.user.click(await v.findByRole("combobox", { name: "Add document" }));
    await v.user.click(await v.findByRole("option", { name: /Enterprise DPA/ }));
    await v.user.click(v.getByRole("button", { name: "Save draft" }));
    await waitFor(() => expect(calls(a, "legal_request_pages.update")).toHaveLength(1));
    const [sent] = calls(a, "legal_request_pages.update") as {
      documents: { template: string; approval: string }[];
    }[];
    expect(sent.documents.map((d) => [d.template, d.approval])).toEqual([
      ["ket-dpa", "review"],
      ["ket-baa", "auto"],
      ["enterprise-dpa", "review"],
    ]);
  });

  it("names what stops publishing and leads to the tab that fixes it", async () => {
    const a = api({
      "legal_request_pages.get": () => requestPage({ changed: true, documents: [] }),
      "legal_request_pages.preview": () => ({
        html: "",
        locale: "en",
        strings: STRINGS,
        missing: [],
        problems: [{ code: "no_document", message: "the page offers no document" }],
      }),
    });
    const v = renderRoute(`${path}?tab=protection`, { api: a });
    const publish = await v.findByRole("button", { name: "Publish" });
    await waitFor(() => expect(publish.getAttribute("aria-haspopup")).toBeTruthy());
    await v.user.click(publish);
    await v.user.click(await v.findByRole("button", { name: "Fix" }));
    expect(await v.findByText("Add document")).toBeTruthy();
    expect(calls(a, "legal_request_pages.publish")).toEqual([]);
  });
});

describe("steps that cannot be taken back", () => {
  it("a request is rejected with a reason the customer gets", async () => {
    const a = api({ "legal_requests.reject": () => ({ ...requests()[0], status: "rejected" }) });
    const v = renderRoute(`${base}/requests?request=${requests()[0].id}`, { api: a });
    const drawer = await v.findByRole("dialog");
    await v.user.click(await within(drawer).findByRole("button", { name: "Reject" }));
    const ask = await v.findByRole("alertdialog").catch(() => v.getAllByRole("dialog").at(-1));
    const dialog = ask as HTMLElement;
    expect(calls(a, "legal_requests.reject")).toEqual([]);
    await v.user.type(within(dialog).getByRole("textbox"), "We have an agreement already.");
    await v.user.click(within(dialog).getByRole("button", { name: "Reject" }));
    await waitFor(() => expect(calls(a, "legal_requests.reject")).toHaveLength(1));
    expect(calls(a, "legal_requests.reject")[0]).toMatchObject({
      id: requests()[0].id,
      answer: "We have an agreement already.",
    });
  });

  it("the sub-processor notice says who gets it before anything is sent", async () => {
    const a = api();
    const v = renderRoute(`${base}/subprocessors`, { api: a });
    await v.user.click(await v.findByRole("button", { name: "Publish and notify" }));
    const dialog = await v.findByRole("alertdialog");
    expect(await within(dialog).findByText(/12/)).toBeTruthy();
    const sent = () => calls(a, "subprocessors.publish_notice").filter((i) => !i.dry_run);
    expect(calls(a, "subprocessors.publish_notice").length).toBeGreaterThan(0);
    expect(sent()).toEqual([]);
    await v.user.click(within(dialog).getByRole("button", { name: "Publish and notify" }));
    await waitFor(() => expect(sent()).toHaveLength(1));
  });
});
