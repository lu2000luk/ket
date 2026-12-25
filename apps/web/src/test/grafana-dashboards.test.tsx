// The Grafana dashboards section of a grafana install's page in a project env (26 §17) against a mocked API:
// the list with states, data source provisioning, per-dashboard sync and policy, the drift changes and generate
// with the product metrics.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const at = "2026-12-01T10:00:00Z";
const PERMS = ["integrations:read", "integrations:write", "integrations:admin"];
const ENV = "env_production";

const member = me({
  orgs: [
    {
      ...org("acme", [project("app", [env("production", "production")], PERMS)], "owner"),
      permissions: PERMS,
    },
  ],
});

const grafana = {
  id: "int_g",
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: null,
  scope: "project",
  kind: "grafana",
  name: "grafana",
  provides: ["alert_source", "annotation_sink", "dashboard_sink"],
  config: { url: "https://grafana.example.com" },
  credential_keys: ["token"],
  enabled: true,
  status: "ok",
  failures: 0,
  last_check_at: at,
  last_error: null,
  overridden_by: null,
  env_overrides: [],
  inbound: null,
  last_run: null,
  created_by: "mem_1",
  inserted_at: at,
  updated_at: at,
};

const dash = (key: string, over: Record<string, unknown> = {}) => ({
  id: `gfd_${key}`,
  integration_id: "int_g",
  env_id: ENV,
  key,
  title: `Ket · ${key}`,
  uid: `ket-3f2a9c1d0e-${key}`,
  folder_uid: "ket",
  url: `/d/ket-3f2a9c1d0e-${key}/x`,
  state: "synced",
  policy: "overwrite",
  last_pushed_version: 2,
  grafana_version: 2,
  last_pushed_at: at,
  checked_at: at,
  drift: null,
  last_error: null,
  created_by: "member:mem_1",
  inserted_at: at,
  updated_at: at,
  ...over,
});

const DASHBOARDS = [
  dash("fleet"),
  dash("node", {
    state: "drifted",
    policy: "copy",
    uid: "ket-3f2a9c1d0e-node-ket",
    drift: {
      resolution: "copied",
      pushed_version: 2,
      grafana_version: 3,
      original_uid: "ket-3f2a9c1d0e-node",
      detected_at: at,
      changes: [{ path: "refresh", ket: "10s", grafana: "1m" }],
    },
  }),
];

type Handler = (input: Record<string, unknown>) => unknown;
const apiWith = (ops: Partial<Record<OpName, Handler>> = {}) =>
  mockApi({
    requests: signedIn(member),
    ops: {
      "integrations.kinds": () => ({ kinds: [] }),
      "integration_runs.list": () => ({ runs: [], next: null }),
      "integrations.get": () => grafana,
      "grafana_dashboards.list": () => ({ dashboards: DASHBOARDS, next: null }),
      "grafana_dashboards.provision_datasources": () => ({
        datasources: [],
        key_id: "key_1",
        url: "x",
      }),
      "grafana_dashboards.sync": () => ({ results: [] }),
      "grafana_dashboards.update": (i) => dash("fleet", { policy: i.policy }),
      ...ops,
    },
  });

const section = async (r: ReturnType<typeof renderRoute>) =>
  (await r.findByRole("heading", { name: "Grafana dashboards" })).closest("section") as HTMLElement;

describe("Grafana dashboards", () => {
  it("lists them, provisions data sources, syncs one and shows the drift", async () => {
    const api = apiWith();
    const r = renderRoute("/acme/app/production/settings/integrations/int_g", { api });
    const s = await section(r);
    expect(await within(s).findByText("Ket · fleet")).toBeTruthy();
    expect(within(s).getByText("Edited in Grafana")).toBeTruthy();

    await r.user.click(within(s).getByRole("button", { name: "Provision data sources" }));
    await waitFor(() =>
      expect(
        api.calls.find((c) => c.name === "grafana_dashboards.provision_datasources")?.input,
      ).toEqual({
        env_id: ENV,
        integration: "grafana",
      }),
    );

    await r.user.click(within(s).getByRole("button", { name: "Actions for Ket · fleet" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Sync" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "grafana_dashboards.sync")?.input).toEqual({
        env_id: ENV,
        id: "gfd_fleet",
      }),
    );

    await r.user.click(within(s).getByRole("button", { name: "Actions for Ket · node" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Changes" }));
    const sheet = await r.findByRole("dialog");
    expect(within(sheet).getByText("refresh")).toBeTruthy();
    expect(within(sheet).getByText("1m")).toBeTruthy();
    expect(
      within(sheet).getByText(/the edit stays in ket-3f2a9c1d0e-node and Ket pushes a copy/),
    ).toBeTruthy();
  });

  it("generates with the missing product metrics", async () => {
    const api = apiWith({
      "grafana_dashboards.list": () => ({ dashboards: [], next: null }),
      "grafana_dashboards.preview": () => ({
        dashboards: [
          { key: "fleet", title: "Ket · Nodes: fleet", uid: "u1", exists: false, state: null },
          { key: "ai", title: "Ket · AI gateway", uid: "u2", exists: false, state: null },
        ],
        product_metrics: [
          { name: "ai_requests", family: "ket_ai_requests", exists: false, estimate: 201 },
          { name: "ai_cost", family: "ket_ai_cost_usd", exists: true, estimate: 201 },
        ],
        env_series: 0,
        env_cap: 20000,
      }),
      "grafana_dashboards.generate": () => ({
        created: 2,
        metrics_created: ["ai_requests"],
        results: [],
      }),
    });
    const r = renderRoute("/acme/app/production/settings/integrations/int_g", { api });
    const s = await section(r);
    expect(await within(s).findByText("No generated dashboards")).toBeTruthy();
    await r.user.click(within(s).getByRole("button", { name: "Generate dashboards" }));
    const sheet = await r.findByRole("dialog");
    expect(await within(sheet).findByText("Ket · AI gateway")).toBeTruthy();
    expect(within(sheet).getByText("ket_ai_requests")).toBeTruthy();
    await r.user.click(within(sheet).getByRole("button", { name: "Generate dashboards" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "grafana_dashboards.generate")?.input).toEqual({
        env_id: ENV,
        integration: "grafana",
        create_metrics: true,
      }),
    );
  });
});
