// Ops alerts screens against a mocked API client (12 §4.4): the condition summary and rule input helpers, the rules
// grid (enable switch, mute), the rule sheet's create input, the incidents tab with an open incident (ack), the
// settings tab clearing quiet hours, and the crash rule editor's integration action.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ruleInput } from "@/components/alerts/ops-alerts";
import { cleanRoutes, conditionText, formatValue } from "@/lib/ops-alerts";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const PERMS = ["alerts:read", "alerts:write", "integrations:read"];
const member = me({
  orgs: [
    {
      ...org("acme", [project("app", [env("production", "production")], PERMS)], "owner"),
      permissions: PERMS,
    },
  ],
});
const BASE = "/acme/app/production/alerts";
const SCOPE = { org_id: "org_acme", project_id: "prj_app", env_id: "env_production" };

const rule = {
  id: "alr_1",
  name: "Checkout errors",
  kind: "threshold" as const,
  metric: "script.error_rate",
  aggregation: "ratio",
  op: ">",
  threshold: 5,
  window_s: 300,
  for_s: 0,
  resolve_after: 2,
  no_data: "keep",
  filters: { script: "checkout-*" },
  group_by: ["script"],
  severity: "critical",
  routes: [
    { integration: "ops-ntfy", min_severity: "warning", notify_resolved: null, quiet_hours: null },
  ],
  repeat_interval_s: 14_400,
  enabled: true,
  muted_until: null,
  scope: "env",
};
const metric = {
  key: "script.error_rate",
  title: "Script error rate",
  kind: "threshold",
  source: "analytics",
  scope: "env",
  unit: "%",
  aggregations: ["ratio"],
  default: "ratio",
  filters: ["script", "hook"],
  group_by: ["script", "hook"],
};
const incident = {
  id: "inc_1",
  source: "ket_rule",
  rule_id: "alr_1",
  state: "firing",
  severity: "critical",
  title: "Checkout errors · script=checkout-v2",
  summary: "ratio script.error_rate = 8.3 % (> 5) over 5 min",
  labels: { script: "checkout-v2" },
  value: 8.3,
  flapping: false,
  acked_at: null,
  started_at: "2026-12-01T10:00:00Z",
};

const api = (ops: Record<string, (i: Record<string, unknown>) => unknown> = {}) =>
  mockApi({
    requests: signedIn(member),
    ops: {
      "alert_rules.list": () => ({ rules: [rule], next: null }),
      "alert_rules.metrics": () => ({ metrics: [metric] }),
      "alert_incidents.list": () => ({ incidents: [incident], next: null }),
      "alert_incidents.get": () => ({ ...incident, deliveries: [] }),
      "alert_settings.get": () => ({
        scope: "env",
        default_routes: [],
        quiet_hours: { from: "22:00", to: "07:00", tz: "Etc/UTC" },
        updated_at: "2026-12-01T10:00:00Z",
      }),
      "integrations.list": () => ({
        integrations: [{ name: "ops-ntfy", kind: "ntfy" }],
        next: null,
      }),
      ...ops,
    },
  });

const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input);

describe("ops alert helpers", () => {
  it("summarizes conditions and formats values in the metric's unit", () => {
    expect(conditionText(rule, metric)).toBe("Script error rate > 5 % over 5 min");
    expect(
      conditionText(
        { ...rule, metric: "script.duration", aggregation: "p95", threshold: 800, window_s: 3600 },
        { title: "Script duration", unit: "ms", aggregations: ["avg", "p95"] },
      ),
    ).toBe("p95 Script duration > 800 ms over 1 h");
    expect(conditionText({ ...rule, kind: "event" as const, metric: "export.failed" })).toBe(
      "on each export.failed",
    );
    expect(formatValue(null)).toBe("—");
    expect(formatValue(0.8, "ratio")).toBe("80 %");
  });

  it("splits comma filters into lists and drops empty routes", () => {
    const input = ruleInput({
      name: "r",
      kind: "threshold",
      metric: "script.duration",
      aggregation: "p95",
      op: ">",
      threshold: "500",
      window_s: 300,
      for_s: 0,
      resolve_after: 2,
      repeat_interval_s: 0,
      no_data: "keep",
      filters: [
        ["script", "checkout-*, welcome"],
        ["hook", "crash.report"],
        ["runtime", " "],
      ],
      group_by: [],
      severity: "warning",
      routes: [{ integration: "" }, { integration: "a", notify_resolved: null }],
      enabled: true,
    });
    expect(input.filters).toEqual({ script: ["checkout-*", "welcome"], hook: "crash.report" });
    expect(input.routes).toEqual([{ integration: "a" }]);
    expect(input).toMatchObject({ threshold: 500, op: ">" });
    expect(cleanRoutes([{ integration: "b", quiet_hours: null, min_severity: "error" }])).toEqual([
      { integration: "b", min_severity: "error" },
    ]);
  });
});

describe("/alerts", () => {
  it("lists rules and toggles one off", async () => {
    const a = api({ "alert_rules.update": (i) => ({ ...rule, ...i }) });
    const { findByRole, user } = renderRoute(BASE, { api: a });
    const table = await findByRole("table", { name: "Alert rules" });
    expect(await within(table).findByText("Script error rate > 5 % over 5 min")).toBeTruthy();
    expect(within(table).getByText("ops-ntfy")).toBeTruthy();
    await user.click(within(table).getByRole("switch", { name: "Enable Checkout errors" }));
    await waitFor(() =>
      expect(calls(a, "alert_rules.update")[0]).toEqual({ ...SCOPE, id: "alr_1", enabled: false }),
    );
  });

  it("deletes a rule from the row's actions menu", async () => {
    const a = api({ "alert_rules.delete": () => ({}) });
    const { findByRole, user } = renderRoute(BASE, { api: a });
    const table = await findByRole("table", { name: "Alert rules" });
    await user.click(
      await within(table).findByRole("button", { name: "Actions for Checkout errors" }),
    );
    await user.click(await findByRole("menuitem", { name: "Delete" }));
    const confirm = await findByRole("alertdialog");
    await user.click(within(confirm).getByRole("button", { name: "Delete" }));
    await waitFor(() =>
      expect(calls(a, "alert_rules.delete")[0]).toEqual({ ...SCOPE, id: "alr_1" }),
    );
  });

  it("creates a rule from the sheet", async () => {
    const a = api({ "alert_rules.create": () => rule });
    const { findByRole, user } = renderRoute(BASE, { api: a });
    await findByRole("table", { name: "Alert rules" });
    await user.click(await findByRole("button", { name: "New rule" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Name" }), "Errors");
    await user.type(within(dialog).getByRole("spinbutton", { name: /Threshold/ }), "3");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(calls(a, "alert_rules.create")[0]).toMatchObject({
        ...SCOPE,
        name: "Errors",
        metric: "script.error_rate",
        threshold: 3,
        routes: [],
        kind: "threshold",
      }),
    );
  });

  it("creates a custom event alert: count with property filters, and absence", async () => {
    const eventMetric = {
      key: "event.custom",
      title: "Custom event",
      kind: "threshold",
      source: "analytics",
      scope: "env",
      unit: "count",
      aggregations: ["count", "sum", "avg", "min", "max", "p95", "unique_users", "absence"],
      default: "count",
      filters: ["event", "property"],
      group_by: ["event"],
    };
    const a = api({
      "alert_rules.metrics": () => ({ metrics: [metric, eventMetric] }),
      "alert_rules.create": () => rule,
    });
    const { findByRole, user } = renderRoute(BASE, { api: a });
    await findByRole("table", { name: "Alert rules" });
    await user.click(await findByRole("button", { name: "New rule" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("combobox", { name: /^Metric/ }));
    await user.click(await findByRole("option", { name: /Custom event/ }));
    await user.type(within(dialog).getByRole("textbox", { name: "Event" }), "signup");
    await user.click(within(dialog).getByRole("button", { name: "Add filter" }));
    await user.type(within(dialog).getByRole("textbox", { name: "Property" }), "plan");
    await user.type(within(dialog).getByRole("textbox", { name: "Value" }), "pro");
    await user.type(within(dialog).getByRole("spinbutton", { name: /Threshold/ }), "10");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(calls(a, "alert_rules.create")[0]).toMatchObject({
        metric: "event.custom",
        aggregation: "count",
        filters: { event: "signup", "prop.plan": "pro" },
        threshold: 10,
      }),
    );
  });

  it("creates a node metric alert: the KRM metric, label filters and group-by from krm_series", async () => {
    const nodeMetric = {
      key: "krm.metric",
      title: "Node metric",
      kind: "threshold",
      source: "krm",
      scope: "env",
      unit: "",
      aggregations: ["avg", "min", "max", "p95", "last", "sum", "increase", "rate"],
      default: "avg",
      filters: ["metric", "monitor", "profile"],
      group_by: ["monitor"],
      any_label: true,
    };
    const a = api({
      "alert_rules.metrics": (i) => ({
        metrics: [metric, nodeMetric],
        ...(i.krm
          ? {
              krm: {
                metrics: ["system.cpu.utilization", "system.filesystem.utilization"],
                labels: [
                  { key: "monitor", values: ["db-1", "web-1"] },
                  ...(i.krm_metric === "system.filesystem.utilization"
                    ? [{ key: "mountpoint", values: ["/", "/data"] }]
                    : []),
                ],
              },
            }
          : {}),
      }),
      "alert_rules.create": () => rule,
    });
    const { findByRole, user } = renderRoute(BASE, { api: a });
    await findByRole("table", { name: "Alert rules" });
    await user.click(await findByRole("button", { name: "New rule" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("combobox", { name: /^Metric/ }));
    await user.click(await findByRole("option", { name: /Node metric/ }));
    await user.type(
      within(dialog).getByRole("combobox", { name: "Monitor metric" }),
      "system.filesystem.utilization",
    );
    await waitFor(() =>
      expect(calls(a, "alert_rules.metrics")).toContainEqual(
        expect.objectContaining({ krm: true, krm_metric: "system.filesystem.utilization" }),
      ),
    );
    // the label keys of the metric become filter keys and group-by options
    await user.click(within(dialog).getByRole("button", { name: "Add filter" }));
    await user.click(within(dialog).getByRole("combobox", { name: /^One incident per/ }));
    expect(await findByRole("option", { name: "mountpoint" })).toBeTruthy();
    await user.click(await findByRole("option", { name: "monitor" }));
    await user.keyboard("{Escape}");
    await user.type(within(dialog).getByRole("spinbutton", { name: /Threshold/ }), "0.9");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(calls(a, "alert_rules.create")[0]).toMatchObject({
        metric: "krm.metric",
        aggregation: "avg",
        filters: { metric: "system.filesystem.utilization" },
        group_by: ["monitor"],
        no_data: "alert",
        threshold: 0.9,
      }),
    );
    expect(
      conditionText(
        {
          ...rule,
          metric: "krm.metric",
          aggregation: "max",
          threshold: 0.9,
          filters: { metric: "system.filesystem.utilization" },
        },
        nodeMetric,
      ),
    ).toBe("max system.filesystem.utilization > 0.9 over 5 min");
    // monitor state metrics have no window: the delay is for_s
    const offline = { title: "Monitor offline", unit: "count", aggregations: ["count"] };
    expect(
      conditionText(
        { ...rule, metric: "krm.offline", aggregation: "count", threshold: 0, for_s: 120 },
        offline,
      ),
    ).toBe("Monitor offline > 0 for 2 min");
    expect(
      conditionText(
        { ...rule, metric: "krm.offline", aggregation: "count", threshold: 0 },
        offline,
      ),
    ).toBe("Monitor offline > 0");
  });

  it("an absence rule needs no threshold and sends < 1", () => {
    const input = ruleInput({
      name: "No signups",
      kind: "threshold",
      metric: "event.custom",
      aggregation: "absence",
      op: ">",
      threshold: "",
      window_s: 3600,
      for_s: 0,
      resolve_after: 2,
      repeat_interval_s: 0,
      no_data: "keep",
      filters: [
        ["event", "signup, beta"],
        ["property", "amount"],
        ["prop.", "x"],
      ],
      group_by: [],
      severity: "warning",
      routes: [],
      enabled: true,
    });
    expect(input).toMatchObject({ op: "<", threshold: 1, window_s: 3600 });
    // the event name is not split, the property only rides along with a numeric aggregation
    expect(input.filters).toEqual({ event: "signup, beta" });
  });

  it("opens an incident from the URL and acknowledges it", async () => {
    const a = api({
      "alert_incidents.ack": () => ({ ...incident, acked_at: "2026-12-01T10:05:00Z" }),
    });
    const { findByRole, user } = renderRoute(`${BASE}?tab=incidents&incident=inc_1`, { api: a });
    const dialog = await findByRole("dialog");
    expect(
      await within(dialog).findByText("ratio script.error_rate = 8.3 % (> 5) over 5 min"),
    ).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Acknowledge" }));
    await waitFor(() =>
      expect(calls(a, "alert_incidents.ack")[0]).toEqual({ ...SCOPE, id: "inc_1" }),
    );
  });

  it("turns quiet hours off in the settings tab", async () => {
    const a = api({ "alert_settings.update": (i) => i });
    const { findByRole, user } = renderRoute(`${BASE}?tab=settings`, { api: a });
    await user.click(await findByRole("switch", { name: "Quiet hours" }));
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(calls(a, "alert_settings.update")[0]).toEqual({
        ...SCOPE,
        default_routes: [],
        clear_quiet_hours: true,
      }),
    );
  });
});
