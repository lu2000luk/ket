import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpInput } from "@/lib/api";
import {
  BUILTIN_OPTIONS,
  cleanQuestion,
  distributionRows,
  type FeedbackItem,
  type FeedbackSettings,
  keyFromName,
  questionsProblem,
  rowLabel,
  type Survey,
  thumbs,
  validateOptions,
} from "@/lib/feedback";
import { listInput, parseFeedbackSearch } from "@/routes/$org.$project.$env.feedback.index";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = [
  "feedback:read",
  "feedback:write",
  "surveys:read",
  "surveys:write",
  "crashes:read",
  "users:read",
  "pii:read",
  "flags:read",
];

function member(perms = PERMS) {
  const o = org("acme", [project("app", [env("production", "production"), env("staging")], perms)]);
  return me({ orgs: [o] });
}

const fb = (id: string, extra: Partial<FeedbackItem> = {}): FeedbackItem => ({
  id,
  env_id: "env_production",
  source: "widget",
  kind: "bug",
  status: "new",
  priority: null,
  category: null,
  tags: [],
  assignee_member_id: null,
  message: `Coupon broken ${id}`,
  rating: null,
  rating_scale: null,
  sentiment: { value: "negative", label: "Negative", score: 0 },
  estimated_score: null,
  email: "x@example.com",
  url: "https://app.example.com/checkout",
  user_id: "usr_1",
  app_user_id: "u_123",
  anonymous_id: null,
  identity_verified: false,
  session_id: null,
  crash_id: null,
  issue_id: null,
  event_id: null,
  ai_conversation_id: null,
  ai_message_id: null,
  ai_request_id: null,
  has_screenshot: false,
  metadata: { plan: "free" },
  ai: null,
  cluster_id: null,
  survey_id: null,
  ai_triaged_at: null,
  inserted_at: "2026-11-21T10:00:00.000000Z",
  updated_at: "2026-11-21T10:00:00.000000Z",
  ...extra,
});

const OPTIONS = [
  { value: "bad", label: "Bad", icon: "😞", score: 0 },
  { value: "good", label: "Good", icon: "🙂", score: 1 },
];

const settings = (over: Partial<FeedbackSettings> = {}): FeedbackSettings => ({
  project_id: "prj_app",
  env_id: null,
  scope: "project",
  stored: {},
  effective: {
    sentiment_options: BUILTIN_OPTIONS,
    kinds: ["bug", "idea", "praise", "question", "other"],
    email_field: true,
    screenshots: true,
    consent_text: null,
    ai_triage: false,
    ai_triage_daily_cap: 2000,
    cluster_threshold: 0.82,
    survey_cooldown_days: 14,
    version: "v1",
  },
  source: "builtin",
  ...over,
});

const survey: Survey = {
  id: "srv_1",
  project_id: "prj_app",
  key: "nps-q4",
  name: "NPS Q4",
  description: null,
  type: "nps",
  questions: [
    { id: "nps", type: "nps", prompt: "How likely are you to recommend us?", required: true },
    { id: "why", type: "open_text", prompt: "Why?", required: false },
  ],
  archived: false,
  states: [
    {
      env_id: "env_production",
      survey_id: "srv_1",
      status: "draft",
      targeting: null,
      starts_at: null,
      ends_at: null,
      updated_at: "2026-11-21T10:00:00.000000Z",
    },
  ],
  inserted_at: "2026-11-21T10:00:00.000000Z",
  updated_at: "2026-11-21T10:00:00.000000Z",
};

const detail = () =>
  fb("fbk_1", {
    has_screenshot: true,
    screenshot_url: "https://ket.example.com/api/v1/objects/shot",
    tags: ["checkout"],
    ai_triaged_at: "2026-11-21T10:05:00.000000Z",
    ai: {
      category: "billing",
      sentiment_value: "negative",
      sentiment_score: 0,
      urgency: 4,
      summary: "Coupons ignored",
      language: "en",
    },
    crash_id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
  });

function api(ops: Record<string, (i: OpInput) => unknown> = {}, m = member()) {
  // feedback.update changes the row feedback.get returns, like the server
  let row = detail();
  return mockApi({
    requests: signedIn(m),
    ops: {
      "feedback.list": () => ({
        feedback: [fb("fbk_1"), fb("fbk_2", { email: null })],
        next: null,
      }),
      "feedback.get": () => row,
      "feedback.update": (i) => {
        const { env_id: _e, id: _i, ...patch } = i;
        row = { ...row, ...(patch as Partial<FeedbackItem>) };
        return row;
      },
      "feedback.bulk_update": (i) => ({ updated: (i.ids as string[]).length }),
      "feedback.triage": () => ({ queued: true, ai_triage: true }),
      "feedback_settings.get": (i) =>
        i.env_id ? settings({ env_id: String(i.env_id), scope: "env" }) : settings(),
      "feedback_settings.update": (i) => settings({ stored: i as FeedbackSettings["stored"] }),
      "members.list": () => ({
        members: [{ id: "mem_2", email: "grace@example.com", name: "Grace Hopper" }],
        next: null,
      }),
      "feedback_clusters.list": () => ({
        clusters: [
          {
            id: "fcl_1",
            env_id: "env_production",
            title: "Coupons ignored at checkout",
            summary: "Users report coupons do nothing.",
            size: 14,
            status: "open",
            title_edited: false,
            issue_id: null,
            merged_into_id: null,
            inserted_at: "2026-11-21T10:00:00.000000Z",
            updated_at: "2026-11-21T10:00:00.000000Z",
          },
        ],
        next: null,
      }),
      "feedback_clusters.update": (i) => ({ id: i.id, title: i.title }),
      "feedback_clusters.link_issue": (i) => ({ id: i.id, issue_id: i.issue_id }),
      "surveys.list": () => ({ surveys: [survey], next: null }),
      "surveys.get": () => survey,
      "surveys.create": (i) => ({ ...survey, id: "srv_2", key: i.key, name: i.name }),
      "surveys.update": (i) => ({ ...survey, ...(i as Partial<Survey>) }),
      "surveys.set_state": (i) => ({ ...survey.states?.[0], ...(i as object) }),
      "surveys.results": () => ({
        survey_id: "srv_1",
        responses: 4,
        questions: [
          {
            id: "nps",
            type: "nps",
            answered: 4,
            distribution: { "10": 2, "8": 1, "3": 1 },
            promoters: 2,
            passives: 1,
            detractors: 1,
            nps: 25,
          },
          { id: "why", type: "open_text", answered: 3 },
        ],
        sentiment: { average_score: 0.5, counts: { negative: 1, meh: 2 } },
      }),
      "flags.validate_expression": () => ({ valid: true, locality: "local", errors: [] }),
      ...ops,
    },
  });
}

const BASE = "/acme/app/production";
const callOf = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input as OpInput | undefined;

describe("feedback helpers", () => {
  it("validates sentiment options like the server", () => {
    expect(validateOptions(BUILTIN_OPTIONS)).toEqual([]);
    expect(validateOptions([BUILTIN_OPTIONS[0]])).toEqual([{ row: -1, error: "count" }]);
    expect(
      validateOptions([
        { value: "Bad", label: "", score: 0 },
        { value: "ok", label: "Ok", icon: "x".repeat(17), score: 0 },
        { value: "ok", label: "Ok", score: 1.5 },
      ]).map((p) => `${p.row}:${p.error}`),
    ).toEqual(["0:value", "0:label", "1:icon", "1:score_dup", "2:value_dup", "2:score"]);
    expect(validateOptions([{ value: "a", label: "A", score: Number.NaN }, OPTIONS[1]])).toEqual([
      { row: 0, error: "score" },
    ]);
  });

  it("picks the thumbs pair by score and orders distributions by the scale", () => {
    expect(thumbs([OPTIONS[1], BUILTIN_OPTIONS[1], OPTIONS[0]])?.map((o) => o.value)).toEqual([
      "bad",
      "good",
    ]);
    const rows = distributionRows(
      { id: "r", type: "rating", prompt: "p", scale: 3 },
      { id: "r", type: "rating", answered: 3, distribution: { "3": 2, "1": 1, "9": 1 } },
    );
    expect(rows).toEqual([
      ["1", 1],
      ["2", 0],
      ["3", 2],
      ["9", 1],
    ]);
    expect(
      distributionRows(
        {
          id: "c",
          type: "single_choice",
          prompt: "p",
          choices: [
            { value: "a", label: "Alpha" },
            { value: "b", label: "Beta" },
          ],
        },
        { id: "c", type: "single_choice", answered: 1, distribution: { b: 1 } },
      ),
    ).toEqual([
      ["Alpha", 0],
      ["Beta", 1],
    ]);
  });

  it("checks questions and drops fields a type does not take", () => {
    expect(questionsProblem([])).toEqual({ index: -1, problem: "count" });
    expect(questionsProblem([{ id: "q1", type: "nps", prompt: " " }])).toEqual({
      index: 0,
      problem: "prompt",
    });
    expect(
      questionsProblem([
        { id: "q1", type: "single_choice", prompt: "p", choices: [{ value: "a", label: "A" }] },
      ]),
    ).toEqual({ index: 0, problem: "choices" });
    expect(
      cleanQuestion({
        id: "q1",
        type: "open_text",
        prompt: " Why? ",
        scale: 7,
        choices: [{ value: "a", label: "A" }],
        sentiment_options: OPTIONS,
      }),
    ).toEqual({ id: "q1", type: "open_text", prompt: "Why?", required: false });
    // a stale override left on a type that takes none does not block Save
    const bad = [BUILTIN_OPTIONS[0]];
    expect(questionsProblem([{ id: "q1", type: "nps", prompt: "p", sentiment_options: bad }])).toBe(
      null,
    );
    expect(
      questionsProblem([{ id: "q1", type: "rating", prompt: "p", sentiment_options: bad }]),
    ).toEqual({ index: 0, problem: "sentiment" });
    expect(rowLabel("x".repeat(500))).toBe(`${"x".repeat(60)}…`);
    expect(rowLabel("short")).toBe("short");
    expect(keyFromName("NPS Q4 (2026)!")).toBe("nps-q4-2026");
    expect(keyFromName("42 things")).toBe("things");
  });

  it("parses inbox search and maps triaged to a boolean", () => {
    expect(
      parseFeedbackSearch({ status: "loud", triaged: "no", q: "  coupon ", kind: "" }),
    ).toEqual({ triaged: "no", q: "coupon" });
    expect(listInput("env_1", { triaged: "yes", status: "new" })).toEqual({
      env_id: "env_1",
      status: "new",
      triaged: true,
      limit: 50,
    });
  });
});

describe("feedback inbox (08 §2.5)", () => {
  it("lists feedback with links, sentiment and the nav entry", async () => {
    const { findByRole } = renderRoute(`${BASE}/feedback`, { api: api() });
    const table = await findByRole("table", { name: "Feedback inbox" });
    const link = await within(table).findByRole("link", { name: "Coupon broken fbk_1" });
    expect(link.getAttribute("href")).toBe(`${BASE}/feedback/fbk_1`);
    expect(within(table).getAllByText("Negative")).toHaveLength(2);
    const nav = await findByRole("navigation", { name: "Main" });
    expect(within(nav).getByRole("link", { name: "Inbox" }).getAttribute("href")).toBe(
      `${BASE}/feedback`,
    );
  });

  it("sends the status tab and filters from the URL", async () => {
    const a = api();
    const { findByRole, user, router } = renderRoute(`${BASE}/feedback?status=new&triaged=no`, {
      api: a,
    });
    await findByRole("table", { name: "Feedback inbox" });
    expect(callOf(a, "feedback.list")).toMatchObject({
      env_id: "env_production",
      status: "new",
      triaged: false,
      limit: 50,
    });
    await user.type(await findByRole("searchbox", { name: "Search" }), "coupon{Enter}");
    await waitFor(() =>
      expect(router.state.location.search).toEqual({ status: "new", triaged: "no", q: "coupon" }),
    );
    await user.click(await findByRole("link", { name: "Spam" }));
    await waitFor(() => expect(router.state.location.search).toMatchObject({ status: "spam" }));
  });

  it("bulk-triages the selected rows", async () => {
    const a = api();
    const { findByRole, findByText, user } = renderRoute(`${BASE}/feedback`, { api: a });
    await user.click(await findByRole("checkbox", { name: "Select all shown" }));
    expect(await findByText("2 selected")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Assign to me" }));
    await waitFor(() =>
      expect(callOf(a, "feedback.bulk_update")).toEqual({
        env_id: "env_production",
        ids: ["fbk_1", "fbk_2"],
        assignee_member_id: "mem_1",
      }),
    );
  });

  it("drops the selection when the search changes", async () => {
    const a = api();
    const { findByRole, findByText, queryByText, user } = renderRoute(`${BASE}/feedback`, {
      api: a,
    });
    await user.click(await findByRole("checkbox", { name: "Select all shown" }));
    expect(await findByText("2 selected")).toBeTruthy();
    await user.click(await findByRole("link", { name: "Spam" }));
    await waitFor(() => expect(queryByText("2 selected")).toBeNull());
  });

  it("queues AI triage", async () => {
    const a = api();
    const { findByRole, user } = renderRoute(`${BASE}/feedback`, { api: a });
    await user.click(await findByRole("button", { name: "Run AI triage" }));
    await waitFor(() => expect(callOf(a, "feedback.triage")).toEqual({ env_id: "env_production" }));
  });

  it("shows a removable cluster filter and an empty state", async () => {
    const a = api({ "feedback.list": () => ({ feedback: [], next: null }) });
    const { findByText, findByRole, user, router } = renderRoute(
      `${BASE}/feedback?cluster_id=fcl_1`,
      { api: a },
    );
    expect(await findByText("No feedback")).toBeTruthy();
    expect(callOf(a, "feedback.list")).toMatchObject({ cluster_id: "fcl_1" });
    await user.click(await findByRole("button", { name: "Remove filter Cluster" }));
    await waitFor(() => expect(router.state.location.search).toEqual({}));
  });

  it("is closed without feedback:read and read-only without feedback:write", async () => {
    const closed = renderRoute(`${BASE}/feedback`, { api: api({}, member(["crashes:read"])) });
    expect(await closed.findByText("No access")).toBeTruthy();
    closed.unmount();
    const ro = renderRoute(`${BASE}/feedback`, { api: api({}, member(["feedback:read"])) });
    await ro.findByRole("table", { name: "Feedback inbox" });
    expect(ro.queryByRole("checkbox", { name: "Select all shown" })).toBeNull();
    expect(ro.queryByRole("button", { name: "Run AI triage" })).toBeNull();
  });
});

describe("feedback detail", () => {
  it("shows the message, screenshot, AI triage and links", async () => {
    const { findByRole, getByRole, getByText } = renderRoute(`${BASE}/feedback/fbk_1`, {
      api: api(),
    });
    expect(await findByRole("heading", { name: "Feedback: bug" })).toBeTruthy();
    expect(getByText("Coupon broken fbk_1")).toBeTruthy();
    expect(getByRole("img", { name: "The screenshot the user attached" }).getAttribute("src")).toBe(
      "https://ket.example.com/api/v1/objects/shot",
    );
    expect(getByText("Coupons ignored")).toBeTruthy();
    expect(getByText("4/5")).toBeTruthy();
    expect(
      getByRole("link", { name: "0193f1c2-5a2b-7c3d-8e4f-123456789abc" }).getAttribute("href"),
    ).toBe(`${BASE}/crashes/0193f1c2-5a2b-7c3d-8e4f-123456789abc`);
    expect(getByRole("link", { name: "u_123" }).getAttribute("href")).toBe(`${BASE}/users/usr_1`);
  });

  it("triages through feedback.update", async () => {
    const a = api();
    const { findByRole, user } = renderRoute(`${BASE}/feedback/fbk_1`, { api: a });
    const panel = await findByRole("complementary", { name: "Triage" });
    await user.click(within(panel).getByRole("button", { name: "Assign to me" }));
    await waitFor(() =>
      expect(callOf(a, "feedback.update")).toEqual({
        env_id: "env_production",
        id: "fbk_1",
        assignee_member_id: "mem_1",
      }),
    );
    await user.type(within(panel).getByRole("textbox", { name: "Tags" }), "urgent");
    await user.click(within(panel).getByRole("button", { name: "Add" }));
    await waitFor(() =>
      expect(callOf(a, "feedback.update")).toMatchObject({ tags: ["checkout", "urgent"] }),
    );
    await user.click(within(panel).getByRole("button", { name: "Remove tag checkout" }));
    await waitFor(() => expect(callOf(a, "feedback.update")).toMatchObject({ tags: ["urgent"] }));
    await user.type(within(panel).getByRole("textbox", { name: "Category" }), "billing{Enter}");
    await waitFor(() =>
      expect(callOf(a, "feedback.update")).toMatchObject({ category: "billing" }),
    );
  });

  it("is read-only without feedback:write and hides PII without pii:read", async () => {
    const a = api(
      { "feedback.get": () => fb("fbk_1", { email: null, app_user_id: null }) },
      member(["feedback:read"]),
    );
    const { findByRole, queryByRole, getAllByText } = renderRoute(`${BASE}/feedback/fbk_1`, {
      api: a,
    });
    await findByRole("heading", { name: "Feedback: bug" });
    expect(queryByRole("textbox", { name: "Tags" })).toBeNull();
    expect(getAllByText("hidden").length).toBeGreaterThan(0);
  });

  it("does not call absent PII hidden for a member with pii:read", async () => {
    const a = api({ "feedback.get": () => fb("fbk_1", { email: null, app_user_id: null }) });
    const { findByRole, queryAllByText } = renderRoute(`${BASE}/feedback/fbk_1`, { api: a });
    await findByRole("heading", { name: "Feedback: bug" });
    expect(queryAllByText("hidden")).toEqual([]);
  });
  it("links the page URL only when it is http(s)", async () => {
    const a = api({ "feedback.get": () => fb("fbk_1", { url: "javascript:alert(1)" }) });
    const { findByRole, getByText, queryByRole } = renderRoute(`${BASE}/feedback/fbk_1`, {
      api: a,
    });
    await findByRole("heading", { name: "Feedback: bug" });
    expect(getByText("javascript:alert(1)").closest("a")).toBeNull();
    expect(queryByRole("link", { name: /javascript:/ })).toBeNull();
  });
});

describe("feedback clusters", () => {
  it("lists clusters, renames one and links an issue", async () => {
    const a = api();
    const { findByRole, user } = renderRoute(`${BASE}/feedback/clusters`, { api: a });
    const table = await findByRole("table", { name: "Clusters" });
    expect(callOf(a, "feedback_clusters.list")).toMatchObject({ status: "open" });
    expect(
      (
        await within(table).findByRole("link", { name: "Coupons ignored at checkout" })
      ).getAttribute("href"),
    ).toBe(`${BASE}/feedback?cluster_id=fcl_1`);
    await user.click(
      within(table).getByRole("button", { name: "Edit Coupons ignored at checkout" }),
    );
    const dialog = await findByRole("dialog");
    const title = within(dialog).getByRole("textbox", { name: "Title" });
    await user.clear(title);
    await user.type(title, "Coupons ignored");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(callOf(a, "feedback_clusters.update")).toEqual({
        env_id: "env_production",
        id: "fcl_1",
        title: "Coupons ignored",
      }),
    );
    await user.click(
      within(table).getByRole("button", { name: "Link Coupons ignored at checkout to an issue" }),
    );
    const d2 = await findByRole("dialog", {
      name: "Link Coupons ignored at checkout to an issue",
    });
    await user.type(within(d2).getByRole("textbox", { name: "Issue id" }), "iss_9");
    await user.click(within(d2).getByRole("button", { name: "Link" }));
    await waitFor(() =>
      expect(callOf(a, "feedback_clusters.link_issue")).toEqual({
        env_id: "env_production",
        id: "fcl_1",
        issue_id: "iss_9",
      }),
    );
  });
});

describe("surveys", () => {
  it("lists surveys and creates one from a template", async () => {
    const a = api();
    const { findByRole, user, router } = renderRoute(`${BASE}/surveys`, { api: a });
    const table = await findByRole("table", { name: "Surveys" });
    expect((await within(table).findByRole("link", { name: "NPS Q4" })).getAttribute("href")).toBe(
      `${BASE}/surveys/srv_1`,
    );
    await user.click(await findByRole("button", { name: "New survey" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Name" }), "Checkout CSAT");
    // the key is derived from the name and shown under it; its input stays behind the "Key" chip
    expect(within(dialog).getByText("checkout-csat")).toBeTruthy();
    expect(within(dialog).queryByRole("textbox", { name: "Key" })).toBeNull();
    await user.click(within(dialog).getByRole("button", { name: "Add Key" }));
    expect((within(dialog).getByRole("textbox", { name: "Key" }) as HTMLInputElement).value).toBe(
      "checkout-csat",
    );
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(callOf(a, "surveys.create")).toBeTruthy());
    const input = callOf(a, "surveys.create") as { key: string; questions: { type: string }[] };
    expect(input.key).toBe("checkout-csat");
    expect(input.questions.map((q) => q.type)).toEqual(["nps", "open_text"]);
    await waitFor(() => expect(router.state.location.pathname).toBe(`${BASE}/surveys/srv_2`));
  });

  it("shows NPS results and removed sentiment values", async () => {
    const { findByText, getAllByText, getByRole } = renderRoute(`${BASE}/surveys/srv_1`, {
      api: api(),
    });
    expect(await findByText("Promoters (9-10)")).toBeTruthy();
    // the NPS shows in the KPI strip and in its question's section
    expect(getAllByText("25").length).toBeGreaterThan(0);
    expect(getByRole("link", { name: "View responses" }).getAttribute("href")).toBe(
      `${BASE}/feedback?survey_id=srv_1`,
    );
    const counts = getByRole("table", { name: "Responses per sentiment option" });
    expect(within(counts).getByText("Negative")).toBeTruthy();
    expect(within(counts).getByText("meh (removed)")).toBeTruthy();
  });

  it("builds questions with a per-question sentiment override", async () => {
    const a = api();
    const { findByRole, getByRole, user } = renderRoute(`${BASE}/surveys/srv_1?tab=questions`, {
      api: a,
    });
    await findByRole("form", { name: "Survey builder" });
    await user.click(getByRole("combobox", { name: "Type of the new question" }));
    await user.click(await findByRole("option", { name: "CSAT (1-5)" }));
    await user.click(getByRole("button", { name: "Add question" }));
    const q3 = getByRole("region", { name: "Question 3" });
    await user.type(within(q3).getByRole("textbox", { name: "Prompt" }), "Happy?");
    await user.click(
      within(q3).getByRole("button", { name: "Add Own sentiment options for this question" }),
    );
    const label = within(q3).getByRole("textbox", { name: "Label of option 1" });
    await user.clear(label);
    await user.type(label, "Unhappy");
    await user.click(getByRole("button", { name: "Save survey" }));
    await waitFor(() => expect(callOf(a, "surveys.update")).toBeTruthy());
    const sent = callOf(a, "surveys.update") as { questions: Record<string, unknown>[] };
    expect(sent.questions[2]).toEqual({
      id: "q3",
      type: "csat",
      prompt: "Happy?",
      required: true,
      sentiment_options: [
        { value: "negative", label: "Unhappy", icon: "thumbs-down", score: 0 },
        { value: "neutral", label: "Neutral", score: 0.5 },
        { value: "positive", label: "Positive", icon: "thumbs-up", score: 1 },
      ],
    });
  });

  it("blocks saving an invalid question", async () => {
    const a = api();
    const { findByRole, getByRole, findByText, user } = renderRoute(
      `${BASE}/surveys/srv_1?tab=questions`,
      { api: a },
    );
    await findByRole("form", { name: "Survey builder" });
    await user.click(getByRole("button", { name: "Add question" }));
    await user.click(getByRole("button", { name: "Save survey" }));
    expect(await findByText("Write a prompt.")).toBeTruthy();
    expect(a.calls.some((c) => c.name === "surveys.update")).toBe(false);
  });

  it("targets the survey in this env and confirms going live in production", async () => {
    const a = api();
    const { findByRole, getByRole, user } = renderRoute(`${BASE}/surveys/srv_1?tab=targeting`, {
      api: a,
    });
    await findByRole("form", { name: "Targeting" });
    await user.click(getByRole("combobox", { name: "Status" }));
    await user.click(await findByRole("option", { name: "Active" }));
    await user.type(
      getByRole("textbox", { name: "Show to users where" }),
      'user.props.plan == "pro"',
    );
    const pct = getByRole("spinbutton", { name: "Percentage of users" });
    await user.clear(pct);
    await user.type(pct, "20");
    await waitFor(() =>
      expect((getByRole("button", { name: "Save targeting" }) as HTMLButtonElement).disabled).toBe(
        false,
      ),
    );
    await user.click(getByRole("button", { name: "Save targeting" }));
    await user.click(await findByRole("button", { name: "Activate" }));
    await waitFor(() =>
      expect(callOf(a, "surveys.set_state")).toEqual({
        env_id: "env_production",
        survey_id: "srv_1",
        status: "active",
        targeting: { when: 'user.props.plan == "pro"', percentage: 20 },
        starts_at: null,
        ends_at: null,
      }),
    );
  });
});

describe("feedback settings (06 §3.6)", () => {
  it("edits the project default options and validates them", async () => {
    const a = api();
    const { findByRole, getByRole, findByText, user } = renderRoute(`${BASE}/settings/feedback`, {
      api: a,
    });
    const editor = await findByRole("group", { name: "Project sentiment options" });
    const value = within(editor).getByRole("textbox", { name: "Value of option 2" });
    await user.clear(value);
    await user.type(value, "Meh");
    expect(await findByText(/starts with a lowercase letter/)).toBeTruthy();
    const save = getByRole("button", { name: "Save project options" }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    await user.clear(value);
    await user.type(value, "meh");
    await user.click(within(editor).getByRole("button", { name: "Move option 2 up" }));
    await user.click(save);
    await waitFor(() =>
      expect(callOf(a, "feedback_settings.update")).toEqual({
        project_id: "prj_app",
        sentiment_options: [
          { value: "meh", label: "Neutral", score: 0.5 },
          { value: "negative", label: "Negative", icon: "thumbs-down", score: 0 },
          { value: "positive", label: "Positive", icon: "thumbs-up", score: 1 },
        ],
      }),
    );
  });

  it("overrides the list for the env and clears the override", async () => {
    const a = api({
      "feedback_settings.get": (i) =>
        i.env_id
          ? settings({
              env_id: "env_production",
              scope: "env",
              stored: { sentiment_options: OPTIONS },
              effective: { ...settings().effective, sentiment_options: OPTIONS },
              source: "env",
            })
          : settings(),
    });
    const { findByText, findByRole, findAllByRole, getByRole, user } = renderRoute(
      `${BASE}/settings/feedback`,
      { api: a },
    );
    expect(await findByText("this environment's override")).toBeTruthy();
    const editor = await findByRole("group", { name: "Environment sentiment options" });
    await user.click(within(editor).getByRole("button", { name: "Add option" }));
    await user.type(within(editor).getByRole("textbox", { name: "Label of option 3" }), "Okay");
    await user.click(getByRole("button", { name: "Save override" }));
    await waitFor(() =>
      expect(callOf(a, "feedback_settings.update")).toMatchObject({
        project_id: "prj_app",
        env_id: "env_production",
        sentiment_options: [
          OPTIONS[0],
          OPTIONS[1],
          { value: "option_3", label: "Okay", score: 0.5 },
        ],
      }),
    );
    await user.click(getByRole("switch", { name: "Override this list for Production" }));
    await user.click(getByRole("button", { name: "Use the project default" }));
    const confirm = await findAllByRole("button", { name: "Use the project default" });
    await user.click(confirm[confirm.length - 1]);
    await waitFor(() =>
      expect(callOf(a, "feedback_settings.update")).toEqual({
        project_id: "prj_app",
        env_id: "env_production",
        sentiment_options: null,
      }),
    );
  });

  it("turns AI triage on for the env and shows the widget snippet", async () => {
    const a = api();
    const { findByRole, getAllByRole, findByLabelText, user } = renderRoute(
      `${BASE}/settings/feedback`,
      { api: a },
    );
    await user.click(await findByRole("switch", { name: "Triage feedback with AI" }));
    const saves = getAllByRole("button", { name: "Save" });
    await user.click(saves[saves.length - 1]);
    await waitFor(() =>
      expect(callOf(a, "feedback_settings.update")).toEqual({
        project_id: "prj_app",
        env_id: "env_production",
        ai_triage: true,
      }),
    );
    expect((await findByLabelText("@ket/js")).textContent).toContain("ket.feedback.open()");
  });
});

describe("feedback on other pages", () => {
  it("lists a crash's feedback on the crash page", async () => {
    const a = mockApi({
      requests: signedIn(member()),
      ops: {
        "crashes.get": () => ({
          id: "c1",
          ts: "2026-11-20T10:00:00.123Z",
          received_at: "2026-11-20T10:00:01.000Z",
          release: "web@1",
          platform: "javascript",
          level: "error",
          handled: true,
          exception_type: "TypeError",
          message: "boom",
          os: "",
          os_version: "",
          device_model: "",
          app_version: "",
          distinct_id: null,
          user_id: "",
          session_id: "",
          identity_verified: false,
          payload: {},
        }),
        "feedback.list": () => ({ feedback: [fb("fbk_9")], next: null }),
      },
    });
    const { findByRole } = renderRoute(`${BASE}/crashes/c1`, { api: a });
    const table = await findByRole("table", { name: "Feedback on this crash" });
    expect(await within(table).findByRole("link", { name: "Coupon broken fbk_9" })).toBeTruthy();
    expect(callOf(a as ReturnType<typeof api>, "feedback.list")).toMatchObject({ crash_id: "c1" });
  });
});
