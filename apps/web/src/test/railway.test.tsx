// Instance settings → Railway (#575, 27 §24) against the mocked API: the connect dialog (check, capability list,
// connect, service picker) and the Scale flow (preview, refusals and warnings, apply, progress, rollback).
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

type Handler = (input: Record<string, unknown>) => unknown;

const admin = () =>
  me({
    orgs: [
      {
        ...org(
          "acme",
          [project("app", [env("production", "production"), env("staging", "staging")])],
          "owner",
        ),
        permissions: ["instance:admin", "projects:read"],
      },
    ],
  });

function api(ops: Partial<Record<OpName, Handler>>) {
  return mockApi({ requests: signedIn(admin()), ops });
}

const opCalls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.kind === "op" && c.name === name).map((c) => c.input);

const CONNECTION = {
  id: "int_railway",
  org_id: "org_acme",
  name: "Railway",
  status: "ok",
  token_kind: "project",
  token_set: true,
  edge_sync: "errors",
  project_id: "prj_rw",
  environment_id: "env_rw",
  services: ["svc_ket"],
  last_check_at: "2026-12-10T08:00:00Z",
  last_error: null,
  rate_limit: { limit: 1000, remaining: 820, reset_at: "2026-12-10T09:00:00Z", throttled: false },
};

const status = (connection: unknown = null) => ({
  detected: true,
  mode: "auto",
  bootstrap_token: false,
  railway: {
    project_id: "prj_rw",
    project_name: "shop",
    environment_id: "env_rw",
    environment_name: "production",
    service_id: "svc_ket",
    service_name: "ket",
    replica_id: "rep_1",
    region: "europe-west4-drams3a",
    tracing: false,
  },
  strategy: {
    configured: "auto",
    effective: "railway",
    node: "ket@a",
    peers: ["ket@b"],
    reason: null,
  },
  adaptations: [],
  preflight: [],
  connection,
  token_page_url: "https://railway.com/project/prj_rw/settings/tokens",
});

const CHECK = {
  kind: "project",
  project_id: "prj_rw",
  project_name: "shop",
  environment_id: "env_rw",
  projects_visible: 1,
  guidance: null,
  workspaces: [],
  can: {
    metrics: true,
    http_logs: true,
    traces: false,
    deployments: true,
    scale: true,
    usage: false,
  },
  rate_limit: null,
};

describe("connect dialog (/admin/railway)", () => {
  it("checks the token, lists what it can do, connects and tracks the picked services", async () => {
    let connected = false;
    const a = api({
      "railway.status": () => status(connected ? CONNECTION : null),
      "railway_oauth.get": () => ({
        configured: false,
        redirect_uri: "https://ket.example/oauth/railway/callback",
      }),
      "railway.token_check": () => CHECK,
      "railway.connect": () => {
        connected = true;
        return { connection: CONNECTION, check: CHECK };
      },
      "railway_services.list": () => ({
        reachable: true,
        services: [
          { service_id: "svc_ket", name: "ket", own: true, tracked: true },
          {
            service_id: "svc_api",
            name: "api",
            own: false,
            tracked: false,
            deployment_status: "SUCCESS",
          },
          { service_id: "svc_pg", name: "Postgres", own: false, tracked: false },
        ],
      }),
      "railway_services.track": (i) => ({ service_id: i.service_id, tracked: true }),
      "integrations.get": () => ({ id: "int_railway", kind: "railway", config: {} }),
      "railway_usage.get": () => ({ projects: [] }),
      "railway_settings.check": () => ({ checks: [] }),
      "railway_scale.get": () => ({ max_replicas: 50 }),
    });
    const r = renderRoute("/admin/railway", { api: a });
    const title = await r.findByText("Running on Railway");
    const banner = title.closest("[data-slot=railway-banner]") as HTMLElement;
    expect(within(banner).getByText(/shop · production · ket · 2 replicas/)).toBeTruthy();
    await r.user.click(within(banner).getByRole("button", { name: "Connect" }));

    const dialog = await r.findByRole("dialog");
    expect(within(dialog).getByText("Recommended")).toBeTruthy();
    await r.user.type(within(dialog).getByLabelText("API token"), "rw-token-1234567890");
    await r.user.click(within(dialog).getByRole("button", { name: "Check token" }));
    const caps = await within(dialog).findByRole("list", { name: "Check token" });
    expect(within(caps).getByText("Scale Ket's service")).toBeTruthy();
    expect(within(caps).getByText("Read traces").parentElement?.textContent).toContain("No");
    expect(opCalls(a, "railway.token_check")).toEqual([
      { org_id: "org_acme", token: "rw-token-1234567890" },
    ]);

    await r.user.click(within(dialog).getByRole("button", { name: "Connect" }));
    await waitFor(() =>
      expect(opCalls(a, "railway.connect")).toEqual([
        {
          org_id: "org_acme",
          token: "rw-token-1234567890",
          edge_sync: "errors",
          env_id: "env_production",
        },
      ]),
    );

    const picker = await r.findByRole("list", { name: "Track more services" });
    expect(within(picker).queryByText("ket")).toBeNull();
    await r.user.click(within(picker).getByRole("checkbox", { name: /api/ }));
    await r.user.click(await r.findByRole("button", { name: "Track 1" }));
    await waitFor(() =>
      expect(opCalls(a, "railway_services.track")).toEqual([
        { org_id: "org_acme", id: "int_railway", service_id: "svc_api", env_id: "env_production" },
      ]),
    );
  });

  it("shows a refused token inline and does not connect", async () => {
    const a = api({
      "railway.status": () => status(),
      "railway_oauth.get": () => ({ configured: false }),
      "railway.token_check": () => {
        throw Object.assign(new Error("The token was refused by Railway"), { status: 422 });
      },
    });
    const r = renderRoute("/admin/railway", { api: a });
    await r.user.click(await r.findByRole("button", { name: "Connect" }));
    const dialog = await r.findByRole("dialog");
    await r.user.type(within(dialog).getByLabelText("API token"), "bad-token-123");
    await r.user.click(within(dialog).getByRole("button", { name: "Check token" }));
    expect(await within(dialog).findByRole("alert")).toBeTruthy();
    expect(within(dialog).queryByRole("button", { name: "Connect" })).toBeNull();
    expect(opCalls(a, "railway.connect")).toEqual([]);
  });
});

describe("scale (/admin/railway/scale)", () => {
  const view = (over: Record<string, unknown> = {}) => ({
    service_id: "svc_ket",
    service_name: "ket",
    own: true,
    plan: "pro",
    max_replicas: 50,
    layout: { "europe-west4-drams3a": 2 },
    running: { "europe-west4-drams3a": 2 },
    regions: [
      { name: "europe-west4-drams3a", location: "Amsterdam, Netherlands" },
      { name: "us-west2", location: "California, USA" },
    ],
    settings: {
      draining_seconds: 30,
      overlap_seconds: 45,
      sleeping: false,
      volume: false,
      config_as_code: null,
    },
    in_flight: null,
    ...over,
  });

  it("previews, needs the warnings accepted, applies and shows the progress", async () => {
    let flight: unknown = null;
    const a = api({
      "railway.status": () => status(CONNECTION),
      "railway_services.list": () => ({
        services: [{ service_id: "svc_ket", name: "ket", own: true, tracked: true }],
      }),
      "railway_scale.get": () => view({ in_flight: flight }),
      "railway_scale.changes": () => ({ items: [] }),
      "railway_scale.preview": (i) => ({
        ok: true,
        path: "update",
        before: { "europe-west4-drams3a": 2 },
        after: i.layout,
        total: 3,
        max_replicas: 50,
        diff: [{ region: "us-west2", before: 0, after: 1, delta: 1 }],
        refusals: [],
        warnings: [
          { check: "far_region", region: "us-west2", message: "Far from the primary region" },
        ],
        placement: [{ region: "us-west2", replicas: 1, roles: ["edge"] }],
        cost: { approximate: true, delta_usd: 12.4, month_usd: 40.1 },
      }),
      "railway_scale.apply": (i) => {
        flight = {
          id: "rsc_1",
          state: "waiting",
          before: { "europe-west4-drams3a": 2 },
          after: i.layout,
          status: {
            running: { "europe-west4-drams3a": 2 },
            clustered: { "europe-west4-drams3a": 2 },
          },
        };
        return flight;
      },
    });
    const r = renderRoute("/admin/railway/scale", { api: a });
    await r.user.click(await r.findByRole("button", { name: "One more in California" }));
    const apply = r.getByRole("button", { name: "Apply" });
    expect(apply.hasAttribute("disabled")).toBe(true);

    await r.user.click(r.getByRole("button", { name: "Preview" }));
    expect(await r.findByText("Far from the primary region", { exact: false })).toBeTruthy();
    expect(r.getByText("+$12.40 / month (approx.)")).toBeTruthy();
    expect(opCalls(a, "railway_scale.preview")).toEqual([
      {
        org_id: "org_acme",
        layout: { "europe-west4-drams3a": 2, "us-west2": 1 },
        path: "update",
      },
    ]);
    expect(r.getByRole("button", { name: "Apply" }).hasAttribute("disabled")).toBe(true);
    await r.user.click(r.getByRole("checkbox", { name: "Apply with these warnings" }));
    await r.user.click(r.getByRole("button", { name: "Apply" }));
    await waitFor(() =>
      expect(opCalls(a, "railway_scale.apply")).toEqual([
        {
          org_id: "org_acme",
          layout: { "europe-west4-drams3a": 2, "us-west2": 1 },
          path: "update",
          accept_warnings: true,
        },
      ]),
    );
    const steps = await r.findByRole("list", { name: "Scaling" });
    expect(within(steps).getByText("2 of 3 running")).toBeTruthy();
    expect(
      within(steps).getByText("Replicas running").closest("li")?.getAttribute("aria-current"),
    ).toBe("step");
  });

  it("blocks apply on a refusal", async () => {
    const a = api({
      "railway.status": () => status(CONNECTION),
      "railway_services.list": () => ({ services: [] }),
      "railway_scale.get": () => view(),
      "railway_scale.changes": () => ({ items: [] }),
      "railway_scale.preview": (i) => ({
        ok: false,
        after: i.layout,
        diff: [],
        refusals: [{ check: "volume", message: "A service with a volume runs one replica" }],
        warnings: [],
        placement: [],
        cost: null,
      }),
    });
    const r = renderRoute("/admin/railway/scale", { api: a });
    await r.user.click(await r.findByRole("button", { name: "One more in Amsterdam" }));
    await r.user.click(r.getByRole("button", { name: "Preview" }));
    expect(await r.findByText("A service with a volume runs one replica")).toBeTruthy();
    expect(r.getByRole("button", { name: "Apply" }).hasAttribute("disabled")).toBe(true);
  });

  it("rolls back a finished change after confirming", async () => {
    const a = api({
      "railway.status": () => status(CONNECTION),
      "railway_services.list": () => ({ services: [] }),
      "railway_scale.get": () => view(),
      "railway_scale.changes": () => ({
        items: [
          {
            id: "rsc_9",
            state: "done",
            actor: "ada@acme.test",
            before: { "europe-west4-drams3a": 1 },
            after: { "europe-west4-drams3a": 2 },
            started_at: "2026-12-10T07:00:00Z",
          },
        ],
      }),
      "railway_scale.rollback": () => ({ id: "rsc_10", state: "pending" }),
    });
    const r = renderRoute("/admin/railway/scale", { api: a });
    const history = await r.findByRole("table", { name: "History" });
    expect(await within(history).findByText("Amsterdam 1 → Amsterdam 2")).toBeTruthy();
    await r.user.click(within(history).getByRole("button", { name: /^More actions/ }));
    await r.user.click(await r.findByRole("menuitem", { name: "Roll back" }));
    const dialog = await r.findByRole("alertdialog");
    expect(within(dialog).getByText(/Amsterdam 1/)).toBeTruthy();
    await r.user.click(within(dialog).getByRole("button", { name: "Roll back" }));
    await waitFor(() =>
      expect(opCalls(a, "railway_scale.rollback")).toEqual([{ org_id: "org_acme", id: "rsc_9" }]),
    );
  });
});

describe("autoscale (/admin/railway/autoscale)", () => {
  it("lists a rule without max at the server's cap of 64, not 1", async () => {
    const a = api({
      "railway.status": () => status(CONNECTION),
      "railway_scale.get": () => ({ layout: {}, regions: [] }),
      "railway_autoscale.list": () => ({
        items: [
          {
            name: "cpu",
            service_id: "svc_ket",
            enabled: true,
            kind: "metric",
            metric: "cpu",
            scale_out_above: 0.8,
            scale_in_below: 0.2,
            min: 2,
            max: null,
            step: 1,
          },
        ],
      }),
    });
    const r = renderRoute("/admin/railway/autoscale", { api: a });
    expect(await r.findByText("2–64 per region")).toBeTruthy();
  });
});
