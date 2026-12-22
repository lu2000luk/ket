import { fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpInput } from "@/lib/api";
import {
  BUILTIN_OPTIONS,
  cleanQuestion,
  distributionRows,
  type FeedbackItem,
  type FeedbackSettings,
  fitLogic,
  idFromPrompt,
  keyFromName,
  type Question,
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
      "surveys.submit_test": (i) => ({
        feedback_id: "fbk_t",
        survey_id: "srv_1",
        answers: i.answers,
      }),
      "surveys.results": () => ({
        survey_id: "srv_1",
        responses: 4,
        test_responses: 2,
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

  it("labels Other and None, derives ids and checks logic targets", () => {
    expect(
      distributionRows(
        {
          id: "c",
          type: "multi_choice",
          prompt: "p",
          choices: [{ value: "a", label: "Alpha" }],
          other: true,
          none: true,
        },
        { id: "c", type: "multi_choice", answered: 2, distribution: { other: 1, none: 1 } },
      ),
    ).toEqual([
      ["Alpha", 0],
      ["Other", 1],
      ["None of these", 1],
    ]);
    expect(idFromPrompt("How likely are you to recommend us?", new Set(), "q1")).toBe(
      "how_likely_are_you_to_recomm",
    );
    expect(idFromPrompt("Why?", new Set(["why"]), "q1")).toBe("why_2");
    expect(idFromPrompt("¿?", new Set(), "q3")).toBe("q3");
    const nps = { id: "nps", type: "nps" as const, prompt: "p" };
    const why = { id: "why", type: "open_text" as const, prompt: "w" };
    // a rule must go forward, compare a value on the scale and fit the type
    expect(questionsProblem([{ ...nps, logic: [{ if: "lte", value: 6, goto: "why" }] }, why])).toBe(
      null,
    );
    expect(
      questionsProblem([why, { ...nps, logic: [{ if: "lte", value: 6, goto: "why" }] }]),
    ).toEqual({ index: 1, problem: "logic" });
    expect(questionsProblem([{ ...nps, logic: [{ if: "lte", value: 11, goto: "end" }] }])).toEqual({
      index: 0,
      problem: "logic",
    });
    expect(questionsProblem([{ ...why, logic: [{ if: "is", value: "x", goto: "end" }] }])).toEqual({
      index: 0,
      problem: "logic",
    });
    // fitLogic drops what a move, delete or option change broke and keeps the rest (and the same objects)
    const ok: Question[] = [{ ...nps, logic: [{ if: "lte", value: 6, goto: "why" }] }, why];
    expect(fitLogic(ok)).toBe(ok);
    expect(fitLogic([why, ok[0]] as Question[])[1].logic).toBeUndefined();
    expect(
      fitLogic([
        {
          ...nps,
          logic: [
            { if: "lte" as const, value: 11, goto: "end" },
            { if: "answered" as const, goto: "end" },
          ],
        },
      ])[0].logic,
    ).toEqual([{ if: "answered", goto: "end" }]);
    expect(
      cleanQuestion({
        id: "r",
        type: "rating",
        prompt: "p",
        display: "stars",
        other: true,
        logic: [{ if: "answered", value: 3, goto: "end" }],
      }),
    ).toEqual({
      id: "r",
      type: "rating",
      prompt: "p",
      required: false,
      scale: 5,
      display: "stars",
      logic: [{ if: "answered", goto: "end" }],
    });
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
    expect(
      listInput("env_1", parseFeedbackSearch({ survey_id: "srv_1", include_test: "yes" })),
    ).toEqual({
      env_id: "env_1",
      survey_id: "srv_1",
      include_test: true,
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

  it("applies the AI wand's triage proposal through feedback.update", async () => {
    const a = api({
      "feedback.suggest_triage": () => ({
        status: "triaged",
        assignee_member_id: "mem_2",
        priority: 2,
        sentiment: "negative",
        category: "billing",
        tags: ["coupons"],
        reason: "Coupons fail at checkout.",
        cost_micros: 10,
      }),
    });
    const { findByRole, user } = renderRoute(`${BASE}/feedback/fbk_1`, { api: a });
    const panel = await findByRole("complementary", { name: "Triage" });
    await user.click(within(panel).getByRole("button", { name: "Suggest triage with AI" }));
    await user.type(await findByRole("textbox", { name: "Instruction" }), "billing goes to Grace");
    await user.click(await findByRole("button", { name: "Generate" }));
    const proposal = await within(panel).findByRole("region", { name: "Suggested triage" });
    expect(callOf(a, "feedback.suggest_triage")).toEqual({
      env_id: "env_production",
      id: "fbk_1",
      instruction: "billing goes to Grace",
    });
    expect(within(proposal).getByText("Coupons fail at checkout.")).toBeTruthy();
    expect(within(proposal).getByText("Grace Hopper")).toBeTruthy();
    // the sentiment is unchanged, so it is neither shown nor sent
    expect(within(proposal).queryByText("Sentiment")).toBeNull();
    await user.click(within(proposal).getByRole("button", { name: "Apply" }));
    await waitFor(() =>
      expect(callOf(a, "feedback.update")).toEqual({
        env_id: "env_production",
        id: "fbk_1",
        status: "triaged",
        assignee_member_id: "mem_2",
        priority: 2,
        category: "billing",
        tags: ["coupons"],
      }),
    );
    expect(within(panel).queryByRole("region", { name: "Suggested triage" })).toBeNull();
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
    const menu = /^More actions Coupons ignored at checkout/;
    await user.click(within(table).getByRole("button", { name: menu }));
    await user.click(await findByRole("menuitem", { name: "Edit" }));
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
    await user.click(within(table).getByRole("button", { name: menu }));
    await user.click(await findByRole("menuitem", { name: "Link issue" }));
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
    await user.click(getByRole("button", { name: "Add question" }));
    await user.click(await findByRole("menuitem", { name: "CSAT (1-5)" }));
    const q3 = getByRole("listitem", { name: "Question 3" });
    // the new question opens with its prompt focused
    await waitFor(() =>
      expect(document.activeElement).toBe(within(q3).getByRole("textbox", { name: "Prompt" })),
    );
    await user.type(within(q3).getByRole("textbox", { name: "Prompt" }), "Happy?");
    // its id follows the prompt
    expect(
      within(q3).getByRole("button", { name: "Edit the id of question 3: happy" }),
    ).toBeTruthy();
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
      id: "happy",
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
    await user.click(await findByRole("menuitem", { name: "Open text" }));
    await user.click(getByRole("button", { name: "Save survey" }));
    expect(await findByText("Write a prompt.")).toBeTruthy();
    expect(a.calls.some((c) => c.name === "surveys.update")).toBe(false);
  });

  it("edits choices with Other and None, logic and order, and discards", async () => {
    const a = api();
    const { findByRole, getByRole, queryByRole, user } = renderRoute(
      `${BASE}/surveys/srv_1?tab=questions`,
      { api: a },
    );
    await findByRole("form", { name: "Survey builder" });
    // no save bar until something changed
    expect(queryByRole("button", { name: "Save survey" })).toBeNull();
    await user.click(getByRole("button", { name: "Add question" }));
    await user.click(await findByRole("menuitem", { name: "Multiple choice" }));
    const q3 = getByRole("listitem", { name: "Question 3" });
    await user.type(within(q3).getByRole("textbox", { name: "Prompt" }), "Where?");
    await user.type(within(q3).getByRole("textbox", { name: "Label of choice 1" }), "Web app");
    await user.type(within(q3).getByRole("textbox", { name: "Label of choice 2" }), "iOS");
    // values follow the labels while new
    expect(
      within(q3).getByRole("button", { name: "Value of option 1: web_app. Edit" }),
    ).toBeTruthy();
    await user.click(
      within(q3).getByRole("switch", { name: "Question 3 offers Other with a text field" }),
    );
    await user.click(within(q3).getByRole("switch", { name: "Question 3 offers None of these" }));
    // the first question gets a rule: low scores skip to the end
    await user.click(
      within(getByRole("listitem", { name: "Question 1" })).getByRole("button", {
        name: /How likely/,
      }),
    );
    const q1 = getByRole("listitem", { name: "Question 1" });
    await user.click(within(q1).getByRole("button", { name: "Add Logic" }));
    await user.click(within(q1).getByRole("combobox", { name: "Where rule 1 goes" }));
    await user.click(await findByRole("option", { name: "End of survey" }));
    // move question 3 above question 2 with the keyboard
    const handle = getByRole("button", { name: "Move question 3" });
    handle.focus();
    fireEvent.keyDown(handle, { key: "ArrowUp" });
    await user.click(getByRole("button", { name: "Save survey" }));
    await waitFor(() => expect(callOf(a, "surveys.update")).toBeTruthy());
    const sent = callOf(a, "surveys.update") as { questions: Record<string, unknown>[] };
    expect(sent.questions.map((q) => q.id)).toEqual(["nps", "where", "why"]);
    expect(sent.questions[0].logic).toEqual([{ if: "lte", value: 5, goto: "end" }]);
    expect(sent.questions[1]).toEqual({
      id: "where",
      type: "multi_choice",
      prompt: "Where?",
      required: true,
      choices: [
        { value: "web_app", label: "Web app" },
        { value: "ios", label: "iOS" },
      ],
      other: true,
      none: true,
    });
  });

  it("discards unsaved edits", async () => {
    const { findByRole, getByRole, queryByRole, user } = renderRoute(
      `${BASE}/surveys/srv_1?tab=questions`,
      { api: api() },
    );
    await findByRole("form", { name: "Survey builder" });
    const prompt = getByRole("textbox", { name: "Prompt" });
    await user.type(prompt, " today");
    await user.click(getByRole("button", { name: "Discard" }));
    expect((getByRole("textbox", { name: "Prompt" }) as HTMLInputElement).value).toBe(
      "How likely are you to recommend us?",
    );
    expect(queryByRole("button", { name: "Save survey" })).toBeNull();
  });

  it("takes a test survey with the real renderer and shows test responses on request", async () => {
    const a = api();
    const { findByRole, getByRole, user } = renderRoute(`${BASE}/surveys/srv_1`, { api: a });
    // results leave test responses out until asked
    const toggle = await findByRole("switch", { name: "Test responses (2)" });
    expect(callOf(a, "surveys.results")).toEqual({ env_id: "env_production", survey_id: "srv_1" });
    await user.click(toggle);
    await waitFor(() =>
      expect(callOf(a, "surveys.results")).toEqual({
        env_id: "env_production",
        survey_id: "srv_1",
        include_test: true,
      }),
    );
    await user.click(getByRole("button", { name: "Take test survey" }));
    const dialog = await findByRole("dialog");
    const host = await waitFor(() => {
      const h = dialog.querySelector("[data-ket-survey]");
      if (!h?.shadowRoot) throw new Error("not rendered yet");
      return h.shadowRoot;
    });
    expect(host.querySelector("h2")?.textContent).toBe("How likely are you to recommend us? *");
    const nine = host.querySelector('input[value="9"]') as HTMLInputElement;
    nine.checked = true;
    nine.dispatchEvent(new Event("change"));
    (host.querySelector("form") as HTMLFormElement).requestSubmit();
    await waitFor(() => expect(host.querySelector("textarea")).toBeTruthy());
    const ta = host.querySelector("textarea") as HTMLTextAreaElement;
    ta.value = "Fast";
    ta.dispatchEvent(new Event("input"));
    (host.querySelector("form") as HTMLFormElement).requestSubmit();
    await waitFor(() =>
      expect(callOf(a, "surveys.submit_test")).toEqual({
        env_id: "env_production",
        survey_id: "srv_1",
        answers: { nps: 9, why: "Fast" },
      }),
    );
    expect(await within(dialog).findByRole("button", { name: "Take again" })).toBeTruthy();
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

describe("feedback settings (06 §3.4)", () => {
  it("turns AI triage on for the env and links the widget studio", async () => {
    const a = api();
    const { findByRole, getAllByRole, getByRole, user } = renderRoute(`${BASE}/settings/feedback`, {
      api: a,
    });
    await user.click(await findByRole("switch", { name: "Triage feedback with AI" }));
    const saves = getAllByRole("button", { name: "Save" });
    await user.click(saves[0]);
    await waitFor(() =>
      expect(callOf(a, "feedback_settings.update")).toEqual({
        project_id: "prj_app",
        env_id: "env_production",
        ai_triage: true,
      }),
    );
    expect(getByRole("link", { name: "Edit the widget" }).getAttribute("href")).toBe(
      `${BASE}/settings/widgets`,
    );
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
