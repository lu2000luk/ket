// Quality pass, "agents' changes are visible" (07 §5.13): the "... by the agent" line on an object's page from
// `agent.changes_get`: summary and relative time, the before/after table behind "Show changes", the run button (the
// agent panel on that run), a per-member dismiss, and the line going away when someone else edits the object.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { type AgentEvent, appliedWrites } from "@/lib/agent";
import type { OpInput, OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const flag = (over: Record<string, unknown> = {}) => ({
  id: "flg_1",
  project_id: "prj_app",
  key: "new-ui",
  name: "New UI",
  description: null,
  value_type: "boolean",
  variants: [
    { key: "off", value: false },
    { key: "on", value: true },
  ],
  lifecycle: "temporary",
  tags: [],
  client_visible: true,
  archived_at: null,
  updated_at: "2026-11-20T10:00:00Z",
  env_id: "env_staging",
  version: 3,
  enabled: true,
  off_variant: "off",
  default_serve: { variant: "off" },
  rules: [],
  targets: {},
  prerequisites: [],
  bucket_by: "user",
  locality: "local",
  ...over,
});

const CHANGE = {
  id: "aud_2",
  run_id: "agr_1",
  run_title: "Roll new-ui out to half of users",
  summary: "Roll new-ui out to half of users",
  ops: ["flags.update"],
  proposal_ids: ["prp_1"],
  changes: [
    { field: "rollout", before: 10, after: 50 },
    { field: "name", before: "Old UI", after: "New UI" },
  ],
  first_at: new Date(Date.now() - 2 * 3600_000).toISOString(),
  at: new Date(Date.now() - 2 * 3600_000).toISOString(),
};

type Handlers = Partial<Record<OpName, (input: OpInput) => unknown>>;

const PERMS = ["agent:read", "flags:read", "flags:write", "cohorts:read"];
const member = me({
  orgs: [
    org("acme", [
      project("app", [env("production", "production"), env("staging", "staging")], PERMS),
    ]),
  ],
});

function api(ops: Handlers = {}) {
  return mockApi({
    requests: signedIn(member),
    ops: {
      "flags.get": (i) => flag({ env_id: String(i.env_id) }),
      "flags.list": () => ({ flags: [flag()], next: null }),
      "agent.changes_get": () => ({ change: CHANGE }),
      ...ops,
    },
  });
}

describe("agent change line", () => {
  it("shows the summary, reveals the diff and opens the run in the agent panel", async () => {
    const a = api({
      "agent.runs_get": () => ({ id: "agr_1", title: "Roll out new-ui", status: "completed" }),
      "agent.events_list": () => ({ run: null, events: [], last_seq: 0 }),
    });
    const { findByRole, queryByRole, user } = renderRoute("/acme/app/staging/flags/new-ui", {
      api: a,
    });
    const line = await findByRole("region", { name: "Agent change" });
    expect(line.textContent).toContain("by the agent");
    expect(line.textContent).toContain("Roll new-ui out to half of users");
    expect(a.calls.find((c) => c.name === "agent.changes_get")?.input).toEqual({
      env_id: "env_staging",
      resource_type: "flags",
      resource_id: "flg_1",
    });

    expect(within(line).queryByRole("table")).toBeNull();
    const toggle = within(line).getByRole("button", { name: /Show changes/ });
    expect(toggle.getAttribute("aria-expanded")).toBe("false");
    await user.click(toggle);
    const table = within(line).getByRole("table");
    expect(table.textContent).toContain("rollout");
    expect(table.textContent).toContain("10");
    expect(table.textContent).toContain("50");
    expect(within(line).getByRole("button", { name: /Hide changes/ })).toBeTruthy();

    expect(queryByRole("complementary", { name: "Agent" })).toBeNull();
    await user.click(within(line).getByRole("button", { name: "View run" }));
    const panel = await findByRole("complementary", { name: "Agent" });
    expect(await within(panel).findByRole("heading", { name: "Roll out new-ui" })).toBeTruthy();
    expect(localStorage.getItem("ket:agent:run:env_staging")).toBe("agr_1");
  });

  it("dismissing hides it for this member only, until a newer agent change", async () => {
    const { findByRole, queryByRole, user, unmount } = renderRoute(
      "/acme/app/staging/flags/new-ui",
      { api: api() },
    );
    const line = await findByRole("region", { name: "Agent change" });
    await user.click(within(line).getByRole("button", { name: "Dismiss" }));
    expect(queryByRole("region", { name: "Agent change" })).toBeNull();
    expect(JSON.parse(localStorage.getItem("ket:agent:dismissed:mem_1") ?? "[]")).toEqual([
      "aud_2",
    ]);
    unmount();

    // a newer agent change to the object has a newer audit id: shown again
    const again = renderRoute("/acme/app/staging/flags/new-ui", {
      api: api({ "agent.changes_get": () => ({ change: { ...CHANGE, id: "aud_3" } }) }),
    });
    expect(await again.findByRole("region", { name: "Agent change" })).toBeTruthy();
  });

  it("goes when the member edits the object (the query refetches)", async () => {
    let edited = false;
    const a = api({
      "agent.changes_get": () => ({ change: edited ? null : CHANGE }),
      "flags.toggle": (i) => {
        edited = true;
        return flag({ enabled: i.enabled as boolean });
      },
    });
    const { findByRole, queryByRole, user } = renderRoute("/acme/app/staging/flags/new-ui", {
      api: a,
    });
    await findByRole("region", { name: "Agent change" });
    await user.click(await findByRole("switch", { name: /On in Staging/ }));
    await waitFor(() => expect(queryByRole("region", { name: "Agent change" })).toBeNull());
  });

  it("nothing without agent:read", async () => {
    const a = mockApi({
      requests: signedIn(me()),
      ops: { "flags.get": () => flag(), "agent.changes_get": () => ({ change: CHANGE }) },
    });
    const { findByRole } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    await findByRole("heading", { name: "New UI" });
    expect(a.calls.some((c) => c.name === "agent.changes_get")).toBe(false);
  });

  it("nothing without a change", async () => {
    const a = api({ "agent.changes_get": () => ({ change: null }) });
    const { findByRole, queryByRole } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    await findByRole("heading", { name: "New UI" });
    await waitFor(() => expect(a.calls.some((c) => c.name === "agent.changes_get")).toBe(true));
    expect(queryByRole("region", { name: "Agent change" })).toBeNull();
  });

  it("no run link when the caller cannot see the run; dismiss keeps focus in the content", async () => {
    const a = api({ "agent.changes_get": () => ({ change: { ...CHANGE, run_title: null } }) });
    const { findByRole, queryByRole, user, container } = renderRoute(
      "/acme/app/staging/flags/new-ui",
      { api: a },
    );
    const line = await findByRole("region", { name: "Agent change" });
    expect(within(line).queryByRole("button", { name: "View run" })).toBeNull();
    await user.click(within(line).getByRole("button", { name: "Dismiss" }));
    expect(queryByRole("region", { name: "Agent change" })).toBeNull();
    expect(document.activeElement).toBe(container.ownerDocument.getElementById("main"));
  });
});

describe("appliedWrites", () => {
  const ev = (seq: number, type: string, payload: Record<string, unknown>) =>
    ({ seq, type, payload, at: "2026-11-20T10:00:00Z" }) as unknown as AgentEvent;

  it("names the Ops of successful write calls, across polls", () => {
    const starts = new Map<string, string>();
    expect(
      appliedWrites(
        [
          ev(1, "tool.start", { call_id: "c1", tool: "flags_get", risk: "read", input: {} }),
          ev(2, "tool.result", { call_id: "c1", ok: true }),
          ev(3, "tool.start", { call_id: "c2", tool: "flags_update", risk: "write", input: {} }),
        ],
        starts,
      ),
    ).toEqual([]);
    expect(
      appliedWrites(
        [
          ev(4, "tool.result", { call_id: "c2", ok: true }),
          ev(5, "tool.start", { call_id: "c3", tool: "flags_toggle", risk: "write", input: {} }),
          ev(6, "tool.result", { call_id: "c3", ok: false }),
        ],
        starts,
      ),
    ).toEqual(["flags.update"]);
  });
});
