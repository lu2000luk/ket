// Milestone F flag and experiment screens against a mocked API: gradual rollouts and scheduled changes on the flag
// page, change requests, the experiments list, results and lifecycle.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { toastManager } from "@/components/ui/toast";
import { ApiError, type OpInput, type OpName } from "@/lib/api";
import type { Experiment } from "@/lib/experiments";
import type { EnvFlag } from "@/lib/flags";
import { me, mockApi, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const flag = (over: Partial<EnvFlag> = {}): EnvFlag => ({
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
  value_schema: null,
  enum_values: null,
  lifecycle: "temporary",
  owner_member_id: null,
  tags: [],
  expires_on: null,
  client_visible: true,
  archived_at: null,
  env_id: "env_staging",
  version: 3,
  enabled: true,
  off_variant: "off",
  default_serve: { variant: "off" },
  rules: [{ id: "r1", name: "Beta", expr: "true", rollout: 25_000, serve: "on" }],
  targets: {},
  prerequisites: [],
  bucket_by: "user",
  track_exposures: true,
  hook_enabled: false,
  allow_user_overrides: false,
  allow_script_control: false,
  locality: "local",
  updated_by: "mem_1",
  ...over,
});

const plan = (status = "active") => ({
  id: "rpl_1",
  key: "new-ui",
  rule_id: "r1",
  plan: { mode: "steps", steps: [{ rollout: 25_000 }, { rollout: 100_000 }] },
  guards: [],
  status,
  current_step: 0,
  next_at: "2099-01-01T00:00:00Z",
  stepped_at: null,
  applied_rollout: 25_000,
  halt_reason:
    status === "halted"
      ? { reason: "guard", action: "rollback", message: "crash_rate rose 14%" }
      : null,
  guards_checked_at: null,
  guard_results: null,
  schedule: [
    { step: 0, rollout: 25_000, applied: true, due_at: null },
    { step: 1, rollout: 100_000, applied: false, due_at: "2099-01-01T00:00:00Z" },
  ],
});

const experiment = (over: Partial<Experiment> = {}): Experiment => ({
  id: "exp_1",
  key: "checkout",
  name: "One-page checkout",
  hypothesis: null,
  flag_key: "new-ui",
  rule_id: "r1",
  layer_id: null,
  unit: "user",
  control_variant: "off",
  primary_metric_id: "met_1",
  secondary_metric_ids: [],
  guardrail_metric_ids: [],
  analysis: { engine: "frequentist", alpha: 0.05 },
  stop_on_guardrail: false,
  status: "running",
  frozen: { rollout: 100_000 },
  started_at: "2026-11-01T00:00:00Z",
  stopped_at: null,
  stop_reason: null,
  analyzed_at: null,
  decision: null,
  created_at: "2026-11-01T00:00:00Z",
  updated_at: "2026-11-01T00:00:00Z",
  ...over,
});

type Handlers = Partial<Record<OpName, (input: OpInput) => unknown>>;

function api(ops: Handlers = {}) {
  return mockApi({
    requests: signedIn(me()),
    ops: {
      "flags.get": () => flag(),
      "flags.list": () => ({ flags: [flag()], next: null }),
      "flags.stale_report": () => ({ flags: [] }),
      "flags.list_rollout_plans": () => ({ plans: [], next: null }),
      "flags.list_scheduled_changes": () => ({ scheduled_changes: [], next: null }),
      "experiments.list": () => ({ experiments: [], next: null }),
      "approval_requests.list": () => ({ approval_requests: [], next: null }),
      "metrics.list": () => ({
        metrics: [
          {
            id: "met_1",
            key: "purchase",
            name: "Purchase rate",
            description: null,
            kind: "conversion",
            definition: { event: "purchase" },
            direction: "increase",
          },
        ],
        next: null,
      }),
      ...ops,
    },
  });
}

const callsOf = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input as Record<string, unknown>);

describe("gradual rollouts and scheduled changes (05 §5)", () => {
  it("pauses an active rollout from the flag page", async () => {
    const a = api({
      "flags.list_rollout_plans": () => ({ plans: [plan()], next: null }),
      "flags.pause_rollout": () => plan("paused"),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    await user.click(await findByRole("button", { name: /Pause the rollout/ }));
    await waitFor(() => expect(callsOf(a, "flags.pause_rollout")).toHaveLength(1));
    expect(callsOf(a, "flags.pause_rollout")[0]).toMatchObject({ env_id: "env_staging" });
  });

  it("shows why a halted rollout stopped", async () => {
    const a = api({
      "flags.list_rollout_plans": () => ({ plans: [plan("halted")], next: null }),
    });
    const { findByText } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    expect(await findByText(/The rollout of .* halted/)).toBeTruthy();
  });

  it("says a resume in a protected env was sent for approval, not that it failed", async () => {
    const add = vi.spyOn(toastManager, "add");
    const a = api({
      "flags.list_rollout_plans": () => ({ plans: [plan("halted")], next: null }),
      "flags.resume_rollout": () => {
        throw new ApiError(409, "approval_required", "needs approval", {
          approval_request: { id: "apr_1" },
        });
      },
    });
    const { findAllByRole, user } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    await user.click((await findAllByRole("button", { name: "Resume" }))[0]);
    await waitFor(() =>
      expect(add).toHaveBeenCalledWith(
        expect.objectContaining({ type: "success", title: "Sent for approval" }),
      ),
    );
    expect(add).not.toHaveBeenCalledWith(expect.objectContaining({ type: "error" }));
    add.mockRestore();
  });

  it("asks before cancelling a rollout", async () => {
    const a = api({
      "flags.list_rollout_plans": () => ({ plans: [plan()], next: null }),
      "flags.cancel_rollout": () => plan("cancelled"),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    await user.click(await findByRole("button", { name: /Cancel the rollout/ }));
    const dialog = await findByRole("alertdialog");
    expect(callsOf(a, "flags.cancel_rollout")).toHaveLength(0);
    await user.click(within(dialog).getByRole("button", { name: "Cancel rollout" }));
    await waitFor(() => expect(callsOf(a, "flags.cancel_rollout")).toHaveLength(1));
  });

  it("cancels a scheduled change", async () => {
    const a = api({
      "flags.list_scheduled_changes": () => ({
        scheduled_changes: [
          {
            id: "sch_1",
            key: "new-ui",
            run_at: "2099-01-01T09:00:00Z",
            patch: { enabled: false },
            status: "pending",
            comment: null,
            created_by: "mem_1",
            applied_at: null,
            error: null,
          },
        ],
        next: null,
      }),
      "flags.cancel_scheduled_change": () => ({}),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    await user.click(await findByRole("button", { name: /Cancel the scheduled change/ }));
    const ask = await findByRole("alertdialog");
    expect(callsOf(a, "flags.cancel_scheduled_change")).toEqual([]);
    await user.click(within(ask).getByRole("button", { name: /Cancel change/ }));
    await waitFor(() =>
      expect(callsOf(a, "flags.cancel_scheduled_change")).toEqual([
        { env_id: "env_staging", id: "sch_1" },
      ]),
    );
  });
});

describe("change requests (/flags/$flagKey/approvals)", () => {
  it("lists a pending request and approves it", async () => {
    const req = {
      id: "apr_1",
      op: "flags.toggle",
      subject: "new-ui",
      params: { env_id: "env_staging", key: "new-ui", enabled: false },
      status: "pending",
      comment: "kill it",
      requested_by: "mem_2",
      requested_kind: "member",
      decided_by: null,
      decided_at: null,
      reason: null,
      error: null,
      expires_at: "2099-01-01T00:00:00Z",
      created_at: "2026-11-20T00:00:00Z",
    };
    const a = api({
      "approval_requests.list": () => ({ approval_requests: [req], next: null }),
      "approval_requests.approve": () => ({ ...req, status: "applied" }),
    });
    const { findByRole, findByText, user } = renderRoute(
      "/acme/app/staging/flags/new-ui/approvals",
      { api: a },
    );
    await user.click(await findByText("kill it"));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Approve and apply" }));
    await waitFor(() => expect(callsOf(a, "approval_requests.approve")).toHaveLength(1));
    expect(callsOf(a, "approval_requests.approve")[0]).toMatchObject({ id: "apr_1" });
  });
});

describe("change requests: own request", () => {
  it("offers the requester withdraw, never approve", async () => {
    const req = {
      id: "apr_2",
      op: "flags.update",
      subject: "new-ui",
      params: { env_id: "env_staging", key: "new-ui", enabled: false },
      status: "pending",
      comment: "mine",
      requested_by: "mem_1",
      requested_kind: "member",
      decided_by: null,
      decided_at: null,
      reason: null,
      error: null,
      expires_at: "2099-01-01T00:00:00Z",
      created_at: "2026-11-20T00:00:00Z",
    };
    const a = api({ "approval_requests.list": () => ({ approval_requests: [req], next: null }) });
    const { findByRole, findByText, user } = renderRoute(
      "/acme/app/staging/flags/new-ui/approvals",
      { api: a },
    );
    await user.click(await findByText("mine"));
    const dialog = await findByRole("dialog");
    expect(within(dialog).getByRole("button", { name: "Withdraw" })).toBeTruthy();
    expect(within(dialog).queryByRole("button", { name: "Approve and apply" })).toBeNull();
  });
});

describe("experiments (08 §2.5 /experiments)", () => {
  it("lists experiments with their status and metric, and filters by status", async () => {
    const a = api({
      "experiments.list": (i) => ({
        experiments: [
          experiment(),
          experiment({ id: "exp_2", key: "old", name: "Old test", status: "concluded" }),
        ].filter((e) => !i.status || e.status === i.status),
        next: null,
      }),
    });
    const { findByRole, router, user } = renderRoute("/acme/app/staging/experiments", { api: a });
    const table = await findByRole("table", { name: "Experiments" });
    expect(await within(table).findByText("One-page checkout")).toBeTruthy();
    expect((await within(table).findAllByText("Purchase rate")).length).toBe(2);
    await user.click(await findByRole("button", { name: /^Concluded/ }));
    await waitFor(() => expect(router.state.location.search).toEqual({ status: "concluded" }));
    await waitFor(() => expect(within(table).queryByText("One-page checkout")).toBeNull());
  });

  it("shows the readout and a metric table, and stops after confirming", async () => {
    const a = api({
      "experiments.get": () => experiment(),
      "experiments.results": () => ({
        results: [
          {
            computed_at: "2026-11-20T00:00:00Z",
            window_end: "2026-11-20T00:00:00Z",
            result: {
              control: "off",
              srm: { p: 0.5, ok: true, units: { off: 100, on: 100 } },
              metrics: [
                {
                  metric: "met_1",
                  key: "purchase",
                  role: "primary",
                  direction: "increase",
                  type: "binomial",
                  variants: [
                    { variant: "off", n: 100, mean: 0.1 },
                    {
                      variant: "on",
                      n: 100,
                      mean: 0.12,
                      effect: 0.2,
                      ci: [0.05, 0.35],
                      p: 0.01,
                      outcome: "win",
                    },
                  ],
                },
              ],
            },
          },
        ],
      }),
      "experiments.readout": () => ({
        verdict: "ship",
        recommended_variant: "on",
        shipped_variant: null,
        summary: "On wins.",
        computed_at: null,
        banners: [],
      }),
      "experiments.stop": () => experiment({ status: "stopped" }),
    });
    const { findByRole, findByText, user } = renderRoute("/acme/app/staging/experiments/checkout", {
      api: a,
    });
    expect(await findByText("Ship on")).toBeTruthy();
    const table = await findByRole("table", { name: /Purchase rate/ });
    expect(within(table).getByText("+20.00%")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Stop" }));
    const dialog = await findByRole("alertdialog");
    await user.click(within(dialog).getByRole("button", { name: "Stop" }));
    await waitFor(() => expect(callsOf(a, "experiments.stop")).toHaveLength(1));
  });
});

const policy = (over: Record<string, unknown> = {}) => ({
  id: "pol_1",
  key: "pricing",
  name: "Pricing personalization",
  status: "active",
  definition: {
    space: "engagement",
    candidates: [{ flag: "new-ui", variants: ["off", "on"] }],
    targets: [{ key: "buyer", weight: 1, kind: "conditioned", event: "purchase" }],
    delta_source: "observational",
    explore_bp: 1000,
    holdout_bp: 500,
  },
  preset: "balanced",
  experiment_id: null,
  current_model: null,
  fitted_at: null,
  assigned_model: null,
  assigned_at: null,
  halt_reason: null,
  created_at: "2026-11-01T00:00:00Z",
  updated_at: "2026-11-01T00:00:00Z",
  ...over,
});

describe("behavior policies (08 §2.5 /policies)", () => {
  it("lists policies with shares and the observational badge, and creates one", async () => {
    const a = api({
      "policies.list": () => ({ policies: [policy()], next: null }),
      "behavior_spaces.list": () => ({
        behavior_spaces: [{ id: "bsp_1", key: "engagement", name: "Engagement" }],
        next: null,
      }),
      "policies.create": (i) => policy({ key: i.key, name: i.name, status: "draft" }),
      "policies.get": () => policy({ key: "dark-mode", name: "Dark mode", status: "draft" }),
      "policies.models": () => ({ models: [], next: null }),
      "behavior_spaces.get": () => ({ dims: [] }),
    });
    const { findByRole, router, user } = renderRoute("/acme/app/staging/policies", { api: a });
    const table = await findByRole("table", { name: "Policies" });
    expect(await within(table).findByText("Pricing personalization")).toBeTruthy();
    expect(within(table).getByText("10% explore · 5% holdout")).toBeTruthy();
    expect(within(table).getByText("Observational")).toBeTruthy();

    await user.click(await findByRole("button", { name: "New policy" }));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByLabelText("Name"), "Dark mode");
    await user.click(within(sheet).getByRole("combobox", { name: "Behavior space" }));
    await user.click(await findByRole("option", { name: "Engagement" }));
    await user.click(within(sheet).getByRole("combobox", { name: "Candidate flag" }));
    await user.click(await findByRole("option", { name: "New UI" }));
    await user.click(within(sheet).getByRole("button", { name: "Create policy" }));
    await waitFor(() => expect(callsOf(a, "policies.create")).toHaveLength(1));
    expect(callsOf(a, "policies.create")[0]).toMatchObject({
      env_id: "env_staging",
      key: "dark-mode",
      definition: {
        space: "engagement",
        candidates: [{ flag: "new-ui", variants: ["off", "on"] }],
        preset: "balanced",
        delta_source: "randomized",
      },
    });
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/staging/policies/dark-mode"),
    );
  });

  it("halts an active policy after confirming and shows a halted one's reason", async () => {
    let halted = false;
    const a = api({
      "policies.get": () =>
        halted
          ? policy({ status: "halted", halt_reason: { reason: "manual", note: "refunds up" } })
          : policy(),
      "policies.results": () => ({
        status: "active",
        halt_reason: null,
        experiment_id: null,
        started_at: null,
        control: "holdout",
        arms: [
          { arm: "policy", share: 0.85 },
          { arm: "holdout", share: 0.15 },
        ],
        biased: true,
        badge: "possibly biased (observational)",
        readout: null,
        result: null,
      }),
      "policies.models": () => ({ models: [], next: null }),
      "behavior_spaces.get": () => ({ dims: [] }),
      "policies.halt": () => {
        halted = true;
        return policy({ status: "halted" });
      },
    });
    const { findByRole, findByText, user } = renderRoute("/acme/app/staging/policies/pricing", {
      api: a,
    });
    expect(await findByText("Policy arm")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Halt" }));
    const dialog = await findByRole("alertdialog");
    await user.click(within(dialog).getByRole("button", { name: "Halt" }));
    await waitFor(() =>
      expect(callsOf(a, "policies.halt")).toEqual([{ env_id: "env_staging", id: "pricing" }]),
    );
    expect(await findByText("Halted by hand")).toBeTruthy();
    expect(await findByText("refunds up")).toBeTruthy();
  });
});
