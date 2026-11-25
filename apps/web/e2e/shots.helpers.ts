// Screenshot fixtures of the agent helpers (#174, 08 §13): the scratchpad's Agent tab after the agent wrote a
// scratch, saw it fail in the log and fixed it; the same with a pending "run with writes" card; the script editor's
// Agent tab with tests, a clean type check and a proposed version shown as a diff against the editor buffer.

import type { Fixture, Shot } from "./shots.manifest";
import { FILES, scriptOps } from "./shots.scripts";

const MIN = 60_000;
const t0 = Date.now() - 4 * MIN;
const iso = (ms: number) => new Date(ms).toISOString();
const untrusted = (op: string, v: unknown) =>
  `<untrusted source="${op}">${JSON.stringify(v)}</untrusted>`;

type Ev = [type: string, payload: Record<string, unknown>, afterMs: number];
const events = (list: Ev[]) =>
  list.map(([type, payload, ms], i) => ({ seq: i + 1, at: t0 + ms, type, payload }));

const run = (id: string, env: string, extra: Record<string, unknown>) => ({
  id,
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: env,
  member_id: "mem_1",
  kind: "chat",
  status: "completed",
  mode: "propose",
  plan_first: false,
  model_mode: "smart",
  model_alias: "ket.agent.smart",
  title: "Untitled",
  last_seq: 0,
  turns: 4,
  tool_calls: 4,
  input_tokens: 21_400,
  output_tokens: 1_120,
  cache_read_tokens: 14_200,
  cost_micros: 68_000,
  budget_micros: 2_000_000,
  shared: false,
  pending: null,
  error: null,
  inserted_at: iso(t0),
  updated_at: iso(t0 + 70_000),
  completed_at: iso(t0 + 70_000),
  ...extra,
});

const FIRST = `const { orders } = utils.scratchpad.args() as { orders: { currency: string; amount: number }[] };
const totals: Record<string, number> = {};
for (const o of orders) totals[o.currency] = (totals[o.currency] ?? 0) + o.amount;
return totals;
`;
const FIXED = `// args is the order list itself: [{ currency, amount }]
const orders = utils.scratchpad.args() as { currency: string; amount: number }[];
const totals: Record<string, number> = {};
for (const o of orders) totals[o.currency] = (totals[o.currency] ?? 0) + o.amount;
for (const c of Object.keys(totals)) totals[c] = Math.round(totals[c] * 100) / 100;
return totals;
`;
const ORDERS = [
  { currency: "EUR", amount: 10.25 },
  { currency: "USD", amount: 5 },
  { currency: "EUR", amount: 20.25 },
  { currency: "USD", amount: 7 },
];

const scratchCall = (id: string, source: string, ms: number, extra = {}): Ev => [
  "tool.start",
  {
    call_id: id,
    tool: "ops_call",
    input: { name: "scripts.scratch_run", input: { source, lang: "ts", args: ORDERS, ...extra } },
    turn: 1,
    risk: "read",
  },
  ms,
];
const ok = (id: string, op: string, v: unknown, ms: number, took = 40): Ev => [
  "tool.result",
  { call_id: id, ok: true, summary: `${op}: ok`, content: untrusted(op, v), ms: took },
  ms,
];
const streamCall = (id: string, runId: string, ms: number): Ev => [
  "tool.start",
  {
    call_id: id,
    tool: "ops_call",
    input: { name: "scripts.scratch_stream", input: { run_id: runId, wait_ms: 15000 } },
    turn: 2,
    risk: "read",
  },
  ms,
];

const PROMPT =
  "Write a scratch that totals the orders I pass as args per currency, rounded to cents, and run it with EUR 10.25, USD 5, EUR 20.25, USD 7.";

const SCRATCH_EVENTS = events([
  ["msg.user", { text: PROMPT, workspace: { kind: "scratch" } }, 0],
  ["run.status", { status: "running" }, 10],
  scratchCall("c1", FIRST, 4_000),
  ok(
    "c1",
    "scripts.scratch_run",
    { run_id: "inv_01jf3a", status: "running", read_only: true },
    4_100,
  ),
  streamCall("c2", "inv_01jf3a", 6_000),
  ok(
    "c2",
    "scripts.scratch_stream",
    {
      run_id: "inv_01jf3a",
      status: "error",
      done: true,
      events: [
        { id: 1, event: "error", data: { name: "TypeError", message: "orders is not iterable" } },
        { id: 2, event: "done", data: { status: "error", wall_ms: 38 } },
      ],
      next: 2,
    },
    6_400,
    410,
  ),
  [
    "text.done",
    {
      text: "The run failed: `orders is not iterable`. The args are the order list itself, not an object with `orders`. Fixing and running again.",
      turn: 3,
    },
    9_000,
  ],
  scratchCall("c3", FIXED, 9_100),
  ok(
    "c3",
    "scripts.scratch_run",
    { run_id: "inv_01jf3b", status: "running", read_only: true },
    9_200,
  ),
  streamCall("c4", "inv_01jf3b", 11_000),
  ok(
    "c4",
    "scripts.scratch_stream",
    {
      run_id: "inv_01jf3b",
      status: "ok",
      done: true,
      events: [
        { id: 1, event: "result", data: { value: { EUR: 30.5, USD: 12 } } },
        { id: 2, event: "done", data: { status: "ok", wall_ms: 41 } },
      ],
      next: 2,
    },
    11_300,
    380,
  ),
  [
    "text.done",
    {
      text: 'The scratch now sums the orders in `args` per currency and rounds each total to cents.\n\n- **First run** failed with `TypeError: orders is not iterable`: it destructured `orders` from the args, but the args are the order list itself.\n- **Second run** returned `{ "EUR": 30.5, "USD": 12 }`.\n\nIt only reads its args, so it ran read-only. Save it as a script to keep it.',
      turn: 5,
    },
    14_000,
  ],
  ["run.status", { status: "completed" }, 14_100],
]);

const WRITES_EVENTS = events([
  [
    "msg.user",
    {
      text: "Tag every user who paid in EUR this week with region=eu.",
      workspace: { kind: "scratch" },
    },
    0,
  ],
  ["run.status", { status: "running" }, 10],
  [
    "text.done",
    {
      text: "This changes user properties, so it needs writes: here is the run for you to approve.",
      turn: 1,
    },
    3_000,
  ],
  [
    "tool.start",
    {
      call_id: "w1",
      tool: "ops_call",
      input: {
        name: "scripts.scratch_run",
        input: {
          source: TAG_SOURCE(),
          lang: "ts",
          allow_writes: true,
        },
      },
      turn: 1,
      risk: "read",
    },
    3_100,
  ],
  [
    "proposal.created",
    {
      proposal: {
        proposal_id: "prp_w1",
        call_id: "w1",
        op: "scripts.scratch_run",
        input: { source: TAG_SOURCE(), lang: "ts", allow_writes: true, confirm: true },
        risk: "write",
        policy: "card",
        dry_run: null,
        undo: "none",
        status: "pending",
        expires_at: iso(Date.now() + 24 * 60 * MIN),
      },
    },
    3_200,
  ],
  ["run.status", { status: "awaiting_approval" }, 3_300],
]);

function TAG_SOURCE() {
  return `const insight = await utils.scratchpad.insight("ins_eur_payers_week");
const ids = (insight.result as unknown as { user_id: string }[]).map((r) => r.user_id);
for (const id of ids) {
  const user = await users.get(id);
  await user?.setProps({ region: "eu" });
}
return { tagged: ids.length };
`;
}

const scratchRuns = [
  run("agr_scratch", "env_staging", { title: "Totals per currency from args" }),
  run("agr_writes", "env_staging", {
    title: "Tag EUR payers with region=eu",
    status: "awaiting_approval",
    turns: 1,
    tool_calls: 1,
    cost_micros: 18_000,
    completed_at: null,
  }),
];

// --- the script editor ------------------------------------------------------------------------------------------

const NEW_INDEX = FILES["index.ts"].replace(
  `  const html = render("welcome", { name: String(userId), plan: "free" });`,
  `  // the plan the user picked at signup; the free plan when the event has none
  const plan = typeof ctx.event.props.plan === "string" ? ctx.event.props.plan : "free";
  const html = render("welcome", { name: String(userId), plan });`,
);

const EDITOR_EVENTS = events([
  [
    "msg.user",
    {
      text: "Use the plan from the signup event instead of always free, and test it on real signups.",
      workspace: { kind: "script" },
    },
    0,
  ],
  ["run.status", { status: "running" }, 10],
  [
    "tool.start",
    {
      call_id: "e1",
      tool: "scripts_test_cases",
      input: {
        script: "welcome-email",
        hook: "events.trigger:signup",
        cases: { source: "sample", n: 20 },
      },
      turn: 1,
      risk: "read",
    },
    2_000,
  ],
  ok(
    "e1",
    "scripts.test_cases",
    { version_id: "scv_01hw3k9x7d2", cases: 20, passed: 20, errored: 0, timed_out: 0 },
    9_000,
    6_900,
  ),
  [
    "tool.start",
    {
      call_id: "e2",
      tool: "scripts_typecheck",
      input: { files: { "index.ts": NEW_INDEX } },
      turn: 2,
      risk: "read",
    },
    11_000,
  ],
  ok(
    "e2",
    "scripts.typecheck",
    { ok: true, diagnostics: [], source_sha: "9f1c", ms: 74 },
    11_100,
    74,
  ),
  [
    "text.done",
    {
      text: "The deployed version passes all 20 sampled signups but always sends `free`. Here is the change: it reads `plan` from the event and falls back to free.",
      turn: 3,
    },
    13_000,
  ],
  [
    "tool.start",
    {
      call_id: "e3",
      tool: "script_versions_create",
      input: {
        script_id: "scr_1",
        files: { "index.ts": NEW_INDEX },
        message: "welcome email: the plan from the signup event",
      },
      turn: 3,
      risk: "write",
    },
    13_100,
  ],
  [
    "proposal.created",
    {
      proposal: {
        proposal_id: "prp_e3",
        call_id: "e3",
        op: "script_versions.create",
        input: {
          script_id: "scr_1",
          files: { "index.ts": NEW_INDEX },
          message: "welcome email: the plan from the signup event",
        },
        risk: "write",
        policy: "card",
        dry_run: null,
        undo: "none",
        status: "pending",
        expires_at: iso(Date.now() + 24 * 60 * MIN),
      },
    },
    13_200,
  ],
  ["run.status", { status: "awaiting_approval" }, 13_300],
]);

const editorRun = run("agr_editor", "env_production", {
  title: "Plan from the signup event",
  status: "awaiting_approval",
  turns: 3,
  tool_calls: 3,
  cost_micros: 41_000,
  completed_at: null,
});

const settings = {
  smart: {
    alias: "ket.agent.smart",
    source: "default",
    effort: "medium",
    available: true,
    upstream_model: "claude-opus-5-5",
  },
  fast: {
    alias: "ket.agent.fast",
    source: "default",
    effort: "low",
    available: true,
    upstream_model: "claude-sonnet-5-5",
  },
  small: {
    alias: "ket.agent.small",
    source: "default",
    effort: "low",
    available: true,
    upstream_model: "claude-haiku-5-5",
  },
};

const EVENTS: Record<string, ReturnType<typeof events>> = {
  agr_scratch: SCRATCH_EVENTS,
  agr_writes: WRITES_EVENTS,
  agr_editor: EDITOR_EVENTS,
};
const RUNS = [...scratchRuns, editorRun];

const helperOps: Record<string, Fixture> = {
  "agent.settings_get": settings,
  "agent.runs_get": (i: Record<string, unknown>) => RUNS.find((r) => r.id === i.run_id) ?? RUNS[0],
  "agent.events_list": (i: Record<string, unknown>) => {
    const r = RUNS.find((x) => x.id === i.run_id) ?? RUNS[0];
    const all = EVENTS[r.id] ?? [];
    const after = Number(i.after_seq ?? 0);
    const evs = all.filter((e) => e.seq > after);
    return { run: r, events: evs, last_seq: evs.length ? evs[evs.length - 1].seq : after };
  },
};

const STG = "/acme/app/staging/scratchpad";

export const HELPER_SHOTS: Shot[] = [
  {
    area: "helpers",
    name: "scratchpad-new",
    route: STG,
    ops: helperOps,
    storage: { "ket.scratchpad.side": "agent" },
    waitFor: "Let the agent write it",
  },
  {
    area: "helpers",
    name: "scratchpad-iterated",
    route: STG,
    ops: helperOps,
    storage: {
      "ket.scratchpad.side": "agent",
      "ket:agent:helper:env_staging:scratch": "agr_scratch",
      "ket.scratchpad.draft.env_staging": FIXED,
    },
    waitFor: "Second run",
  },
  {
    area: "helpers",
    name: "scratchpad-writes-card",
    route: STG,
    ops: helperOps,
    storage: {
      "ket.scratchpad.side": "agent",
      "ket:agent:helper:env_staging:scratch": "agr_writes",
      "ket.scratchpad.draft.env_staging": TAG_SOURCE(),
    },
    waitFor: "Run with writes",
  },
  {
    area: "helpers",
    name: "editor-diff",
    route: "/acme/app/production/scripts/welcome-email",
    ops: { ...scriptOps, ...helperOps },
    storage: {
      "ket.editor.side": "agent",
      "ket:agent:helper:env_production:script:scr_1": "agr_editor",
    },
    waitFor: "Accept into editor",
  },
  {
    area: "helpers",
    name: "editor-new",
    route: "/acme/app/production/scripts/welcome-email",
    ops: { ...scriptOps, ...helperOps },
    storage: { "ket.editor.side": "agent" },
    waitFor: "Change this script with the agent",
  },
];
