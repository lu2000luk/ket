// Integration screens against a mocked API client (12 §2.6): the org list grouped by category, the catalog and a
// create form rendered from a kind's JSON Schema (credentials sent apart from config), the detail page's test and
// inbound endpoint, the project page's env override and the per-project switch of an org install.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { filterKinds, statText } from "@/components/settings/integrations";
import { schemaFields, splitChanges, switchDefaults } from "@/components/settings/kind-schema";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const at = "2026-12-01T10:00:00Z";
const PERMS = ["integrations:read", "integrations:write", "integrations:admin"];

const member = me({
  orgs: [
    {
      ...org(
        "acme",
        [project("app", [env("production", "production"), env("staging", "staging")], PERMS)],
        "owner",
      ),
      permissions: PERMS,
    },
  ],
});

const webhookSchema = {
  type: "object",
  properties: {
    url: { type: "string", format: "uri", title: "Endpoint URL" },
    secret: { type: "string", writeOnly: true, title: "Signing secret" },
    retries: { type: "integer", minimum: 0, maximum: 5, title: "Retries" },
  },
  required: ["url"],
};

const kinds = [
  {
    kind: "webhook",
    title: "Webhook",
    category: "notifications",
    description: "A signed JSON POST to any HTTPS endpoint.",
    capabilities: ["notification_channel", "alert_sink"],
    config_schema: webhookSchema,
    inbound: null,
    testable: true,
    syncs: false,
    queries: false,
  },
  {
    kind: "grafana",
    title: "Grafana",
    category: "observability",
    description: "Alerts in, annotations out.",
    capabilities: ["alert_source", "annotation_sink"],
    config_schema: { type: "object", properties: {} },
    inbound: "grafana",
    testable: true,
    syncs: true,
    queries: false,
  },
];

const install = (over: Record<string, unknown> = {}) => ({
  id: "int_1",
  org_id: "org_acme",
  project_id: null,
  env_id: null,
  scope: "org",
  kind: "webhook",
  name: "ops-hook",
  provides: ["notification_channel"],
  config: { url: "https://hooks.example.com/ket" },
  credential_keys: ["secret"],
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
  ...over,
});

type Handler = (input: Record<string, unknown>) => unknown;
const apiWith = (ops: Partial<Record<OpName, Handler>>) =>
  mockApi({
    requests: signedIn(member),
    ops: {
      "integrations.kinds": () => ({ kinds }),
      "integration_runs.list": () => ({ runs: [], next: null }),
      ...ops,
    },
  });

describe("run stats", () => {
  it("reads known flags as words and keeps unknown keys raw", () => {
    expect(statText("sent", true)).toBe("Sent");
    expect(statText("rows", 1200)).toBe("rows=1,200");
  });
});

describe("schema forms", () => {
  it("shows a switch that is on by default as on", () => {
    const properties = {
      a: { type: "boolean", default: true },
      b: { type: "boolean", default: false },
      c: { type: "integer", default: 5 },
    };
    expect(switchDefaults({ properties })).toEqual({ a: true });
  });

  it("maps properties to fields and splits credentials from config", () => {
    const fields = schemaFields(webhookSchema, { set: ["secret"] });
    expect(fields.map((f) => [f.name, f.kind, !!f.required])).toEqual([
      ["url", "text", true],
      ["secret", "secret", false],
      ["retries", "number", false],
    ]);
    expect(schemaFields(webhookSchema, { partial: true }).some((f) => f.required)).toBe(false);
    expect(
      splitChanges(webhookSchema, { url: "https://a.example", secret: "s3", name: "x" }),
    ).toEqual({ name: "x", config: { url: "https://a.example" }, credentials: { secret: "s3" } });
    // the setting a create form starts with is behind its chip once the install exists
    const link = { properties: { link: { type: "string", writeOnly: true, "x-open": true } } };
    expect(schemaFields(link)[0]?.optional).toBe(false);
    expect(schemaFields(link, { set: [] })[0]?.optional).toBe(true);
    expect(filterKinds(kinds, "annot", null).map((k) => k.kind)).toEqual(["grafana"]);
    expect(filterKinds(kinds, "", "alert_sink").map((k) => k.kind)).toEqual(["webhook"]);
  });
});

describe("/:org/settings/integrations", () => {
  it("lists installs and creates one from the catalog", async () => {
    const api = apiWith({
      "integrations.list": () => ({ integrations: [install()], next: null }),
      "integrations.create": () => install({ id: "int_2", name: "deploys" }),
      "integrations.get": () => install({ id: "int_2", name: "deploys" }),
    });
    const r = renderRoute("/acme/settings/integrations", { api });
    const table = await r.findByRole("table", { name: "Integrations" });
    expect(await within(table).findByText("ops-hook")).toBeTruthy();
    // one category: no group header row
    expect(table.querySelector("[data-slot=grid-group]")).toBeNull();

    await r.user.click(r.getByRole("button", { name: "Add integration" }));
    const sheet = await r.findByRole("dialog");
    await r.user.type(within(sheet).getByRole("textbox", { name: "Search kinds" }), "webhook");
    await r.user.click(within(sheet).getByRole("button", { name: /Webhook/ }));
    const name = await within(sheet).findByRole("textbox", { name: /Name/ });
    await r.user.clear(name);
    await r.user.type(name, "deploys");
    await r.user.type(
      within(sheet).getByRole("textbox", { name: /Endpoint URL/ }),
      "https://a.example/x",
    );
    // an optional credential waits behind its chip
    await r.user.click(within(sheet).getByRole("button", { name: /Signing secret/ }));
    await r.user.type(await within(sheet).findByLabelText(/Signing secret/), "whsec_abc");
    await r.user.click(within(sheet).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(api.calls.some((c) => c.name === "integrations.create")).toBe(true));
    expect(api.calls.find((c) => c.name === "integrations.create")?.input).toEqual({
      org_id: "org_acme",
      kind: "webhook",
      name: "deploys",
      config: { url: "https://a.example/x" },
      credentials: { secret: "whsec_abc" },
    });
  });

  it("tests an install and shows its inbound endpoint", async () => {
    const api = apiWith({
      "integrations.get": () =>
        install({
          kind: "grafana",
          name: "grafana",
          provides: ["alert_source"],
          status: "failing",
          failures: 3,
          last_error: "HTTP 401",
          inbound: {
            whk_id: "whk_1",
            url: "/i/v1/hooks/whk_1",
            scheme: "grafana",
            signature_header: null,
            timestamp_header: "x-grafana-alerting-timestamp",
            previous_expires_at: null,
            deliveries: [
              {
                status: "received",
                reason: null,
                ip: "10.0.0.7",
                body_bytes: 812,
                inserted_at: at,
              },
            ],
          },
        }),
      "integrations.test": () => ({ ok: false, error: "HTTP 401", latency_ms: 85, details: {} }),
    });
    const r = renderRoute("/acme/settings/integrations/int_1", { api });
    expect(await r.findByRole("heading", { name: "grafana" })).toBeTruthy();
    expect(r.getAllByText("HTTP 401").length).toBeGreaterThan(0);
    expect(r.getByText("x-grafana-alerting-timestamp")).toBeTruthy();
    expect(await r.findByRole("table", { name: "Requests" })).toBeTruthy();
    await r.user.click(r.getByRole("button", { name: "Test connection" }));
    expect(await r.findByText("Test failed")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "integrations.test")?.input).toEqual({
      org_id: "org_acme",
      id: "int_1",
    });
  });
});

describe("/settings/integrations of a project", () => {
  it("saves an env override of a project install", async () => {
    const api = apiWith({
      "integrations.get": () =>
        install({ project_id: "prj_app", scope: "project", name: "alerts" }),
      "integrations.update": () => install({ project_id: "prj_app", scope: "project" }),
    });
    const r = renderRoute("/acme/app/staging/settings/integrations/int_1", { api });
    const section = (await r.findByRole("heading", { name: "Override in Staging" })).closest(
      "section",
    ) as HTMLElement;
    await r.user.click(within(section).getByRole("button", { name: /Endpoint URL/ }));
    await r.user.type(
      within(section).getByRole("textbox", { name: /Endpoint URL/ }),
      "https://staging.example.com",
    );
    await r.user.click(within(section).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "integrations.update")?.input).toEqual({
        org_id: "org_acme",
        project_id: "prj_app",
        env_id: "env_staging",
        id: "int_1",
        config: { url: "https://staging.example.com" },
      }),
    );
  });

  it("turns an org install off for the project", async () => {
    const api = apiWith({
      "integrations.get": () => install(),
      "integrations.update": () => install(),
    });
    const r = renderRoute("/acme/app/production/settings/integrations/int_1", { api });
    await r.user.click(await r.findByRole("switch", { name: /Off in this project/ }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "integrations.update")?.input).toEqual({
        org_id: "org_acme",
        project_id: "prj_app",
        id: "int_1",
        disabled: true,
      }),
    );
    expect(r.queryByRole("button", { name: "Delete" })).toBeNull();
  });
});
