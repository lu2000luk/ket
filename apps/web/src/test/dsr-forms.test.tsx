// The data request form builder and its inbox (roadmap #276, 14 §15) against the mocked API: what an edit sends, that
// publishing saves first, that the preview gets the unsaved draft, and the decisions on a submission.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError, type OpName } from "@/lib/api";
import { freeKey, originOf, sendable, withText } from "@/lib/dsr";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { dataRequestForm, STRINGS } from "@/test/dsr-form";
import { renderRoute } from "@/test/render";

const base = "/acme/app/production/compliance/requests";
const PERMS = ["compliance:read", "compliance:write", "dsr:read", "dsr:write", "pii:read"];

type Handler = (input: Record<string, unknown>) => unknown;
const api = (ops: Partial<Record<string, Handler>>, perms = PERMS) =>
  mockApi({
    requests: signedIn(
      me({
        orgs: [org("acme", [project("app", [env("production", "production")], perms)], "owner")],
      }),
    ),
    ops: ops as Partial<Record<OpName, Handler>>,
  });
const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.kind === "op" && c.name === name).map((c) => c.input);

const preview = (over: Record<string, unknown> = {}) => ({
  html: "<!doctype html><html><head></head><body><h1>Privacy request</h1></body></html>",
  definition: { strings: STRINGS },
  emails: [
    {
      kind: "verify",
      subject: "Confirm",
      text: "Click",
      template: { subject: "Confirm {{ app }}", body: "Click {{ verify_url }}" },
    },
  ],
  missing: [],
  problems: [],
  ...over,
});

const builder = (over: Partial<Record<string, Handler>> = {}) => {
  const stored = dataRequestForm();
  return {
    "dsr_forms.get": () => stored,
    "dsr_forms.preview": () => preview(),
    "dsr_forms.update": (i: Record<string, unknown>) => ({
      ...stored,
      ...i,
      id: stored.id,
      unpublished_changes: true,
    }),
    "dsr_forms.publish": () => ({ ...stored, version: 4 }),
    "integrations.list": () => ({ integrations: [], next: null }),
    "members.list": () => ({ members: [], next: null }),
    ...over,
  };
};

describe("the form builder", () => {
  it("sends only the changed part, and publishing saves it first", async () => {
    const a = api(builder());
    const { findByRole, user } = renderRoute(`${base}/forms/dsf_1`, { api: a });
    const publish = await findByRole("button", { name: "Publish" });
    // nothing to publish yet
    expect(publish.hasAttribute("disabled")).toBe(true);
    expect(publish.hasAttribute("aria-haspopup")).toBe(false);
    await user.click(await findByRole("switch", { name: "Offer Appeal" }));
    await waitFor(() => expect(publish.hasAttribute("disabled")).toBe(false));
    // the preview gets the draft before it is saved
    await waitFor(() =>
      expect(calls(a, "dsr_forms.preview").some((i) => (i as { draft?: unknown }).draft)).toBe(
        true,
      ),
    );
    await user.click(publish);
    await waitFor(() => expect(calls(a, "dsr_forms.publish")).toHaveLength(1));
    const [sent] = calls(a, "dsr_forms.update") as Record<string, unknown>[];
    expect(Object.keys(sent).sort()).toEqual(["env_id", "id", "request_types"]);
    const types = sent.request_types as Record<string, unknown>[];
    expect(types.find((x) => x.type === "appeal")?.enabled).toBe(true);
    // "not set" is left out: the server refuses null there
    expect(JSON.stringify(sent)).not.toContain("null");
    const names = a.calls.filter((c) => c.kind === "op").map((c) => c.name);
    expect(names.indexOf("dsr_forms.update")).toBeLessThan(names.indexOf("dsr_forms.publish"));
  });

  it("adds a field and edits texts in the chosen language", async () => {
    const a = api(builder());
    const { findByRole, findByText, user } = renderRoute(`${base}/forms/dsf_1?tab=fields`, {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Add a field" }));
    await user.click(await findByRole("menuitem", { name: "Phone number" }));
    await user.click(await findByRole("tab", { name: "Texts" }));
    await user.click(await findByText("German"));
    const button = await findByRole("textbox", { name: "Button" });
    await user.clear(button);
    await user.type(button, "Senden");
    await user.click(await findByRole("button", { name: "Save draft" }));
    await waitFor(() => expect(calls(a, "dsr_forms.update")).toHaveLength(1));
    const sent = calls(a, "dsr_forms.update")[0] as {
      fields: { key: string }[];
      content: Record<string, { strings: Record<string, string> }>;
    };
    expect(sent.fields.map((f) => f.key)).toEqual([
      "email",
      "correction",
      "reason",
      "proof",
      "phone",
    ]);
    expect(sent.content.de.strings).toEqual({ title: "Ihre Daten bei Acme", submit: "Senden" });
    expect(sent.content.en.strings.title).toBe("Your data at Acme");
  });

  it("says what stops publishing and where to fix it", async () => {
    const a = api(
      builder({
        "dsr_forms.preview": () =>
          preview({ problems: [{ code: "captcha_integration", message: "no cap" }] }),
      }),
    );
    const { findByRole, findByText, user, router } = renderRoute(`${base}/forms/dsf_1`, { api: a });
    await user.click(await findByRole("button", { name: "Publish, 1 problem" }));
    expect(await findByText(/captcha integration is not installed/)).toBeTruthy();
    await user.click(await findByRole("button", { name: "Fix" }));
    await waitFor(() => expect(router.state.location.search).toEqual({ tab: "protection" }));
    expect(calls(a, "dsr_forms.publish")).toEqual([]);
  });

  it("says that the integrations could not be read instead of that there are none", async () => {
    let up = false;
    const a = api(
      builder({
        "dsr_forms.get": () =>
          dataRequestForm({
            routing: { notify: [], auto_create: true, assignee_member_id: null },
          }),
        "integrations.list": () => {
          if (!up) throw new ApiError(503, "unavailable", "the database does not answer");
          return { integrations: [], next: null };
        },
      }),
    );
    const { findByRole, findByText, queryByText, user } = renderRoute(
      `${base}/forms/dsf_1?tab=routing`,
      { api: a },
    );
    expect(await findByText(/could not be read: the database does not answer/)).toBeTruthy();
    expect(queryByText("Add a notification integration first.")).toBeNull();
    up = true;
    await user.click(await findByRole("button", { name: "Retry" }));
    expect(await findByText("Add a notification integration first.")).toBeTruthy();
  });

  it("creates a form from its name", async () => {
    const a = api({
      ...builder(),
      "dsr_forms.list": () => ({ forms: [], next: null }),
      "dsr_forms.create": () => dataRequestForm({ status: "draft" }),
    });
    const { findByRole, user, router } = renderRoute(`${base}/forms`, { api: a });
    // the header's button steps aside once the list turns out empty
    await waitFor(() =>
      expect(document.querySelector("[data-slot=empty-state] button")).toBeTruthy(),
    );
    await user.click(await findByRole("button", { name: "New form" }));
    await user.type(await findByRole("textbox", { name: "Name" }), "Your Data, please");
    await user.click(await findByRole("button", { name: "Create form" }));
    await waitFor(() =>
      expect(calls(a, "dsr_forms.create")).toEqual([
        { env_id: "env_production", name: "Your Data, please", slug: "your-data-please" },
      ]),
    );
    await waitFor(() =>
      expect(router.state.location.pathname).toBe(`${base}/forms/${dataRequestForm().id}`),
    );
  });
});

const submission = (over: Record<string, unknown> = {}) => ({
  id: "dss_1",
  form_id: "dsf_1",
  form_version: 3,
  env_id: "env_production",
  status: "needs_review",
  type: "access",
  jurisdiction: "gdpr",
  verified_via: ["email"],
  matched: true,
  dsr_id: null,
  source: "page",
  client: { country: "DE", browser: "Firefox" },
  locale: "en",
  reason: "a document was uploaded",
  waiting_for_reply: false,
  files: 0,
  deadline_at: "2027-01-10T10:00:00Z",
  submitted_at: "2026-12-11T10:00:00Z",
  verified_at: "2026-12-11T10:02:00Z",
  expires_at: null,
  closed_at: null,
  redacted_at: null,
  ...over,
});
const detail = (over: Record<string, unknown> = {}) => ({
  ...submission(over),
  form: { id: "dsf_1", slug: "privacy", name: "Privacy requests" },
  identity: { email: "ann@example.com" },
  matched_user_id: "usr_1",
  contact_email: "ann@example.com",
  answers: { details: "All of it" },
  messages: [],
  documents: [],
  ...over,
});
const inbox = (over: Partial<Record<string, Handler>> = {}) => ({
  "dsr_submissions.list": () => ({
    submissions: [submission(), submission({ id: "dss_2", type: "erase", status: "verified" })],
    next: null,
  }),
  "dsr_forms.list": () => ({ forms: [dataRequestForm({ id: "dsf_1" })], next: null }),
  "dsr_submissions.get": (i: Record<string, unknown>) =>
    detail(i.id === "dss_2" ? { id: "dss_2", type: "erase", status: "verified" } : {}),
  "dsr_submissions.accept": () => submission({ status: "accepted", dsr_id: "dsr_1" }),
  "dsr_submissions.reject": () => submission({ status: "rejected" }),
  "dsr_submissions.request_info": () => submission({ waiting_for_reply: true }),
  ...over,
});

describe("the inbox", () => {
  it("lists what waits, and accepting goes on with the next one", async () => {
    const a = api(inbox());
    const { findByRole, findByText, user, router } = renderRoute(`${base}/inbox?submission=dss_1`, {
      api: a,
    });
    expect(await findByText("ann@example.com")).toBeTruthy();
    expect(calls(a, "dsr_submissions.list")[0]).toMatchObject({ undecided: true });
    await user.click(await findByRole("button", { name: "Accept" }));
    await user.click(
      within(await findByRole("alertdialog")).getByRole("button", { name: "Accept" }),
    );
    await waitFor(() =>
      expect(calls(a, "dsr_submissions.accept")).toEqual([
        { env_id: "env_production", id: "dss_1" },
      ]),
    );
    await waitFor(() =>
      expect(router.state.location.search).toMatchObject({ submission: "dss_2" }),
    );
  });

  it("shows answers and documents under the form's labels", async () => {
    const a = api(
      inbox({
        "dsr_submissions.get": () =>
          detail({
            fields: [
              {
                key: "why",
                label: "Why are you leaving?",
                options: [{ value: "option", label: "Privacy" }],
              },
              { key: "proof", label: "Proof of identity", options: [] },
            ],
            answers: { why: ["option", "removed"], gone: "typed" },
            documents: [
              { id: "att_1", field: "proof", type: "application/pdf", size: 1, url: null },
            ],
          }),
      }),
    );
    const { findByText } = renderRoute(`${base}/inbox?submission=dss_1`, { api: a });
    expect(await findByText("Why are you leaving?")).toBeTruthy();
    expect(await findByText("Privacy, removed")).toBeTruthy();
    expect(await findByText("Proof of identity")).toBeTruthy();
    expect(await findByText("gone")).toBeTruthy();
  });

  it("rejects only with a reason, and asks a question", async () => {
    const a = api(inbox());
    const { findByRole, user } = renderRoute(`${base}/inbox?submission=dss_1`, { api: a });
    await user.click(await findByRole("button", { name: "Ask for more" }));
    let dialog = within(await findByRole("alertdialog"));
    await user.type(dialog.getByRole("textbox"), "Which account?");
    await user.click(dialog.getByRole("button", { name: "Send question" }));
    await waitFor(() =>
      expect(calls(a, "dsr_submissions.request_info")).toEqual([
        { env_id: "env_production", id: "dss_1", message: "Which account?" },
      ]),
    );
    await user.click(await findByRole("button", { name: "Reject" }));
    dialog = within(await findByRole("alertdialog"));
    const confirm = dialog.getByRole("button", { name: "Reject" });
    expect(confirm.hasAttribute("disabled")).toBe(true);
    await user.type(dialog.getByRole("textbox"), "Not you.");
    await user.click(confirm);
    await waitFor(() =>
      expect(calls(a, "dsr_submissions.reject")).toEqual([
        { env_id: "env_production", id: "dss_1", reason: "Not you." },
      ]),
    );
  });

  it("shows no decision without dsr:write and says what is masked", async () => {
    const a = api(
      inbox({
        "dsr_submissions.get": () =>
          detail({ identity: null, answers: null, messages: null, documents: null }),
      }),
      ["compliance:read", "dsr:read"],
    );
    const { findByText, queryByRole } = renderRoute(`${base}/inbox?submission=dss_1`, { api: a });
    expect(await findByText("masked")).toBeTruthy();
    expect(queryByRole("button", { name: "Accept" })).toBeNull();
  });
});

describe("helpers", () => {
  it("sends nothing that is not set, and keeps texts per language", () => {
    expect(sendable({ a: null, b: [{ c: undefined, d: 0 }], e: "" })).toEqual({
      b: [{ d: 0 }],
      e: "",
    });
    expect(withText({ en: "a", de: "b" }, "de", "")).toEqual({ en: "a" });
    expect(freeKey("Order number", ["order_number"])).toBe("order_number_2");
    expect(freeKey("123", [])).toBe("field");
  });

  it("takes an origin from what is pasted", () => {
    expect(originOf("shop.example/page?x=1")).toBe("https://shop.example");
    expect(originOf("http://localhost:3000/")).toBe("http://localhost:3000");
    expect(originOf("not a site")).toBeNull();
  });
});
