// Screenshot fixtures of the agent area (#111): a run waiting on three approval cards (Op preview, archive, a dry
// run's diff), a finished run with an applied (undoable) and a rejected card, the history, the timeline, the audit
// trail and the side panel over the flags page. Deterministic apart from "now".
import type { Fixture, Shot } from "./shots.manifest";

const MIN = 60_000;
const t0 = Date.now() - 6 * MIN;
const iso = (ms: number) => new Date(ms).toISOString();

const run = (id: string, extra: Record<string, unknown>) => ({
  id,
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: "env_staging",
  member_id: "mem_1",
  kind: "chat",
  status: "completed",
  mode: "propose",
  plan_first: false,
  model_mode: "smart",
  model_alias: "ket.agent.smart",
  title: "Untitled",
  last_seq: 0,
  turns: 3,
  tool_calls: 6,
  input_tokens: 48_210,
  output_tokens: 1_942,
  cache_read_tokens: 31_400,
  cost_micros: 214_000,
  budget_micros: 2_000_000,
  shared: false,
  pending: null,
  error: null,
  inserted_at: iso(t0),
  updated_at: iso(t0 + 2 * MIN),
  completed_at: null,
  ...extra,
});

type Ev = [type: string, payload: Record<string, unknown>, afterMs: number];
const events = (list: Ev[]) =>
  list.map(([type, payload, ms], i) => ({ seq: i + 1, at: t0 + ms, type, payload }));

const untrusted = (op: string, v: unknown) =>
  `<untrusted source="${op}">${JSON.stringify(v)}</untrusted>`;

const FLAGS_EVENTS = events([
  [
    "msg.user",
    {
      text: "Clean up the checkout flags: archive the ones fully rolled out for 30 days, and add a kill switch for the new payment provider.",
      page_context: { route: "/flags" },
    },
    0,
  ],
  ["run.status", { status: "running" }, 10],
  ["tool.start", { call_id: "c1", tool: "agent_plan", input: {}, turn: 1, risk: "read" }, 2_100],
  [
    "plan.updated",
    {
      items: [
        { id: "1", text: "Find the checkout flags and their rollout", status: "done" },
        { id: "2", text: "Check which served 100% in production for 30 days", status: "done" },
        { id: "3", text: "Archive checkout-v2", status: "doing" },
        { id: "4", text: "Create the payments-adyen-kill switch", status: "todo" },
        { id: "5", text: "Ramp new-pricing-page to 100% in staging", status: "todo" },
      ],
    },
    2_120,
  ],
  ["tool.result", { call_id: "c1", ok: true, summary: "plan updated", ms: 0, turn: 1 }, 2_130],
  [
    "usage",
    {
      input_tokens: 14_200,
      output_tokens: 310,
      cost_micros: 62_000,
      upstream_model: "claude-opus-5-5",
    },
    2_140,
  ],
  [
    "tool.start",
    { call_id: "c2", tool: "flags_list", input: { search: "checkout" }, turn: 2, risk: "read" },
    3_900,
  ],
  [
    "tool.result",
    {
      call_id: "c2",
      ok: true,
      summary: "flags.list: ok",
      ms: 42,
      turn: 2,
      content: untrusted("flags.list", {
        flags: [
          { key: "checkout-v2", enabled: true, rollout: 100, updated_at: "2026-10-12" },
          { key: "checkout-address-autocomplete", enabled: true, rollout: 100 },
          { key: "checkout-express-pay", enabled: true, rollout: 35 },
        ],
      }),
    },
    3_960,
  ],
  [
    "tool.start",
    { call_id: "c3", tool: "flags_get", input: { key: "checkout-v2" }, turn: 2, risk: "read" },
    4_000,
  ],
  [
    "tool.result",
    {
      call_id: "c3",
      ok: true,
      summary: "flags.get: ok",
      ms: 18,
      turn: 2,
      content: untrusted("flags.get", { key: "checkout-v2" }),
    },
    4_030,
  ],
  [
    "text.done",
    {
      block_id: "b3",
      turn: 3,
      text: "**checkout-v2** has served 100% in production since Oct 12 and no other flag lists it as a prerequisite, so archiving it is safe. `checkout-express-pay` is still at 35%, so I left it alone.\n\nI prepared three changes for you to review:",
    },
    9_800,
  ],
  [
    "tool.start",
    {
      call_id: "c4",
      tool: "ops_call",
      input: { name: "flags.archive", input: { key: "checkout-v2" } },
      turn: 3,
      risk: "write",
    },
    9_810,
  ],
  [
    "proposal.created",
    {
      turn: 3,
      proposal: {
        proposal_id: "prp_archive",
        call_id: "c4",
        op: "flags.archive",
        input: { key: "checkout-v2", project_id: "prj_app" },
        risk: "write",
        policy: "card",
        dry_run: null,
        undo: "inverse",
        status: "pending",
      },
    },
    9_820,
  ],
  [
    "tool.start",
    {
      call_id: "c5",
      tool: "flags_create",
      input: {
        key: "payments-adyen-kill",
        name: "Payments: Adyen kill switch",
        value_type: "boolean",
        lifecycle: "permanent",
      },
      turn: 3,
      risk: "write",
    },
    9_830,
  ],
  [
    "proposal.created",
    {
      turn: 3,
      proposal: {
        proposal_id: "prp_create",
        call_id: "c5",
        op: "flags.create",
        input: {
          key: "payments-adyen-kill",
          name: "Payments: Adyen kill switch",
          value_type: "boolean",
          lifecycle: "permanent",
          tags: ["payments", "kill-switch"],
        },
        risk: "write",
        policy: "card",
        dry_run: null,
        undo: "inverse",
        status: "pending",
      },
    },
    9_840,
  ],
  [
    "tool.start",
    {
      call_id: "c6",
      tool: "ops_call",
      input: { name: "flags.set_rollout_plan", input: { key: "new-pricing-page" } },
      turn: 3,
      risk: "write",
    },
    9_850,
  ],
  [
    "proposal.created",
    {
      turn: 3,
      proposal: {
        proposal_id: "prp_rollout",
        call_id: "c6",
        op: "flags.set_rollout_plan",
        input: { key: "new-pricing-page", env_id: "env_staging", steps: [50, 100] },
        risk: "write",
        policy: "card",
        dry_run: {
          changes: {
            "rollout.percent": [25, 100],
            "rollout.steps": [null, "50% now, 100% in 24 h if the error rate stays below 1%"],
            enabled: [false, true],
          },
        },
        undo: "none",
        status: "pending",
      },
    },
    9_860,
  ],
  [
    "usage",
    {
      input_tokens: 21_800,
      output_tokens: 1_204,
      cost_micros: 118_000,
      upstream_model: "claude-opus-5-5",
    },
    9_870,
  ],
  ["run.status", { status: "awaiting_approval" }, 9_880],
]);

const DONE_EVENTS = events([
  [
    "msg.user",
    { text: "Why did signups drop on Tuesday? Fix the funnel insight if it's wrong." },
    0,
  ],
  ["run.status", { status: "running" }, 10],
  [
    "tool.start",
    {
      call_id: "d1",
      tool: "insights_query",
      input: { kind: "trends", event: "signup_completed" },
      turn: 1,
      risk: "read",
    },
    1_800,
  ],
  [
    "tool.result",
    { call_id: "d1", ok: true, summary: "insights.query: ok", ms: 640, turn: 1 },
    2_440,
  ],
  [
    "tool.start",
    {
      call_id: "d2",
      tool: "events_list_definitions",
      input: { search: "signup" },
      turn: 1,
      risk: "read",
    },
    2_450,
  ],
  [
    "tool.result",
    {
      call_id: "d2",
      ok: false,
      summary: "rate_limited: too many requests, retry in 2 s",
      code: "rate_limited",
      ms: 3,
      turn: 1,
    },
    2_460,
  ],
  [
    "text.done",
    {
      block_id: "b2",
      turn: 2,
      text: "Signups fell **38%** on Tuesday (2,988 → 1,852) in production. The drop starts at 14:05 Rome time, exactly when release **2.41.0** reached 50% of iOS users, and only iOS is affected.\n\nThe funnel insight *Signup → first purchase* used the old event `signup_done`, which iOS stopped sending in 2.41.0. I proposed switching it to `signup_completed`.",
    },
    8_100,
  ],
  [
    "tool.start",
    { call_id: "d3", tool: "insights_update", input: { id: "ins_funnel" }, turn: 2, risk: "write" },
    8_110,
  ],
  [
    "proposal.created",
    {
      turn: 2,
      proposal: {
        proposal_id: "prp_ins",
        call_id: "d3",
        op: "insights.update",
        input: { id: "ins_funnel" },
        risk: "write",
        policy: "card",
        dry_run: {
          changes: [{ path: "query.steps[0].event", old: "signup_done", new: "signup_completed" }],
        },
        undo: "inverse",
        status: "pending",
      },
    },
    8_120,
  ],
  [
    "tool.start",
    {
      call_id: "d4",
      tool: "cohorts_delete",
      input: { id: "coh_tuesday" },
      turn: 2,
      risk: "destructive",
    },
    8_130,
  ],
  [
    "proposal.created",
    {
      turn: 2,
      proposal: {
        proposal_id: "prp_del",
        call_id: "d4",
        op: "cohorts.delete",
        input: { id: "coh_tuesday_signups_ios_temp" },
        risk: "destructive",
        policy: "card",
        dry_run: null,
        undo: "soft_delete",
        status: "pending",
      },
    },
    8_140,
  ],
  ["run.status", { status: "awaiting_approval" }, 8_150],
  [
    "proposal.resolved",
    {
      proposal_id: "prp_ins",
      call_id: "d3",
      status: "applied",
      summary: "insights.update: ok",
      ok: true,
      undo_available: true,
      ms: 51,
    },
    41_000,
  ],
  [
    "tool.result",
    { call_id: "d3", ok: true, summary: "insights.update: ok", ms: 51, turn: 2 },
    41_010,
  ],
  [
    "proposal.resolved",
    {
      proposal_id: "prp_del",
      call_id: "d4",
      status: "rejected",
      summary: "rejected",
      ok: false,
      undo_available: false,
      ms: 0,
    },
    44_000,
  ],
  ["tool.result", { call_id: "d4", ok: false, summary: "rejected", ms: 0, turn: 2 }, 44_010],
  ["run.status", { status: "running" }, 44_020],
  [
    "text.done",
    {
      block_id: "b3",
      turn: 3,
      text: "Done: the funnel now counts `signup_completed`, so Tuesday reads 2,941 signups, in line with the week. I kept the temporary cohort as you asked.",
    },
    49_500,
  ],
  ["run.status", { status: "completed" }, 49_510],
]);

const RUNS = [
  run("agr_flags", {
    title: "Clean up the checkout flags and add a kill switch for the new payment provider",
    status: "awaiting_approval",
    last_seq: FLAGS_EVENTS.length,
    cost_micros: 180_000,
    updated_at: iso(t0 + 10_000),
  }),
  run("agr_done", {
    title: "Why did signups drop on Tuesday?",
    status: "completed",
    last_seq: DONE_EVENTS.length,
    inserted_at: iso(t0 - 50 * MIN),
    updated_at: iso(t0 - 49 * MIN),
    completed_at: iso(t0 - 49 * MIN),
  }),
  run("agr_ask", {
    title: "Which flags changed in the last 7 days, and who changed them?",
    status: "completed",
    mode: "ask",
    model_mode: "fast",
    model_alias: "ket.agent.fast",
    cost_micros: 4_200,
    turns: 2,
    tool_calls: 2,
    inserted_at: iso(t0 - 3 * 60 * MIN),
    updated_at: iso(t0 - 3 * 60 * MIN),
  }),
  run("agr_long", {
    title:
      "Write a script that tags every crash from the 2.41.0 iOS build with its release channel and pages the on-call when the crash-free rate drops under 99.2% for more than ten minutes",
    status: "stopped_limit",
    tool_calls: 200,
    turns: 40,
    cost_micros: 1_980_000,
    error: { code: "stopped_limit", message: "tool call limit (200) reached" },
    inserted_at: iso(t0 - 26 * 60 * MIN),
    updated_at: iso(t0 - 25 * 60 * MIN),
  }),
  run("agr_fail", {
    title: "Draft the weekly digest",
    status: "failed",
    model_mode: "fast",
    model_alias: "ket.agent.fast",
    cost_micros: 0,
    turns: 0,
    tool_calls: 0,
    error: { code: "no_healthy_target", message: "no provider could serve ket.agent.fast" },
    inserted_at: iso(t0 - 3 * 24 * 60 * MIN),
    updated_at: iso(t0 - 3 * 24 * 60 * MIN),
  }),
];

const SQL_EVENTS = events([
  ["msg.user", { text: "Daily signups by platform for the last 30 days" }, 0],
  [
    "text.done",
    {
      text: "One row per day and platform, newest first:\n\n```sql\nSELECT toDate(timestamp) AS day,\n       properties.$os AS platform,\n       count() AS signups\nFROM events\nWHERE event = 'signup'\n  AND timestamp >= now() - INTERVAL 30 DAY\nGROUP BY day, platform\nORDER BY day DESC, signups DESC\n```",
    },
    4000,
  ],
]);
const SQL_RUN = run("agr_sql", {
  title: "Daily signups by platform",
  status: "completed",
  mode: "ask",
  last_seq: SQL_EVENTS.length,
  turns: 1,
  tool_calls: 0,
  cost_micros: 3_100,
});

const EVENTS: Record<string, ReturnType<typeof events>> = {
  agr_flags: FLAGS_EVENTS,
  agr_done: DONE_EVENTS,
};

const model = (mode: string, upstream: string) => ({
  alias: `ket.agent.${mode}`,
  source: "default",
  effort: mode === "smart" ? "medium" : "low",
  provider_id: "prv_anthropic",
  provider_slug: "anthropic",
  upstream_model: upstream,
  available: true,
  error: null,
});

const AUDIT = [
  [
    "insights.update",
    "agent",
    "agr_done",
    "insights",
    "ins_funnel",
    41,
    { "query.steps[0].event": ["signup_done", "signup_completed"], proposal: [null, "prp_ins"] },
  ],
  [
    "agent.proposals_decide",
    "member",
    "mem_1",
    "agent",
    "agr_done",
    41,
    { proposal_id: [null, "prp_ins"], decision: [null, "approve"] },
  ],
  [
    "agent.proposals_decide",
    "member",
    "mem_1",
    "agent",
    "agr_done",
    44,
    { proposal_id: [null, "prp_del"], decision: [null, "reject"] },
  ],
  [
    "agent.messages_send",
    "member",
    "mem_1",
    "agent",
    "agr_done",
    5,
    { run_id: [null, "agr_done"] },
  ],
  [
    "agent.runs_create",
    "member",
    "mem_1",
    "agent",
    "agr_done",
    0,
    { mode: [null, "propose"], model_mode: [null, "smart"] },
  ],
] as const;

export const agentOps: Record<string, Fixture> = {
  "agent.settings_get": {
    smart: model("smart", "claude-opus-5-5"),
    fast: model("fast", "claude-sonnet-5-5"),
    small: model("small", "claude-haiku-5-5"),
  },
  "agent.runs_list": (input: Record<string, unknown>) => ({
    runs: RUNS.filter((r) => !input.status || r.status === input.status),
    next: null,
  }),
  "agent.runs_get": (input: Record<string, unknown>) =>
    RUNS.find((r) => r.id === input.run_id) ?? RUNS[0],
  "agent.events_list": (input: Record<string, unknown>) => {
    const r = RUNS.find((x) => x.id === input.run_id) ?? RUNS[0];
    const all = EVENTS[r.id] ?? [];
    const after = Number(input.after_seq ?? 0);
    const evs = all.filter((e) => e.seq > after);
    return { run: r, events: evs, last_seq: evs.length ? evs[evs.length - 1].seq : after };
  },
  "audit.list": (input: Record<string, unknown>) => ({
    entries: AUDIT.filter(([, kind, actor, , res]) =>
      input.actor_id ? actor === input.actor_id && kind === "agent" : res === input.resource_id,
    ).map(([op, actor_kind, actor_id, resource_type, resource_id, s, changes], i) => ({
      id: `aud_${op}_${i}`,
      op,
      actor_kind,
      actor_id,
      on_behalf_of: actor_kind === "agent" ? "mem_1" : null,
      resource_type,
      resource_id,
      changes,
      at: iso(t0 - 50 * MIN + s * 1000),
    })),
    next: null,
  }),
};

const FLAGS = {
  "flags.list": {
    flags: [
      { key: "checkout-v2", name: "Checkout v2", enabled: true, value_type: "boolean" },
      { key: "checkout-express-pay", name: "Express pay", enabled: true, value_type: "boolean" },
      { key: "new-pricing-page", name: "New pricing page", enabled: false, value_type: "boolean" },
    ],
    next: null,
  },
};

// The agent has no page (owner item 3c): /agent opens the side panel, and the old run URLs open its wide view on
// that tab, over the overview (its widgets quiet: the wide view hides it).
const RUN_OPS: Record<string, Fixture> = {
  ...agentOps,
  "events.volume": { rows: [] },
  "ai_spend.query": { period: "day", timezone: "Europe/Rome", rows: [] },
  "issues.list": { issues: [], next: null },
};

export const AGENT_SHOTS: Shot[] = [
  {
    area: "agent",
    name: "run-approvals",
    route: "/acme/app/staging/agent/agr_flags",
    ops: RUN_OPS,
    waitFor: "Approve all",
  },
  {
    area: "agent",
    name: "run-done",
    route: "/acme/app/staging/agent/agr_done",
    ops: RUN_OPS,
    waitFor: "Undo",
  },
  {
    area: "agent",
    name: "run-timeline",
    route: "/acme/app/staging/agent/agr_flags/timeline",
    ops: RUN_OPS,
    waitFor: "Plan updated",
  },
  {
    area: "agent",
    name: "run-audit",
    route: "/acme/app/staging/agent/agr_done/audit",
    ops: RUN_OPS,
    waitFor: "agent.proposals_decide",
  },
  {
    area: "agent",
    name: "panel",
    route: "/acme/app/staging/flags",
    ops: { ...agentOps, ...FLAGS },
    storage: { "ket:agent:open": "1", "ket:agent:run:env_staging": "agr_flags" },
    waitFor: "Approve all",
  },
  {
    // the header's history: search, status, Mine, the runs newest first
    area: "agent",
    name: "panel-history",
    route: "/acme/app/staging/flags",
    ops: { ...agentOps, ...FLAGS },
    storage: { "ket:agent:open": "1", "ket:agent:run:env_staging": "agr_flags" },
    waitFor: "Approve all",
    clicks: ["History"],
  },
  {
    // "Create with agent" on the ad-hoc export editor: the reply's SQL replaced the editor, its diff open
    area: "agent",
    name: "panel-sql-insert",
    route: "/acme/app/staging/exports",
    ops: {
      ...agentOps,
      "export_destinations.list": { destinations: [], next: null },
      "exports.list_adhoc": { exports: [], next: null },
      "agent.events_list": () => ({
        run: SQL_RUN,
        events: SQL_EVENTS,
        last_seq: SQL_EVENTS.length,
      }),
    },
    storage: { "ket:agent:open": "1", "ket:agent:run:env_staging": "agr_sql" },
    waitFor: "Replace editor",
    play: async (page) => {
      await page.getByRole("button", { name: "Replace editor" }).click();
      await page.getByRole("button", { name: "Show changes" }).click();
    },
  },
  {
    area: "agent",
    name: "panel-new",
    route: "/acme/app/staging/insights",
    ops: { ...agentOps, "insights.list": { insights: [], next: null } },
    storage: { "ket:agent:open": "1" },
    waitFor: "New conversation",
  },
];

// --- "Changed by the agent" lines (quality pass, 07 §5.13) ----------------------------------------------------------

const CHANGE = {
  id: "aud_change",
  run_id: "agr_done",
  run_title: "Roll checkout-v2 out to half of the users and rename it",
  summary: "Changed name, rollout, rules",
  ops: ["flags.update", "flags.set_rules"],
  proposal_ids: ["prp_done_1"],
  changes: [
    { field: "name", before: "Checkout v2 (beta)", after: "Checkout v2" },
    { field: "rollout", before: 10, after: 50 },
    {
      field: "rules",
      before: [],
      after: [{ when: 'user.country == "IT"', serve: { variant: "on" } }],
    },
  ],
  first_at: iso(t0),
  at: iso(t0 + 2 * MIN),
};

const FLAG = {
  id: "flg_checkout",
  project_id: "prj_app",
  key: "checkout-v2",
  name: "Checkout v2",
  description: null,
  value_type: "boolean",
  variants: [
    { key: "off", value: false },
    { key: "on", value: true },
  ],
  lifecycle: "temporary",
  owner_member_id: null,
  tags: [],
  expires_on: null,
  client_visible: true,
  archived_at: null,
  updated_at: iso(t0 + 2 * MIN),
  env_id: "env_staging",
  version: 4,
  enabled: true,
  off_variant: "off",
  default_serve: { variant: "off" },
  rules: [],
  targets: {},
  prerequisites: [],
  bucket_by: "user",
  track_exposures: true,
  hook_enabled: false,
  allow_user_overrides: false,
  allow_script_control: false,
  locality: "local",
  updated_by: "mem_1",
};

const flagOps: Record<string, Fixture> = {
  ...FLAGS,
  "flags.get": FLAG,
  "cohorts.list": { cohorts: [], next: null },
  "agent.changes_get": { change: CHANGE },
};

export const AGENT_CHANGE_SHOTS: Shot[] = [
  {
    area: "agent-change",
    name: "flag",
    route: "/acme/app/staging/flags/checkout-v2",
    ops: flagOps,
    waitFor: "by the agent",
  },
  {
    area: "agent-change",
    name: "flag-open",
    route: "/acme/app/staging/flags/checkout-v2",
    ops: flagOps,
    waitFor: "by the agent",
    clicks: ["Show changes"],
  },
  {
    area: "agent-change",
    name: "settings",
    route: "/acme/app/staging/settings/general",
    ops: {
      "projects.get": { id: "prj_app", slug: "app", name: "Mobile app", timezone: "Europe/Rome" },
      "agent.changes_get": {
        change: {
          ...CHANGE,
          id: "aud_project",
          run_title: null,
          summary: "Changed timezone",
          ops: ["projects.update"],
          changes: [{ field: "timezone", before: "UTC", after: "Europe/Rome" }],
        },
      },
    },
    waitFor: "by the agent",
  },
];
