// #111: the agent UI against a mocked API: the thread built from events, approval cards (approve, reject with a
// reason, typed confirmation, approve all), undo on an applied card, the viewer's ask-only composer, and the side
// panel (owner item 3c: no agent page): /agent and old run URLs open it, the wide view's tabs, the history's server
// search and filters, and the ⌘J toggle.
import { fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { type AgentEvent, buildThread, opOf, pageContext } from "@/lib/agent";
import { ApiError, type OpInput } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = ["agent:read", "agent:write", "flags:read", "flags:write", "insights:read"];
const member = (perms = PERMS) =>
  me({
    orgs: [
      org("acme", [
        project("app", [env("production", "production"), env("staging", "staging")], perms),
      ]),
    ],
  });

const ev = (seq: number, type: string, payload: Record<string, unknown>): AgentEvent => ({
  seq,
  at: 1_795_000_000_000 + seq * 1000,
  type,
  payload,
});

const card = (id: string, callId: string, op: string, extra: Record<string, unknown> = {}) => ({
  proposal_id: id,
  call_id: callId,
  op,
  input: { key: "checkout-v2" },
  risk: "write",
  policy: "card",
  dry_run: null,
  undo: "inverse",
  status: "pending",
  ...extra,
});

const WAITING: AgentEvent[] = [
  ev(1, "msg.user", { text: "archive checkout-v2 and make a kill switch" }),
  ev(2, "text.done", { text: "Two changes for you.", turn: 1 }),
  ev(3, "tool.start", {
    call_id: "c1",
    tool: "ops_call",
    input: { name: "flags.archive", input: { key: "checkout-v2" } },
    turn: 1,
    risk: "write",
  }),
  ev(4, "proposal.created", { proposal: card("prp_a", "c1", "flags.archive") }),
  ev(5, "tool.start", {
    call_id: "c2",
    tool: "flags_create",
    input: { key: "kill" },
    turn: 1,
    risk: "write",
  }),
  ev(6, "proposal.created", {
    proposal: card("prp_b", "c2", "flags.create", { input: { key: "kill" } }),
  }),
  ev(7, "run.status", { status: "awaiting_approval" }),
];

const run = (status: string, extra: Record<string, unknown> = {}) => ({
  id: "agr_1",
  env_id: "env_staging",
  member_id: "mem_1",
  status,
  mode: "propose",
  plan_first: false,
  model_mode: "smart",
  model_alias: "ket.agent.smart",
  title: "Archive checkout-v2",
  last_seq: 7,
  turns: 1,
  tool_calls: 2,
  input_tokens: 1200,
  output_tokens: 40,
  cache_read_tokens: 0,
  cost_micros: 4200,
  budget_micros: 2_000_000,
  shared: false,
  pending: null,
  error: null,
  inserted_at: "2026-11-25T10:00:00Z",
  updated_at: "2026-11-25T10:01:00Z",
  completed_at: null,
  ...extra,
});

const settings = {
  smart: { alias: "ket.agent.smart", available: true, upstream_model: "claude-opus-5-5" },
  fast: { alias: "ket.agent.fast", available: true, upstream_model: "claude-sonnet-5-5" },
  small: { alias: "ket.agent.small", available: true, upstream_model: "claude-haiku-5-5" },
};

function agentApi(events: AgentEvent[], status = "awaiting_approval", m = member()) {
  const decided: OpInput[] = [];
  const api = mockApi({
    requests: signedIn(m),
    ops: {
      "agent.settings_get": () => settings,
      "agent.runs_get": () => run(status),
      "agent.runs_list": () => ({ runs: [run(status)], next: null }),
      "agent.events_list": (i) => ({
        run: run(status),
        events: events.filter((e) => e.seq > Number(i.after_seq ?? 0)),
        last_seq: events.length,
      }),
      "agent.proposals_decide": (i) => {
        decided.push(i);
        return run("awaiting_approval");
      },
      "agent.proposals_undo": () => run("completed"),
      "agent.runs_create": () => run("running", { id: "agr_new" }),
      "flags.list": () => ({ flags: [], next: null }),
    },
  });
  return { api, decided };
}

describe("agent thread", () => {
  it("builds messages, tool and approval cards; ops_call shows the Op it calls", () => {
    const th = buildThread(WAITING);
    expect(th.items.map((i) => i.kind)).toEqual(["user", "text", "tool", "tool"]);
    expect(th.pending.map((p) => p.id)).toEqual(["prp_a", "prp_b"]);
    expect(opOf("ops_call", { name: "flags.archive" })).toBe("flags.archive");
    expect(opOf("flags_list", {})).toBe("flags.list");
    expect(opOf("ui_preview_snapshot", {})).toBe("ui_preview_snapshot");
  });

  it("a card answered by a message reads as not applied; resolved cards keep their status", () => {
    const th = buildThread([
      ...WAITING,
      ev(8, "proposal.resolved", { proposal_id: "prp_a", status: "applied", undo_available: true }),
      ev(9, "tool.result", { call_id: "c1", ok: true, summary: "ok", ms: 3 }),
      ev(10, "tool.result", { call_id: "c2", ok: false, summary: "not approved", ms: 0 }),
    ]);
    const cards = th.items.flatMap((i) => (i.kind === "tool" && i.proposal ? [i.proposal] : []));
    expect(cards.map((c) => [c.id, c.status, c.undoAvailable])).toEqual([
      ["prp_a", "applied", true],
      ["prp_b", "rejected", false],
    ]);
    expect(th.pending).toEqual([]);
  });

  it("a pending card past its expiry reads as expired, not decidable", () => {
    const th = buildThread(
      [
        ev(1, "tool.start", { call_id: "c1", tool: "flags_create", input: {}, turn: 1 }),
        ev(2, "proposal.created", {
          proposal: card("prp_x", "c1", "flags.create", { expires_at: "2026-11-24T10:00:00Z" }),
        }),
      ],
      Date.parse("2026-11-25T10:00:00Z"),
    );
    expect(th.pending).toEqual([]);
    const [item] = th.items;
    expect(item.kind === "tool" && item.proposal?.status).toBe("expired");
  });

  it("a model error keeps the provider's code and rejected param", () => {
    const th = buildThread([
      ev(1, "error", {
        code: "upstream_error",
        message: "OpenAI: Unsupported parameter: 'max_tokens' is not supported with this model.",
        retryable: true,
        upstream: { status: 400, code: "unsupported_parameter", param: "max_tokens" },
      }),
    ]);
    const [item] = th.items;
    expect(item.kind === "error" && item.upstream).toEqual({
      code: "unsupported_parameter",
      param: "max_tokens",
    });
  });

  it("page context names the entity below the env", () => {
    expect(pageContext("/acme/app/prod/insights/ins_1", "/acme/app/prod")).toEqual({
      route: "/insights/ins_1",
      entity_type: "insight",
      entity_id: "ins_1",
    });
    expect(pageContext("/acme/app/prod/insights/new", "/acme/app/prod")).toEqual({
      route: "/insights/new",
    });
    expect(pageContext("/acme/app/prod/agent/agr_1", "/acme/app/prod")).toBeNull();
  });
});

// the old run URL opens the panel's wide view on the run, so these also cover the redirect
describe("run in the panel's wide view", () => {
  it("approves one card, rejects another with a reason", async () => {
    const { api, decided } = agentApi(WAITING);
    const { findAllByRole, user } = renderRoute("/acme/app/staging/agent/agr_1", { api });
    const cards = await findAllByRole("article");
    expect(cards).toHaveLength(2);
    expect(within(cards[0]).getByText("Wants to: Archive a flag")).toBeTruthy();

    await user.click(within(cards[0]).getByRole("button", { name: /Approve/ }));
    await waitFor(() => expect(decided).toHaveLength(1));
    expect(decided[0]).toMatchObject({
      run_id: "agr_1",
      proposal_id: "prp_a",
      decision: "approve",
      env_id: "env_staging",
    });

    await user.click(within(cards[1]).getByRole("button", { name: /Reject/ }));
    await user.type(within(cards[1]).getByLabelText("Reason (optional)"), "not now");
    await user.click(within(cards[1]).getByRole("button", { name: "Reject change" }));
    await waitFor(() => expect(decided).toHaveLength(2));
    expect(decided[1]).toMatchObject({ proposal_id: "prp_b", decision: "reject", note: "not now" });
  });

  it("approve all decides every card in order; a / r keys work on a focused card", async () => {
    const { api, decided } = agentApi(WAITING);
    const { findByRole, findAllByRole, user } = renderRoute("/acme/app/staging/agent/agr_1", {
      api,
    });
    await user.click(await findByRole("button", { name: /Approve all/ }));
    await waitFor(() => expect(decided.map((d) => d.proposal_id)).toEqual(["prp_a", "prp_b"]));

    const [first] = await findAllByRole("article");
    first.focus();
    fireEvent.keyDown(first, { key: "a" });
    await waitFor(() => expect(decided).toHaveLength(3));
  });

  // #295 review: a workspace_propose card applies only in the SQL page's editor; elsewhere it can only be rejected
  it("a workspace card without the SQL page cannot be approved, nor by approve all", async () => {
    const events = [
      ...WAITING.slice(0, 4),
      ev(5, "tool.start", { call_id: "c3", tool: "workspace_propose", turn: 1, risk: "read" }),
      ev(6, "proposal.created", {
        proposal: card("wsp_1", "c3", "workspace.propose", {
          kind: "workspace",
          input: { text: "SELECT 1", dialect: "ketql" },
          risk: "read",
          undo: "none",
        }),
      }),
      ...WAITING.slice(4, 7).map((e) => ({ ...e, seq: e.seq + 2 })),
    ];
    const { api, decided } = agentApi(events);
    const { findAllByRole, findByRole, user } = renderRoute("/acme/app/staging/agent/agr_1", {
      api,
    });
    const cards = await findAllByRole("article");
    const ws = cards.find((c) => c.dataset.proposalId === "wsp_1") as HTMLElement;
    expect(within(ws).queryByRole("button", { name: /Approve|Accept/ })).toBeNull();
    expect(within(ws).getByText("Open the SQL page to accept")).toBeTruthy();
    ws.focus();
    fireEvent.keyDown(ws, { key: "a" });
    await user.click(await findByRole("button", { name: /Approve all/ }));
    await waitFor(() => expect(decided.map((d) => d.proposal_id)).toEqual(["prp_a", "prp_b"]));
  });

  it("an irreversible card needs the env slug typed", async () => {
    const events = [
      ev(1, "tool.start", {
        call_id: "c1",
        tool: "ops_call",
        input: { name: "flags.delete" },
        turn: 1,
        risk: "irreversible",
      }),
      ev(2, "proposal.created", {
        proposal: card("prp_i", "c1", "flags.delete", {
          risk: "irreversible",
          policy: "card_typed",
          undo: "irreversible",
        }),
      }),
    ];
    const { api, decided } = agentApi(events);
    const { findByRole, user } = renderRoute("/acme/app/staging/agent/agr_1", { api });
    const c = await findByRole("article");
    expect(within(c).getByText("Cannot be undone")).toBeTruthy();
    const approve = within(c).getByRole("button", { name: /Approve/ });
    expect((approve as HTMLButtonElement).disabled).toBe(true);
    await user.type(within(c).getByLabelText("Type staging to approve"), "staging");
    await user.click(approve);
    await waitFor(() =>
      expect(decided[0]).toMatchObject({ proposal_id: "prp_i", confirm: "staging" }),
    );
  });

  it("an applied card offers Undo", async () => {
    const events = [
      ...WAITING.slice(0, 4),
      ev(5, "proposal.resolved", {
        proposal_id: "prp_a",
        status: "applied",
        undo_available: true,
        summary: "flags.archive: ok",
      }),
      ev(6, "tool.result", { call_id: "c1", ok: true, summary: "flags.archive: ok", ms: 4 }),
    ];
    const { api } = agentApi(events, "completed");
    const { findByRole, user } = renderRoute("/acme/app/staging/agent/agr_1", { api });
    await user.click(await findByRole("button", { name: /Undo/ }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "agent.proposals_undo")?.input).toMatchObject({
        proposal_id: "prp_a",
      }),
    );
  });

  it("an undo whose inverse is destructive shows the call and needs the slug typed", async () => {
    const events = [
      ...WAITING.slice(0, 4),
      ev(5, "proposal.resolved", {
        proposal_id: "prp_a",
        status: "applied",
        undo_available: true,
        undo_op: "ai_aliases.delete",
        undo_input: { slug: "smart" },
        undo_risk: "destructive",
      }),
      ev(6, "tool.result", { call_id: "c1", ok: true, summary: "ok", ms: 4 }),
    ];
    const { api } = agentApi(events, "completed");
    const { findByRole, user } = renderRoute("/acme/app/staging/agent/agr_1", { api });
    const c = await findByRole("article");
    // a resolved card does not read as a request any more
    expect(within(c).queryByText(/Wants to/)).toBeNull();
    await user.click(within(c).getByRole("button", { name: "Undo" }));
    expect(api.calls.some((x) => x.name === "agent.proposals_undo")).toBe(false);
    expect(within(c).getByText("ai_aliases.delete")).toBeTruthy();
    const go = within(c).getByRole("button", { name: /Undo change/ }) as HTMLButtonElement;
    expect(go.disabled).toBe(true);
    await user.type(within(c).getByLabelText("Type staging to undo"), "staging");
    await user.click(go);
    await waitFor(() =>
      expect(api.calls.find((x) => x.name === "agent.proposals_undo")?.input).toMatchObject({
        proposal_id: "prp_a",
        confirm: "staging",
      }),
    );
  });

  it("approve all leaves destructive cards out; those take Shift+A", async () => {
    const events = [
      ...WAITING.slice(0, 6),
      ev(7, "tool.start", { call_id: "c3", tool: "flags_create", input: {}, turn: 1 }),
      ev(8, "proposal.created", {
        proposal: card("prp_c", "c3", "flags.create", { input: { key: "other" } }),
      }),
      ev(9, "tool.start", { call_id: "c4", tool: "flags_delete", input: {}, turn: 1 }),
      ev(10, "proposal.created", {
        proposal: card("prp_d", "c4", "flags.delete", { risk: "destructive" }),
      }),
    ];
    const { api, decided } = agentApi(events);
    const { findByRole, findAllByRole, findByText, user } = renderRoute(
      "/acme/app/staging/agent/agr_1",
      { api },
    );
    expect(await findByText("1 more need a decision each")).toBeTruthy();
    await user.click(await findByRole("button", { name: /Approve all/ }));
    await waitFor(() =>
      expect(decided.map((d) => d.proposal_id)).toEqual(["prp_a", "prp_b", "prp_c"]),
    );
    const risky = (await findAllByRole("article"))[3];
    risky.focus();
    fireEvent.keyDown(risky, { key: "a" });
    expect(decided).toHaveLength(3);
    fireEvent.keyDown(risky, { key: "A", shiftKey: true });
    await waitFor(() => expect(decided.at(-1)?.proposal_id).toBe("prp_d"));
  });

  it("keeps reading a working run after a failed read", async () => {
    let calls = 0;
    const api = mockApi({
      requests: signedIn(member()),
      ops: {
        "agent.settings_get": () => settings,
        "agent.runs_get": () => run("running"),
        "agent.runs_list": () => ({ runs: [run("running")], next: null }),
        "agent.events_list": () => {
          calls += 1;
          if (calls === 2) throw new ApiError(503, "unavailable", "deploying");
          return {
            run: run(calls >= 3 ? "completed" : "running"),
            events: calls >= 3 ? WAITING.slice(0, 2) : WAITING.slice(0, 1),
            last_seq: calls >= 3 ? 2 : 1,
          };
        },
      },
    });
    const { findByText } = renderRoute("/acme/app/staging/agent/agr_1", { api });
    expect(await findByText("Connection lost, retrying…", {}, { timeout: 3000 })).toBeTruthy();
    expect(await findByText("Two changes for you.", {}, { timeout: 5000 })).toBeTruthy();
  }, 10_000);

  it("a viewer sees cards without decisions and asks only", async () => {
    const viewer = member(["agent:read", "flags:read"]);
    const { api } = agentApi(WAITING, "awaiting_approval", viewer);
    const { findAllByRole } = renderRoute("/acme/app/staging/agent/agr_1", { api });
    const cards = await findAllByRole("article");
    expect(within(cards[0]).queryByRole("button", { name: /Approve/ })).toBeNull();
  });
});

describe("agent panel (no agent page)", () => {
  type Call = { name: string; input: unknown };
  const called = (calls: Call[], name: string, input: Record<string, unknown>) =>
    calls.some(
      (c) =>
        c.name === name &&
        Object.entries(input).every(([k, v]) => (c.input as Record<string, unknown>)[k] === v),
    );

  it("/agent opens the side panel over the overview; a new conversation starts in it", async () => {
    const { api } = agentApi([], "completed");
    const { findByRole, findByLabelText, user, router } = renderRoute("/acme/app/staging/agent", {
      api,
    });
    const panel = await findByRole("complementary", { name: "Agent" });
    await waitFor(() => expect(router.state.location.pathname).toBe("/acme/app/staging"));
    expect(panel.hasAttribute("data-agent-wide")).toBe(false);
    await user.type(await findByLabelText("Message the agent"), "what changed this week?{Enter}");
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "agent.runs_create")?.input).toMatchObject({
        env_id: "env_staging",
        message: "what changed this week?",
        mode: "propose",
        model_mode: "smart",
      }),
    );
    await waitFor(() => expect(localStorage.getItem("ket:agent:run:env_staging")).toBe("agr_new"));
    expect(router.state.location.pathname).toBe("/acme/app/staging");
  });

  it("an old run URL opens the wide view on its tab; Collapse and navigating leave it", async () => {
    const { api } = agentApi(WAITING);
    const { findByRole, getByRole, user, router } = renderRoute(
      "/acme/app/staging/agent/agr_1/timeline",
      { api },
    );
    const panel = await findByRole("complementary", { name: "Agent" });
    await waitFor(() => expect(router.state.location.pathname).toBe("/acme/app/staging"));
    await waitFor(() => expect(panel.getAttribute("data-agent-wide")).toBe("true"));
    // the page is hidden: focus and the skip link go to the wide view
    await waitFor(() => expect(document.activeElement).toBe(panel));
    expect(getByRole("link", { name: "Skip to content", hidden: true }).getAttribute("href")).toBe(
      "#agent-wide",
    );
    expect(
      (await within(panel).findByRole("tab", { name: "Timeline" })).getAttribute("aria-selected"),
    ).toBe("true");
    expect(within(panel).getByRole("complementary", { name: "Run", hidden: true })).toBeTruthy();
    expect(await within(panel).findByRole("table", { name: "Run timeline" })).toBeTruthy();

    await user.click(within(panel).getByRole("tab", { name: "Audit" }));
    await waitFor(() => expect(called(api.calls, "audit.list", { actor_id: "agr_1" })).toBe(true));

    await user.click(within(panel).getByRole("button", { name: "Collapse" }));
    await waitFor(() => expect(panel.hasAttribute("data-agent-wide")).toBe(false));
    expect(within(panel).queryByRole("tab")).toBeNull();

    await user.click(within(panel).getByRole("button", { name: "Expand" }));
    await waitFor(() => expect(panel.getAttribute("data-agent-wide")).toBe("true"));
    await router.navigate({ to: "/acme/app/staging/flags" as "/" });
    await waitFor(() =>
      expect(getByRole("complementary", { name: "Agent" }).hasAttribute("data-agent-wide")).toBe(
        false,
      ),
    );
  });

  it("history searches on the server, narrows by status and to mine, and opens a run", async () => {
    const { api } = agentApi([], "completed");
    localStorage.setItem("ket:agent:open", "1");
    const { findByRole, user } = renderRoute("/acme/app/staging/flags", { api });
    const panel = await findByRole("complementary", { name: "Agent" });
    await user.click(within(panel).getByRole("button", { name: "History" }));
    const list = await findByRole("dialog", { name: "History" });
    const search = within(list).getByRole("combobox", { name: "Search conversations" });
    await waitFor(() => expect(document.activeElement).toBe(search));
    await user.type(search, "archive");
    await waitFor(() => expect(called(api.calls, "agent.runs_list", { q: "archive" })).toBe(true));
    await user.click(within(list).getByRole("button", { name: "Mine" }));
    await waitFor(() =>
      expect(called(api.calls, "agent.runs_list", { q: "archive", mine: true })).toBe(true),
    );
    await user.click(await within(list).findByRole("option", { name: /Archive checkout-v2/ }));
    expect(await within(panel).findByRole("heading", { name: "Archive checkout-v2" })).toBeTruthy();
    expect(localStorage.getItem("ket:agent:run:env_staging")).toBe("agr_1");
  });

  it("⌘J toggles the side panel", async () => {
    const { api } = agentApi([], "completed");
    const { findByRole, queryByRole } = renderRoute("/acme/app/staging/flags", { api });
    await findByRole("heading", { level: 1 });
    expect(queryByRole("complementary", { name: "Agent" })).toBeNull();
    fireEvent.keyDown(window, { key: "j", ctrlKey: true });
    expect(await findByRole("complementary", { name: "Agent" })).toBeTruthy();
    fireEvent.keyDown(window, { key: "j", ctrlKey: true });
    await waitFor(() => expect(queryByRole("complementary", { name: "Agent" })).toBeNull());
  });

  it("has no agent page in the nav", async () => {
    const { api } = agentApi([], "completed");
    const { findByRole, queryByRole } = renderRoute("/acme/app/staging/flags", { api });
    await findByRole("heading", { level: 1 });
    expect(queryByRole("link", { name: "Agent" })).toBeNull();
  });
});
