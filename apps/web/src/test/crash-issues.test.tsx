// The crash dashboard pages (#103) against the mocked API: issues list and detail, the occurrence view's context,
// symbolication and downloads, releases, debug artifacts, alert rules and the crash settings additions.
import { waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  cleanRule,
  conditionSummary,
  emptyRule,
  windowLabel,
} from "@/components/crashes/alert-rule-editor";
import { parseRules } from "@/components/crashes/crash-settings";
import type { OpInput } from "@/lib/api";
import { formatRate, type Issue, type Occurrence } from "@/lib/crashes";
import { inFlight } from "@/routes/$org.$project.$env.debug-artifacts";
import { denseHourly } from "@/routes/$org.$project.$env.issues.$issueId.index";
import { parseIssueSearch } from "@/routes/$org.$project.$env.issues.index";
import { dayRange } from "@/routes/$org.$project.$env.releases.index";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = [
  "issues:read",
  "issues:write",
  "issues:admin",
  "crashes:read",
  "crashes:admin",
  "releases:read",
  "releases:write",
  "artifacts:read",
  "artifacts:write",
  "alerts:read",
  "alerts:write",
  "pii:read",
];

function member(perms = PERMS, orgPerms = ["instance:read", "members:read"]) {
  const o = org("acme", [project("app", [env("production", "production")], perms)]);
  return me({ orgs: [{ ...o, permissions: orgPerms }] });
}

const issue = (n: number, extra: Partial<Issue> = {}): Issue => ({
  id: `iss_${n}`,
  short_id: `APP-${n}`,
  env_id: "env_production",
  title: `TypeError: boom ${n}`,
  culprit: `f${n} (src/a.ts)`,
  platform: "javascript",
  level: "error",
  status: "unresolved",
  substatus: "new",
  resolution: null,
  ignore_condition: null,
  priority: 3,
  priority_auto: 3,
  priority_override: null,
  assignee_id: null,
  first_seen_at: "2026-11-20T10:00:00Z",
  last_seen_at: "2026-11-21T10:00:00Z",
  times_seen: 10 * n,
  first_release: "web@1.4.2",
  last_release: "web@1.4.3",
  resolved_at: null,
  regressed_at: null,
  merged_into_id: null,
  links: [],
  fingerprint: "4f9a1c2b3d4e5f60718293a4b5c6d7e8",
  grouping_version: 1,
  overflow: false,
  ...extra,
});

const occ: Occurrence = {
  id: "c1",
  ts: "2026-11-21T10:00:00.000Z",
  received_at: "2026-11-21T10:00:01.000Z",
  release: "web@1.4.3",
  platform: "javascript",
  level: "error",
  handled: false,
  exception_type: "TypeError",
  message: "boom 1",
  os: "Windows",
  os_version: "11",
  device_model: "",
  app_version: "1.4.3",
  distinct_id: "user-42",
  user_id: "u1",
  session_id: "s1",
  identity_verified: false,
  issue_id: "iss_1",
};

const minified = { abs_path: "https://app.example.com/app.js", lineno: 1, colno: 56, in_app: true };
const crash = {
  ...occ,
  payload: {
    event_id: "c1",
    exception: [{ type: "TypeError", value: "boom 1", stacktrace: { frames: [minified] } }],
    attachments: [
      {
        id: "att_1",
        name: "log.txt",
        content_type: "text/plain",
        attachment_type: "event.attachment",
        size: 10,
        stored: true,
      },
    ],
  },
};

const rule = {
  id: "alr_1",
  env_id: "env_production",
  name: "Server crashes",
  match: "any",
  conditions: [{ type: "new_issue" }, { type: "frequency", count: 10, window_s: 3600 }],
  filters: [{ type: "client", in: ["server"] }],
  actions: [{ type: "discord", url_secret: "hook" }],
  action_interval_s: 1800,
  digest: null,
  digest_sent_at: null,
  enabled: true,
  created_by: null,
  inserted_at: "2026-11-21T10:00:00Z",
  updated_at: "2026-11-21T10:00:00Z",
};

function api(ops: Record<string, (i: OpInput) => unknown> = {}, m = member()) {
  return mockApi({
    requests: signedIn(m),
    ops: {
      "issues.list": () => ({ issues: [issue(1), issue(2, { assignee_id: "mem_1" })], next: null }),
      "issues.trends": (i) => ({
        period: i.period,
        buckets: ["2026-11-21T09:00:00Z", "2026-11-21T10:00:00Z"],
        issues: (i.ids as string[]).map((id) => ({ id, counts: [1, 4] })),
      }),
      "issues.get": () => ({
        ...issue(1),
        merged_ids: [],
        stats: {
          occurrences: 42,
          users: 17,
          occurrences_24h: 5,
          users_24h: 3,
          latest_id: "c1",
          hourly: [{ hour: "2026-11-21T09:00:00Z", occurrences: 5 }],
        },
      }),
      "issues.update": (i) => ({ ...issue(1), ...i }),
      "issues.bulk_update": () => ({ updated: 2 }),
      "issues.merge": () => issue(2),
      "issues.tags": () => ({
        days: 30,
        total: 4,
        tags: [
          {
            key: "browser",
            values: [
              { value: "Chrome", count: 3 },
              { value: "Firefox", count: 1 },
            ],
          },
        ],
      }),
      "issues.activities": () => ({
        activities: [
          {
            id: "a1",
            issue_id: "iss_1",
            kind: "comment",
            actor_kind: "member",
            actor_id: "mem_1",
            data: { text: "Looking into it" },
            inserted_at: "2026-11-21T10:00:00Z",
          },
        ],
        next: null,
      }),
      "issues.comment": () => ({}),
      "crashes.get": () => crash,
      "crashes.list": () => ({ occurrences: [occ], next: null }),
      "crashes.context": () => ({
        id: "c1",
        ts: occ.ts,
        breadcrumbs: [],
        events_before: [{ uuid: "e1", event: "checkout_started", ts: occ.ts, pathname: "/cart" }],
        flags: [
          {
            key: "new-checkout",
            variant: "on",
            source: "sdk+exposure",
            exposed_variant: "on",
            exposed_at: occ.ts,
            flag_id: "flg_1",
            name: "New checkout",
            version: 3,
            current_version: 4,
          },
        ],
        ai: { conversation_id: null, message_id: null, preceding_request: null },
      }),
      "crashes.symbolicate": () => ({
        status: "ok",
        event: {
          ...crash.payload,
          exception: [
            {
              type: "TypeError",
              value: "boom 1",
              stacktrace: {
                frames: [
                  {
                    function: "applyCoupon",
                    filename: "src/coupon.ts",
                    lineno: 4,
                    in_app: true,
                    symbolicated: true,
                    raw: minified,
                  },
                ],
              },
            },
          ],
        },
      }),
      "attachments.get": () => ({
        id: "att_1",
        url: "https://ket.example.com/api/v1/objects/tok",
        expires_at: "2026-11-21T10:05:00Z",
      }),
      "members.list": () => ({
        members: [{ id: "mem_2", email: "bob@example.com", name: "Bob" }],
        next: null,
      }),
      "crash_alert_rules.list": () => ({ rules: [rule], next: null }),
      ...ops,
    },
  });
}

const BASE = "/acme/app/production";
const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input as OpInput);

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("crash dashboard helpers", () => {
  it("parses issue search params and drops invalid ones", () => {
    expect(
      parseIssueSearch({ status: "resolved", priority_min: "9", level: "loud", sort: "priority" }),
    ).toEqual({ status: "resolved", sort: "priority" });
    expect(parseIssueSearch({ priority_min: "4", period: "14d", query: "is:regressed" })).toEqual({
      priority_min: 4,
      period: "14d",
      query: "is:regressed",
    });
  });

  it("fills 24 hourly buckets ending with the current hour", () => {
    const now = Date.parse("2026-11-21T10:30:00Z");
    const pts = denseHourly([{ hour: "2026-11-21T09:00:00Z", occurrences: 5 }], now);
    expect(pts).toHaveLength(24);
    expect(pts.at(-1)?.x).toBe(Date.parse("2026-11-21T10:00:00Z"));
    expect(pts.at(-2)?.y).toBe(5);
    expect(pts.reduce((a, p) => a + p.y, 0)).toBe(5);
  });

  it("formats rates without rounding up to 100 %", () => {
    expect(formatRate(null)).toBe("—");
    expect(formatRate(0.9875)).toBe("98.8 %");
    expect(formatRate(0.99999)).toBe("99.99 %");
    expect(formatRate(1)).toBe("100 %");
  });

  it("summarizes conditions, cleans drafts and parses rules", () => {
    expect(conditionSummary(rule as never)).toBe("New issue or 10 events in 1 hour");
    const d = cleanRule({
      ...emptyRule(),
      actions: [{ type: "discord", url: "", url_secret: "x" }],
    });
    expect(d.actions).toEqual([{ type: "discord", url_secret: "x" }]);
    expect(parseRules('[{"match": {}}]').rules).toEqual([{ match: {} }]);
    expect(parseRules("{}").error).toBe("Expected a JSON array of objects.");
    expect(parseRules("[").error).toBeTruthy();
    expect(dayRange(7, new Date("2026-11-21T12:00:00Z"))).toEqual({
      from: "2026-11-15",
      to: "2026-11-21",
    });
  });
});

describe("issues list (08 §2.5 /issues)", () => {
  it("lists issues with sparklines, priority and assignees", async () => {
    const a = api();
    const { findByRole } = renderRoute(`${BASE}/issues`, { api: a });
    const table = await findByRole("table", { name: "Issues" });
    const link = await within(table).findByRole("link", { name: "TypeError: boom 1" });
    expect(link.getAttribute("href")).toBe(`${BASE}/issues/iss_1`);
    expect(within(table).getAllByText("P3")).toHaveLength(2);
    expect(within(table).getByText("You")).toBeTruthy();
    expect(
      await within(table).findAllByRole("img", { name: "5 events in the last 24 hours" }),
    ).toHaveLength(2);
    expect(calls(a, "issues.trends")[0]).toEqual({
      env_id: "env_production",
      ids: ["iss_1", "iss_2"],
      period: "24h",
    });
    expect(calls(a, "issues.list")[0]).toMatchObject({ env_id: "env_production", limit: 50 });
  });

  it("puts the search and filters in the URL and sends them", async () => {
    const a = api();
    const { findByRole, user, router } = renderRoute(`${BASE}/issues?status=resolved`, { api: a });
    await findByRole("table", { name: "Issues" });
    expect(calls(a, "issues.list")[0]).toMatchObject({ status: "resolved" });
    await user.type(await findByRole("textbox", { name: "Search issues" }), "is:regressed");
    await user.click(await findByRole("button", { name: "Search" }));
    await waitFor(() =>
      expect(router.state.location.search).toEqual({ status: "resolved", query: "is:regressed" }),
    );
    await waitFor(() =>
      expect(calls(a, "issues.list").some((i) => i.query === "is:regressed")).toBe(true),
    );
  });

  it("bulk resolves and merges into the busiest issue", async () => {
    const a = api();
    const { findByRole, user } = renderRoute(`${BASE}/issues`, { api: a });
    await user.click(await findByRole("checkbox", { name: "Select all shown issues" }));
    const bar = await findByRole("region", { name: "Selected issues" });
    expect(within(bar).getByText("2 selected")).toBeTruthy();
    await user.click(within(bar).getByRole("button", { name: "Resolve" }));
    await waitFor(() =>
      expect(calls(a, "issues.bulk_update")[0]).toEqual({
        env_id: "env_production",
        ids: ["iss_1", "iss_2"],
        status: "resolved",
        resolution: { mode: "now" },
      }),
    );
    await user.click(await findByRole("checkbox", { name: "Select APP-1" }));
    await user.click(await findByRole("checkbox", { name: "Select APP-2" }));
    await user.click(await findByRole("button", { name: "Merge" }));
    const dialog = await findByRole("alertdialog");
    expect(within(dialog).getByText(/merged into APP-2/)).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Merge" }));
    await waitFor(() =>
      expect(calls(a, "issues.merge")[0]).toEqual({
        env_id: "env_production",
        id: "iss_2",
        source_ids: ["iss_1"],
      }),
    );
  });

  it("disables Merge above the 101 issues issues.merge accepts", async () => {
    const many = Array.from({ length: 102 }, (_, n) => issue(n + 1));
    const { findByRole, user } = renderRoute(`${BASE}/issues`, {
      api: api({ "issues.list": () => ({ issues: many, next: null }) }),
    });
    await user.click(await findByRole("checkbox", { name: "Select all shown issues" }));
    const bar = await findByRole("region", { name: "Selected issues" });
    expect(within(bar).getByRole("button", { name: "Merge" }).hasAttribute("disabled")).toBe(true);
  });

  it("shows read-only rows without issues:write and is in the sidebar", async () => {
    const { findByRole, queryByRole } = renderRoute(`${BASE}/issues`, {
      api: api({}, member(["issues:read"])),
    });
    await findByRole("table", { name: "Issues" });
    expect(queryByRole("checkbox")).toBeNull();
    const nav = await findByRole("navigation", { name: "Main" });
    expect(within(nav).getByRole("link", { name: "Issues" }).getAttribute("href")).toBe(
      `${BASE}/issues`,
    );
  });

  it("shows an empty state and no access", async () => {
    const empty = renderRoute(`${BASE}/issues`, {
      api: api({ "issues.list": () => ({ issues: [], next: null }) }),
    });
    expect(await empty.findByText("No issues")).toBeTruthy();
    empty.unmount();
    const none = renderRoute(`${BASE}/issues`, { api: api({}, member(["crashes:read"])) });
    expect(await none.findByText("No access")).toBeTruthy();
  });
});

describe("issue page (08 §2.5 /issues/$issueId)", () => {
  it("shows counts, the latest event and resolves", async () => {
    const a = api();
    const { findAllByRole, findByRole, getByRole, user } = renderRoute(`${BASE}/issues/iss_1`, {
      api: a,
    });
    expect(await findByRole("heading", { level: 1, name: "TypeError: boom 1" })).toBeTruthy();
    const stats = getByRole("region", { name: "Issue counts" });
    expect(within(stats).getByText("42")).toBeTruthy();
    expect(within(stats).getByText("17")).toBeTruthy();
    // the latest event (crashes.get of stats.latest_id) renders below
    expect(
      await findAllByRole("heading", { level: 2, name: "TypeError: boom 1" }),
    ).not.toHaveLength(0);
    expect(calls(a, "crashes.get")[0]).toEqual({ env_id: "env_production", id: "c1" });
    await user.click(getByRole("button", { name: "Resolve" }));
    await waitFor(() =>
      expect(calls(a, "issues.update")[0]).toEqual({
        env_id: "env_production",
        id: "iss_1",
        status: "resolved",
        resolution: { mode: "now" },
      }),
    );
  });

  it("ignores until a count, assigns and overrides the priority", async () => {
    const a = api();
    const { findByRole, user } = renderRoute(`${BASE}/issues/iss_1`, { api: a });
    await user.click(await findByRole("button", { name: /Ignore/ }));
    await user.click(await findByRole("menuitem", { name: "Ignore until…" }));
    const dialog = await findByRole("dialog");
    const count = within(dialog).getByRole("spinbutton", { name: "More occurrences" });
    await user.clear(count);
    await user.type(count, "50");
    await user.click(within(dialog).getByRole("button", { name: "Ignore" }));
    await waitFor(() =>
      expect(calls(a, "issues.update")[0]).toMatchObject({
        status: "ignored",
        ignore: { mode: "until_count", count: 50 },
      }),
    );
    await user.click(await findByRole("button", { name: "Assign to me" }));
    await waitFor(() => expect(calls(a, "issues.update")[1]).toMatchObject({ assignee: "mem_1" }));
    // the member picker: the filter is focused on open, Enter picks the highlighted match
    await user.click(await findByRole("combobox", { name: /^Assign to/ }));
    await user.keyboard("bob");
    await user.click(await findByRole("option", { name: /bob@example\.com/ }));
    await waitFor(() => expect(calls(a, "issues.update")[2]).toMatchObject({ assignee: "mem_2" }));
    await user.click(await findByRole("combobox", { name: "Priority" }));
    await user.click(await findByRole("option", { name: "P5 · most urgent" }));
    await waitFor(() =>
      expect(calls(a, "issues.update")[3]).toMatchObject({ priority_override: 5 }),
    );
  });

  it("lists events, tags, activity and alert rules", async () => {
    const a = api();
    const { findByRole, findByText, user } = renderRoute(`${BASE}/issues/iss_1`, { api: a });
    const rules = await findByRole("complementary", { name: "Issue details" });
    expect(await within(rules).findByText("Server crashes")).toBeTruthy();
    await user.click(await findByRole("tab", { name: "Events" }));
    const events = await findByRole("table", { name: "Events" });
    expect(within(events).getByRole("link").getAttribute("href")).toBe(
      `${BASE}/issues/iss_1/occurrences/c1`,
    );
    expect(calls(a, "crashes.list")[0]).toMatchObject({ issue_id: "iss_1" });
    // the tag distribution sits in the facts sidebar
    const browser = await within(rules).findByRole("region", { name: "browser" });
    expect(within(browser).getByText("Chrome")).toBeTruthy();
    expect(within(browser).getByText("75 % · 3")).toBeTruthy();
    await user.click(await findByRole("tab", { name: "Activity" }));
    expect(await findByText("Looking into it")).toBeTruthy();
    await user.type(await findByRole("textbox", { name: "Comment" }), "Fixed in #42");
    await user.click(await findByRole("button", { name: "Post comment" }));
    await waitFor(() =>
      expect(calls(a, "issues.comment")[0]).toEqual({
        env_id: "env_production",
        id: "iss_1",
        text: "Fixed in #42",
      }),
    );
  });

  it("answers a missing issue with the error", async () => {
    const { findByText } = renderRoute(`${BASE}/issues/nope`, {
      api: api({
        "issues.get": () => {
          throw new Error("no such issue");
        },
      }),
    });
    expect(await findByText("no such issue")).toBeTruthy();
  });
});

describe("occurrence view", () => {
  it("symbolicates on demand and marks symbolicated frames", async () => {
    const a = api();
    const { findByRole, findByText, user } = renderRoute(`${BASE}/issues/iss_1/occurrences/c1`, {
      api: a,
    });
    expect((await findByRole("link", { name: "APP-1" })).getAttribute("href")).toBe(
      `${BASE}/issues/iss_1`,
    );
    await user.click(await findByRole("button", { name: "Symbolicate" }));
    expect(await findByText("applyCoupon")).toBeTruthy();
    expect(await findByText("symbolicated")).toBeTruthy();
    expect(await findByText("Symbolicated with the project's debug artifacts.")).toBeTruthy();
    expect(calls(a, "crashes.symbolicate")[0]).toEqual({
      project_id: "prj_app",
      event: crash.payload,
    });
  });

  it("shows the events before the crash and the flags at crash time", async () => {
    const { findByRole } = renderRoute(`${BASE}/crashes/c1`, { api: api() });
    const before = await findByRole("table", { name: "Before the crash" });
    expect(within(before).getByText("checkout_started")).toBeTruthy();
    const flags = await findByRole("table", { name: "Flags at crash time" });
    expect(within(flags).getByRole("link", { name: "new-checkout" }).getAttribute("href")).toBe(
      `${BASE}/flags/new-checkout`,
    );
    expect(within(flags).getByText("SDK and exposure")).toBeTruthy();
    expect(within(flags).getByText("now v4")).toBeTruthy();
  });

  it("gets a download link for a stored attachment", async () => {
    const a = api();
    const { findByRole, user } = renderRoute(`${BASE}/crashes/c1`, { api: a });
    await user.click(await findByRole("button", { name: "Download log.txt" }));
    const link = await findByRole("link", { name: "Save log.txt" });
    expect(link.getAttribute("href")).toBe("https://ket.example.com/api/v1/objects/tok");
    expect(calls(a, "attachments.get")[0]).toEqual({
      env_id: "env_production",
      crash_id: "c1",
      id: "att_1",
    });
  });
});

describe("releases (08 §2.5 /releases)", () => {
  const health = {
    from: "2026-11-15",
    to: "2026-11-21",
    approximate: true,
    releases: [
      {
        release: "web@1.4.3",
        sessions: 1200,
        errored_sessions: 40,
        abnormal_sessions: 2,
        crashed_sessions: 12,
        users: 800,
        crashed_users: 10,
        crash_free_sessions: 0.99,
        crash_free_users: 0.9875,
        adoption: 0.62,
      },
    ],
  };
  const release = {
    id: "rel_1",
    project_id: "prj_app",
    version: "web@1.4.3",
    semver: true,
    first_seen_at: "2026-11-20T10:00:00Z",
    deploys: [
      {
        id: "d1",
        release_id: "rel_1",
        version: "web@1.4.3",
        env_id: "env_production",
        deployed_at: "2026-11-21T08:00:00Z",
        url: "https://app.example.com",
      },
    ],
  };
  const rapi = (ops: Record<string, (i: OpInput) => unknown> = {}) =>
    api({
      "releases.list": () => ({ releases: [release], next: null }),
      "release_health.get": () => health,
      "releases.deploy": () => release.deploys[0],
      ...ops,
    });

  it("joins the project's releases with this environment's health", async () => {
    const a = rapi();
    const { findByRole } = renderRoute(`${BASE}/releases`, { api: a });
    const table = await findByRole("table", { name: "Releases" });
    expect(
      (await within(table).findByRole("link", { name: "web@1.4.3" })).getAttribute("href"),
    ).toBe(`${BASE}/releases/web%401.4.3`);
    expect(await within(table).findByText("≈ 99 %")).toBeTruthy();
    expect(within(table).getByText("≈ 98.8 %")).toBeTruthy();
    expect(within(table).getByText("1,200")).toBeTruthy();
    expect(calls(a, "release_health.get")[0]).toMatchObject({
      env_id: "env_production",
      limit: 200,
    });
  });

  it("shows a release's health, its new issues and records a deploy", async () => {
    const a = rapi();
    const { findByRole, findByText, user } = renderRoute(`${BASE}/releases/web%401.4.3`, {
      api: a,
    });
    expect(await findByRole("heading", { level: 1, name: "web@1.4.3" })).toBeTruthy();
    expect(await findByText("≈ 99 %")).toBeTruthy();
    expect(await findByRole("table", { name: "New issues" })).toBeTruthy();
    expect(calls(a, "issues.list")[0]).toMatchObject({
      first_release: "web@1.4.3",
      status: "unresolved",
    });
    expect(calls(a, "releases.list")[0]).toMatchObject({ version: "web@1.4.3" });
    await user.click(await findByRole("tab", { name: "Regressions" }));
    await waitFor(() =>
      expect(calls(a, "issues.list").some((i) => i.substatus === "regressed")).toBe(true),
    );
    await user.click(await findByRole("button", { name: "Mark deployed to Production" }));
    await waitFor(() =>
      expect(calls(a, "releases.deploy")[0]).toEqual({
        env_id: "env_production",
        version: "web@1.4.3",
      }),
    );
  });

  it("loads further pages of a release's new issues", async () => {
    const a = rapi({
      "issues.list": (i) =>
        i.after ? { issues: [issue(2)], next: null } : { issues: [issue(1)], next: "c1" },
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/releases/web%401.4.3`, {
      api: a,
    });
    await findByRole("table", { name: "New issues" });
    await user.click(await findByRole("button", { name: "Load more" }));
    expect(await findByText("TypeError: boom 2")).toBeTruthy();
    expect(calls(a, "issues.list").some((i) => i.after === "c1")).toBe(true);
  });
});

describe("debug artifacts (08 §2.5 /debug-artifacts)", () => {
  const upload = (id: string, status: string, extra = {}) => ({
    id,
    project_id: "prj_app",
    type: "bundle",
    name: `${id}.zip`,
    release: "web@1.4.3",
    dist: null,
    status,
    error: null,
    size_bytes: 2048,
    max_bytes: 524_288_000,
    artifact_count: status === "done" ? 2 : 0,
    created_by: null,
    inserted_at: "2026-11-21T10:00:00Z",
    updated_at: "2026-11-21T10:00:00Z",
    ...extra,
  });
  const artifact = {
    id: "art_1",
    project_id: "prj_app",
    upload_id: "aup_1",
    kind: "sourcemap",
    debug_id: "c941d872-b1a3-4e5f-9a1b-2c3d4e5f6a7b",
    code_id: null,
    arch: null,
    release: "web@1.4.3",
    dist: null,
    path: "~/assets/app.js",
    code_file: null,
    size_bytes: 4096,
    features: ["sourcemap", "sources"],
    cache_format: 1,
    last_used_at: null,
    inserted_at: "2026-11-21T10:00:00Z",
  };
  const aapi = (ops: Record<string, (i: OpInput) => unknown> = {}) =>
    api({
      "artifacts.list_uploads": () => ({
        uploads: [
          upload("aup_1", "done"),
          upload("aup_2", "failed", { error: "the bundle has no manifest.json" }),
        ],
        next: null,
      }),
      "artifacts.list": () => ({ artifacts: [artifact], next: null }),
      "artifacts.delete": () => artifact,
      "crashes.symbolizer_status": () => ({
        nodes: [
          { node: "ket@10.0.0.5", running: true, ready: true, version: "0.1.0", restarts: 0 },
        ],
      }),
      ...ops,
    });

  it("lists uploads with their status and the processed artifacts", async () => {
    const a = aapi();
    const { findByRole, findByText } = renderRoute(`${BASE}/debug-artifacts`, { api: a });
    const uploads = await findByRole("table", { name: "Uploads" });
    expect(await within(uploads).findByText("done")).toBeTruthy();
    expect(within(uploads).getByText("the bundle has no manifest.json")).toBeTruthy();
    const arts = await findByRole("table", { name: "Artifacts" });
    expect(await within(arts).findByText("~/assets/app.js")).toBeTruthy();
    expect(await findByText("ket@10.0.0.5")).toBeTruthy();
    expect(calls(a, "artifacts.list_uploads")[0]).toEqual({ project_id: "prj_app", limit: 50 });
  });

  it("filters artifacts by upload and deletes one", async () => {
    const a = aapi();
    const { findByRole, user } = renderRoute(`${BASE}/debug-artifacts`, { api: a });
    await user.click(await findByRole("button", { name: "Show the artifacts of aup_1.zip" }));
    await waitFor(() =>
      expect(calls(a, "artifacts.list").some((i) => i.upload_id === "aup_1")).toBe(true),
    );
    await user.click(await findByRole("button", { name: /^More actions .*app\.js/ }));
    await user.click(await findByRole("menuitem", { name: "Delete" }));
    await user.click(
      within(await findByRole("alertdialog")).getByRole("button", { name: "Delete" }),
    );
    await waitFor(() =>
      expect(calls(a, "artifacts.delete")[0]).toEqual({
        project_id: "prj_app",
        artifact_id: "art_1",
      }),
    );
  });

  it("uploads a file: create, PUT to the link, finalize", async () => {
    const put = vi.fn(async () => new Response("{}", { status: 200 }));
    vi.stubGlobal("fetch", put);
    const a = aapi({
      "artifacts.create_upload": () => ({
        upload: upload("aup_3", "pending"),
        upload_url: "https://ket.example.com/api/v1/uploads/tok",
        upload_method: "PUT",
        expires_at: "2026-11-21T11:00:00Z",
      }),
      "artifacts.finalize": () => upload("aup_3", "queued"),
    });
    const { findByLabelText, findByRole, user } = renderRoute(`${BASE}/debug-artifacts`, {
      api: a,
    });
    const file = new File(["{}"], "app.js.map", { type: "application/json" });
    // the upload form is a sheet opened from the page header
    await user.click(await findByRole("button", { name: "Upload" }));
    const sheet = await findByRole("dialog");
    await user.upload(await findByLabelText("File"), file);
    await user.click(within(sheet).getByRole("button", { name: "Upload" }));
    await waitFor(() =>
      expect(calls(a, "artifacts.finalize")[0]).toEqual({
        project_id: "prj_app",
        upload_id: "aup_3",
      }),
    );
    expect(calls(a, "artifacts.create_upload")[0]).toMatchObject({
      project_id: "prj_app",
      type: "bundle",
      name: "app.js.map",
      size_bytes: 2,
    });
    expect(put).toHaveBeenCalledWith(
      "https://ket.example.com/api/v1/uploads/tok",
      expect.objectContaining({ method: "PUT", credentials: "omit" }),
    );
  });
});

it("stops treating an abandoned pending upload as in flight", () => {
  const now = Date.parse("2026-11-21T12:00:00Z");
  expect(inFlight({ status: "pending", inserted_at: "2026-11-21T11:30:00Z" }, now)).toBe(true);
  expect(inFlight({ status: "pending", inserted_at: "2026-11-21T10:00:00Z" }, now)).toBe(false);
  expect(inFlight({ status: "processing", inserted_at: "2026-11-21T10:00:00Z" }, now)).toBe(true);
  expect(inFlight({ status: "done", inserted_at: "2026-11-21T11:59:00Z" }, now)).toBe(false);
});

describe("crash alert rules (/settings/crash-alerts)", () => {
  it("labels windows outside the fixed choices", () => {
    expect(windowLabel(3600)).toBe("1 hour");
    expect(windowLabel(120)).toBe("2 min");
    expect(
      conditionSummary({
        match: "any",
        conditions: [{ type: "frequency", count: 10, window_s: 120 }],
      }),
    ).toBe("10 events in 2 min");
  });

  it("keeps list inputs in step with their rows after a removal", async () => {
    const a = api({ "crash_alert_rules.create": () => rule });
    const { findByRole, user } = renderRoute(`${BASE}/settings/crash-alerts`, { api: a });
    await user.click(await findByRole("button", { name: "New alert rule" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Add action" }));
    await user.click(within(dialog).getByRole("button", { name: "Add action" }));
    const to = (n: number) =>
      within(within(dialog).getByRole("group", { name: `Action ${n}` })).getByRole("textbox", {
        name: "Recipients",
      }) as HTMLInputElement;
    await user.type(to(2), "a@x.example,");
    expect(to(2).value).toBe("a@x.example,");
    await user.type(to(3), "b@x.example");
    await user.click(within(dialog).getByRole("button", { name: "Remove Action 2" }));
    expect(to(2).value).toBe("b@x.example");
  });
  it("lists rules, sends a test and toggles one", async () => {
    const a = api({
      "crash_alert_rules.test": () => ({
        results: [{ action: 0, type: "discord", ok: false, error: "HTTP 404" }],
      }),
      "crash_alert_rules.update": (i) => ({ ...rule, ...i }),
    });
    const { findByRole, findByText, user } = renderRoute(`${BASE}/settings/crash-alerts`, {
      api: a,
    });
    const table = await findByRole("table", { name: "Crash alerts" });
    expect(await within(table).findByText("New issue or 10 events in 1 hour")).toBeTruthy();
    await user.click(
      within(table).getByRole("button", { name: "Send a test alert through Server crashes" }),
    );
    expect(await findByText("Discord: HTTP 404")).toBeTruthy();
    await user.click(within(table).getByRole("switch", { name: "Enable Server crashes" }));
    await waitFor(() =>
      expect(calls(a, "crash_alert_rules.update")[0]).toEqual({
        env_id: "env_production",
        id: "alr_1",
        enabled: false,
      }),
    );
  });

  it("creates a rule from the editor", async () => {
    const a = api({ "crash_alert_rules.create": () => rule });
    const { findByRole, user } = renderRoute(`${BASE}/settings/crash-alerts`, { api: a });
    await user.click(await findByRole("button", { name: "New alert rule" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Name" }), "Fatal web");
    await user.type(
      within(dialog).getByRole("textbox", { name: "Webhook URL" }),
      "https://discord.example/hook",
    );
    await user.click(within(dialog).getByRole("button", { name: "Add filter" }));
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(calls(a, "crash_alert_rules.create")[0]).toEqual({
        env_id: "env_production",
        name: "Fatal web",
        match: "any",
        conditions: [{ type: "new_issue" }],
        filters: [{ type: "level", in: ["fatal"] }],
        actions: [{ type: "discord", url: "https://discord.example/hook" }],
        action_interval_s: 1800,
        digest: null,
        enabled: true,
      }),
    );
  });

  it("shows the server's validation error in the dialog", async () => {
    const a = api({
      "crash_alert_rules.create": () => {
        throw new Error("actions[0]: url must be an http(s) URL");
      },
    });
    const { findByRole, user } = renderRoute(`${BASE}/settings/crash-alerts`, { api: a });
    await user.click(await findByRole("button", { name: "New alert rule" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Name" }), "x");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    expect(await within(dialog).findByRole("alert")).toBeTruthy();
  });

  const scripted = () =>
    api({
      "crash_alert_rules.create": () => rule,
      "secrets.list": () => ({ secrets: [{ name: "pdKey" }, { name: "hook" }], next: null }),
      "scripts.hooks_catalog": () => ({
        grammar: "<family>[.background][:<key>]",
        hooks: [],
        registered: [
          {
            hook: "jobs.run:crash-alert",
            family: "jobs.run",
            variant: "sync",
            key: "crash-alert",
            env_id: "env_production",
            script: "pager",
            script_name: "Pager",
            script_id: "scr_1",
            version: 3,
            track: "stable",
          },
          // another env's handler is not offered
          {
            hook: "jobs.run:other",
            family: "jobs.run",
            variant: "sync",
            key: "other",
            env_id: "env_staging",
            script: "pager",
            script_name: "Pager",
            script_id: "scr_1",
            version: 3,
            track: "stable",
          },
        ],
      }),
    });

  it("runs a script and picks secrets from the project", async () => {
    const a = scripted();
    const { findByRole, queryByRole, user } = renderRoute(`${BASE}/settings/crash-alerts`, {
      api: a,
    });
    await user.click(await findByRole("button", { name: "New alert rule" }));
    const dialog = await findByRole("dialog");
    // no jargon header about *_secret fields
    expect(within(dialog).queryByText(/_secret/)).toBeNull();
    await user.type(within(dialog).getByRole("textbox", { name: "Name" }), "Page on-call");
    const card = within(dialog).getByRole("group", { name: "Action 1" });
    await user.click(within(card).getByRole("combobox", { name: "Channel" }));
    await user.click(await findByRole("option", { name: "Run a script" }));
    await user.click(within(card).getByRole("combobox", { name: "Script job" }));
    expect(queryByRole("option", { name: /other/ })).toBeNull();
    await user.click(await findByRole("option", { name: /crash-alert/ }));

    await user.click(within(dialog).getByRole("button", { name: "Add action" }));
    const second = within(dialog).getByRole("group", { name: "Action 2" });
    await user.click(within(second).getByRole("combobox", { name: "Channel" }));
    await user.click(await findByRole("option", { name: "PagerDuty" }));
    await user.click(within(second).getByRole("combobox", { name: "Routing key secret" }));
    await user.click(await findByRole("option", { name: "pdKey" }));

    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(calls(a, "crash_alert_rules.create")[0]).toMatchObject({
        name: "Page on-call",
        actions: [
          { type: "script", script: "pager", job: "crash-alert" },
          { type: "pagerduty", routing_key_secret: "pdKey" },
        ],
      }),
    );
  });

  it("shows a rule's delivery history with the failure", async () => {
    const a = api({
      "crash_alert_rules.list": () => ({
        rules: [{ ...rule, actions: [{ type: "script", script: "pager", job: "crash-alert" }] }],
        next: null,
      }),
      "crash_alert_rules.deliveries": () => ({
        deliveries: [
          {
            id: "7",
            action: 0,
            event: "trigger",
            issue_id: "iss_1",
            short_id: "APP-1",
            title: "TypeError: boom",
            state: "retrying",
            attempt: 1,
            max_attempts: 5,
            error: "script pager failed: error",
            inserted_at: "2026-11-21T10:00:00Z",
            finished_at: null,
          },
        ],
        next: null,
      }),
    });
    const { findByRole, user } = renderRoute(`${BASE}/settings/crash-alerts`, { api: a });
    const table = await findByRole("table", { name: "Crash alerts" });
    await user.click(
      await within(table).findByRole("button", { name: /^More actions Server crashes/ }),
    );
    await user.click(await findByRole("menuitem", { name: "Delivery history" }));
    const sheet = await findByRole("dialog");
    const grid = await within(sheet).findByRole("table", { name: "Delivery history" });
    expect(await within(grid).findByText("script pager failed: error")).toBeTruthy();
    expect(within(grid).getByText("Retrying")).toBeTruthy();
    expect(within(grid).getByText("Run a script")).toBeTruthy();
    expect(calls(a, "crash_alert_rules.deliveries")[0]).toMatchObject({
      env_id: "env_production",
      id: "alr_1",
    });
  });
});

describe("crash settings additions", () => {
  const sapi = (ops: Record<string, (i: OpInput) => unknown> = {}) =>
    api({
      "crash_settings.get": () => ({
        env_id: "env_production",
        attachment_max_bytes: 20 * 1024 * 1024,
        minidump_max_bytes: 100 * 1024 * 1024,
        report_filter: {
          min_level: null,
          new_or_regressed_only: false,
          clients: null,
          max_per_issue_per_minute: 60,
        },
      }),
      "crash_settings.update": (i) => i,
      "crashes.spool_status": () => ({ nodes: [] }),
      "grouping_rules.get": () => ({
        env_id: "env_production",
        fingerprint_rules: [],
        stack_rules: [],
      }),
      "grouping_rules.update": (i) => ({
        env_id: "env_production",
        fingerprint_rules: i.fingerprint_rules,
        stack_rules: i.stack_rules,
        preview: i.dry_run ? { sampled: 120, would_regroup: 4, new_groups: 1 } : null,
      }),
      "ownership_rules.get": () => ({ env_id: "env_production", ownership_rules: [] }),
      ...ops,
    });

  it("saves the crash.report filter", async () => {
    const a = sapi();
    const { findByRole, user } = renderRoute(`${BASE}/settings/crashes`, { api: a });
    await user.click(await findByRole("switch", { name: "Only new or regressed issues" }));
    const max = await findByRole("spinbutton", { name: "Max invocations per issue and minute" });
    await user.clear(max);
    await user.type(max, "5");
    const form = max.closest("form") as HTMLFormElement;
    await user.click(within(form).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(calls(a, "crash_settings.update")[0]).toEqual({
        env_id: "env_production",
        report_filter: {
          min_level: null,
          new_or_regressed_only: true,
          clients: null,
          max_per_issue_per_minute: 5,
        },
      }),
    );
  });

  it("previews grouping rules before saving", async () => {
    const a = sapi();
    const { findByRole, findByText, user } = renderRoute(`${BASE}/settings/crashes`, { api: a });
    const fp = await findByRole("textbox", { name: "Fingerprint rules" });
    await user.clear(fp);
    await user.click(fp);
    await user.paste('[{"match": {"type": "ChunkLoadError"}, "fingerprint": ["chunk"]}]');
    await user.click(await findByRole("button", { name: "Preview regrouping" }));
    expect(await findByText(/4 would group elsewhere, into 1 issues/)).toBeTruthy();
    expect(calls(a, "grouping_rules.update")[0]).toEqual({
      env_id: "env_production",
      fingerprint_rules: [{ match: { type: "ChunkLoadError" }, fingerprint: ["chunk"] }],
      stack_rules: [],
      dry_run: true,
    });
  });
});
