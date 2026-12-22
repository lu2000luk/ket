// Settings, compliance, webhook, export and instance admin pages (#104) against the mocked API client.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { changedFields, type FieldSpec, shortensRetention } from "@/components/settings/kit";
import type { SqlEditorProps } from "@/components/sql/sql-editor";
import type { OpName } from "@/lib/api";
import type { Me } from "@/lib/session";
import { env, forbidden, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

// Monaco needs a real browser: the SQL field's editor is a textarea speaking the same props
vi.mock("@/components/sql/sql-editor", () => ({
  default: (p: SqlEditorProps) => (
    <textarea
      aria-label={p.label}
      defaultValue={p.value}
      onChange={(e) => p.onChange(e.target.value)}
    />
  ),
}));

const ADMIN = [
  "projects:read",
  "projects:admin",
  "secrets:read",
  "secrets:reveal",
  "events:read",
  "events:write",
  "pipelines:read",
  "pipelines:write",
  "data:export",
  "compliance:read",
  "compliance:admin",
  "config:read",
  "config:write",
  "users:read",
  "users:write",
  "crashes:read",
  "crashes:admin",
  "scripts:read",
  "scripts:admin",
  "scripts:deploy",
  "connectors:read",
  "connectors:admin",
];

const envs = () => [env("production", "production"), env("staging", "staging")];

/** A project admin of acme/app; `orgPerms` are what the org role grants (owner: everything). */
function adminMe(perms = ADMIN, orgPerms: string[] = []): Me {
  return me({
    orgs: [{ ...org("acme", [project("app", envs(), perms)], "owner"), permissions: orgPerms }],
  });
}

type Handler = (input: Record<string, unknown>) => unknown;

function api(m: Me, ops: Partial<Record<OpName, Handler>> = {}) {
  return mockApi({ requests: signedIn(m), ops });
}

const opCalls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.kind === "op" && c.name === name).map((c) => c.input);

describe("changedFields (the settings form diff)", () => {
  const fields: FieldSpec[] = [
    { name: "name", label: "Name", kind: "text" },
    { name: "n", label: "N", kind: "number", nullable: true },
    { name: "hosts", label: "Hosts", kind: "lines" },
    { name: "map", label: "Map", kind: "json" },
    { name: "on", label: "On", kind: "bool" },
    { name: "secret", label: "Secret", kind: "secret" },
  ];
  const value = { name: "a", n: 3, hosts: null, map: { a: 1 }, on: false };

  it("sends only what changed, parsed per kind", () => {
    const r = changedFields(fields, value, {
      name: "a",
      n: "",
      hosts: " x.com \n\n*.y.com",
      map: '{"a": 1}',
      on: true,
      secret: "",
    });
    expect(r.errors).toEqual({});
    expect(r.changes).toEqual({ n: null, hosts: ["x.com", "*.y.com"], on: true });
  });

  it("sends a multi pick as an array, and nothing when the pick is unchanged", () => {
    const f: FieldSpec[] = [
      { name: "ch", label: "Channels", kind: "multi" },
      { name: "at", label: "At", kind: "time" },
    ];
    expect(
      changedFields(f, { ch: ["email"], at: "21:00" }, { ch: "email", at: "21:00" }).changes,
    ).toEqual({});
    expect(
      changedFields(f, { ch: ["email"], at: null }, { ch: "email\nslack", at: "08:30" }).changes,
    ).toEqual({
      ch: ["email", "slack"],
      at: "08:30",
    });
  });

  it("names fields that do not parse; a typed secret is sent", () => {
    const r = changedFields(fields, value, {
      name: "a",
      n: "abc",
      hosts: "",
      map: "{nope",
      on: false,
      secret: "s3cret",
    });
    expect(Object.keys(r.errors).sort()).toEqual(["map", "n"]);
    expect(r.changes).toEqual({ secret: "s3cret" });
  });
});

describe("form edge cases (#104 review)", () => {
  it("an emptied field that had a value is cleared with null; an empty required field is an error", () => {
    const fields: FieldSpec[] = [
      { name: "description", label: "D", kind: "text" },
      { name: "region", label: "R", kind: "text" },
      { name: "map", label: "M", kind: "json" },
      { name: "url", label: "U", kind: "text", required: true },
    ];
    const r = changedFields(
      fields,
      { description: "old", region: null, map: { a: 1 }, url: "https://x" },
      { description: "", region: "", map: "", url: "" },
    );
    expect(r.changes).toEqual({ description: null, map: null });
    expect(Object.keys(r.errors)).toEqual(["url"]);
  });

  it("shortening retention needs a confirm; lengthening does not", () => {
    expect(shortensRetention(90, 30)).toBe(true);
    expect(shortensRetention(null, 30)).toBe(true);
    expect(shortensRetention(30, 90)).toBe(false);
    expect(shortensRetention(30, undefined)).toBe(false);
  });

  it("a fractional sampling rate passes the browser's constraint check", async () => {
    const a = api(adminMe(), {
      "script_settings.get": () => ({ capture_ok_rate: 0.01 }),
      "script_egress.get": () => ({ block_private_network: true, allow_hosts: [], deny_hosts: [] }),
      "connector_settings.get": () => ({ model_queries: false }),
    });
    const { findByLabelText } = renderRoute("/acme/app/production/settings/automation", {
      api: a,
    });
    const input = (await findByLabelText("Successful invocation sampling")) as HTMLInputElement;
    expect(input.value).toBe("0.01");
    expect(input.getAttribute("step")).toBe("any");
    expect(input.checkValidity()).toBe(true);
  });
});

describe("project and environment settings", () => {
  it("saves only the changed project field through projects.update", async () => {
    const a = api(adminMe(), {
      "projects.get": () => ({ id: "prj_app", name: "App", slug: "app", timezone: "UTC" }),
      "projects.update": (i) => ({ id: "prj_app", slug: "app", timezone: "UTC", name: i.name }),
    });
    const { findByLabelText, findByRole, user } = renderRoute(
      "/acme/app/production/settings/general",
      {
        api: a,
      },
    );
    const name = await findByLabelText("Name");
    await user.clear(name);
    await user.type(name, "Shop");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(opCalls(a, "projects.update")).toEqual([{ project_id: "prj_app", name: "Shop" }]),
    );
  });

  it("a viewer sees the settings read-only", async () => {
    const a = api(adminMe(["projects:read", "events:read"]), {
      "ingest.get_settings": () => ({ store_ip: "none", bot_policy: "tag", strict_schema: false }),
      "ingest.list_warnings": () => ({ warnings: [] }),
    });
    const { findByText, queryByRole } = renderRoute("/acme/app/production/settings/ingest", {
      api: a,
    });
    expect(await findByText("No warnings.")).toBeTruthy();
    expect(queryByRole("button", { name: "Save" })).toBeNull();
    expect((await findByText("Strict schema")).closest("div")).toBeTruthy();
  });

  it("shows the primary analytics source only with an event import", async () => {
    const settings = () => ({
      store_ip: "none",
      bot_policy: "tag",
      primary_source: "sdk",
      strict_schema: false,
    });
    const a = api(adminMe(["projects:read", "events:read", "insights:read"]), {
      "ingest.get_settings": settings,
      "ingest.list_warnings": () => ({ warnings: [] }),
      "insights.sources": () => ({
        sources: [
          { source: "sdk", name: "Ket SDK", kind: null, aggregate_only: false, primary: true },
          { source: "import:umami", name: "Umami", kind: "umami", aggregate_only: false },
        ],
      }),
    });
    const { findByText } = renderRoute("/acme/app/production/settings/ingest", { api: a });
    expect(await findByText("Primary analytics source")).toBeTruthy();
  });

  it("hides the primary analytics source without an event import", async () => {
    const a = api(adminMe(["projects:read", "events:read", "insights:read"]), {
      "ingest.get_settings": () => ({
        store_ip: "none",
        bot_policy: "tag",
        primary_source: "sdk",
        strict_schema: false,
      }),
      "ingest.list_warnings": () => ({ warnings: [] }),
      "insights.sources": () => ({
        sources: [
          { source: "sdk", name: "Ket SDK", kind: null, aggregate_only: false, primary: true },
          { source: "all", name: "All sources", kind: null, aggregate_only: false },
        ],
      }),
    });
    const { findByText, queryByText } = renderRoute("/acme/app/production/settings/ingest", {
      api: a,
    });
    expect(await findByText("Strict schema")).toBeTruthy();
    expect(queryByText("Primary analytics source")).toBeNull();
  });

  it("opens an ingest warning's sample formatted in a sheet", async () => {
    const a = api(adminMe(["projects:read", "events:read"]), {
      "ingest.get_settings": () => ({ store_ip: "none", bot_policy: "tag", strict_schema: false }),
      "ingest.list_warnings": () => ({
        warnings: [
          {
            code: "unknown_event",
            event: "signup",
            count: 3,
            last_seen: "2026-11-30T10:00:00Z",
            sample: '{"uuid":"fc489eab","event":"signup"}',
          },
        ],
      }),
    });
    const r = renderRoute("/acme/app/production/settings/ingest", { api: a });
    expect(await r.findByText("Last 24 hours")).toBeTruthy();
    await r.user.click(await r.findByText("unknown_event"));
    expect((await r.findByRole("tree", { name: "Sample" })).textContent).toContain("fc489eab");
  });

  it("lists environments and links each to its settings", async () => {
    const a = api(adminMe(), {
      "environments.list": () => ({
        environments: [
          {
            id: "env_production",
            slug: "production",
            name: "Production",
            kind: "production",
            retention_days: 365,
          },
          {
            id: "env_staging",
            slug: "staging",
            name: "Staging",
            kind: "staging",
            retention_days: 30,
            identity_link_env_id: "env_production",
          },
        ],
        next: null,
      }),
    });
    const { findByRole } = renderRoute("/acme/app/production/settings/environments", { api: a });
    const table = await findByRole("table", { name: "Environments" });
    expect((await within(table).findByRole("link", { name: "Staging" })).getAttribute("href")).toBe(
      "/acme/app/production/settings/environments/env_staging",
    );
    // retention is a numeric column with the unit in its header
    expect(within(table).getByRole("columnheader", { name: /days/ })).toBeTruthy();
    expect(within(table).getByText("30")).toBeTruthy();
    // the identity link shows the linked environment's name
    expect(within(table).getAllByText("Production").length).toBeGreaterThan(1);
  });

  it("sets protection gates and rotates the identity secret after a confirm", async () => {
    const a = api(adminMe(), {
      "environments.get": () => ({
        id: "env_staging",
        slug: "staging",
        name: "Staging",
        kind: "staging",
        retention_days: 365,
        identity_link_env_id: null,
        require_approval: [],
      }),
      "environments.identity_get": () => ({
        id: "env_staging",
        require_verified_identity: true,
        secrets: [{ kid: "k1", created_at: "2026-11-01T00:00:00Z" }],
      }),
      "environments.protection_update": (i) => ({
        env_id: i.env_id,
        require_approval: i.require_approval,
      }),
      "environments.identity_rotate": () => ({
        kid: "k2",
        secret: "shh-new-secret",
        active_kids: ["k2", "k1"],
      }),
    });
    const { findByRole, findByText, user } = renderRoute(
      "/acme/app/production/settings/environments/env_staging",
      { api: a },
    );
    await user.click(
      await findByRole("checkbox", { name: "Script deploys need a second member's approval" }),
    );
    const protection = (
      await findByRole("checkbox", { name: "Script deploys need a second member's approval" })
    ).closest("section") as HTMLElement;
    await user.click(within(protection).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(opCalls(a, "environments.protection_update")).toEqual([
        { env_id: "env_staging", require_approval: ["scripts:deploy"] },
      ]),
    );

    await user.click(await findByRole("button", { name: "Rotate secret" }));
    expect(opCalls(a, "environments.identity_rotate")).toEqual([]);
    await user.click(
      within(await findByRole("alertdialog")).getByRole("button", { name: "Rotate secret" }),
    );
    expect(await findByText("shh-new-secret")).toBeTruthy();
  });

  it("a custom environment states its behaviour switches; the env page edits them", async () => {
    const a = api(adminMe(), {
      "environments.list": () => ({ environments: [], next: null }),
      "environments.create": (i) => ({ id: "env_qa", ...i }),
      "environments.get": () => ({
        id: "env_staging",
        slug: "staging",
        name: "Staging",
        kind: "staging",
        retention_days: 365,
        identity_link_env_id: null,
        require_approval: [],
        behaviour: {
          confirm_changes: false,
          production_warnings: false,
          agent_auto_mode: true,
          deploy_elsewhere_first: false,
          bridge_read_only: false,
          lock_secret_redaction: false,
        },
      }),
      "environments.update": (i) => i,
      "environments.identity_get": () => ({ id: "env_staging", secrets: [] }),
    });
    const list = renderRoute("/acme/app/production/settings/environments", { api: a });
    await list.user.click(await list.findByRole("button", { name: "Create environment" }));
    const sheet = await list.findByRole("dialog");
    expect(within(sheet).queryByRole("switch", { name: /Ask for confirmation/ })).toBeNull();
    await list.user.type(within(sheet).getByRole("textbox", { name: "Name" }), "QA");
    await list.user.click(within(sheet).getByRole("combobox", { name: "Kind" }));
    await list.user.click(await list.findByRole("option", { name: "Custom" }));
    await list.user.click(within(sheet).getByRole("switch", { name: /Ask for confirmation/ }));
    await list.user.click(within(sheet).getByRole("button", { name: "Create" }));
    await waitFor(() =>
      expect(opCalls(a, "environments.create")).toEqual([
        {
          project_id: "prj_app",
          kind: "custom",
          name: "QA",
          slug: "qa",
          behaviour: {
            confirm_changes: true,
            production_warnings: false,
            agent_auto_mode: true,
            deploy_elsewhere_first: false,
            bridge_read_only: false,
            lock_secret_redaction: false,
          },
        },
      ]),
    );
    list.unmount();

    const page = renderRoute("/acme/app/production/settings/environments/env_staging", { api: a });
    const read = await page.findByRole("switch", { name: /Read-only dev bridge/ });
    await page.user.click(read);
    await page.user.click(
      within(read.closest("section") as HTMLElement).getByRole("button", { name: "Save" }),
    );
    await waitFor(() =>
      expect(opCalls(a, "environments.update")).toEqual([
        { env_id: "env_staging", behaviour: { bridge_read_only: true } },
      ]),
    );
  });

  it("an unknown environment id is not found", async () => {
    const { findByText } = renderRoute("/acme/app/production/settings/environments/env_nope", {
      api: api(adminMe()),
    });
    expect(await findByText("Page not found")).toBeTruthy();
  });

  it("consent: a 403 is an inline no-access state", async () => {
    const { findByText } = renderRoute("/acme/app/production/compliance/consent", {
      api: api(adminMe(), { "consent_configs.get": forbidden }),
    });
    expect(await findByText("No access")).toBeTruthy();
  });
});

describe("webhooks", () => {
  const endpoint = {
    id: "whk_1",
    org_id: "org_acme",
    env_id: "env_production",
    url: "https://example.com/hook",
    events: ["flag.updated"],
    enabled: true,
  };

  it("lists outgoing and incoming endpoints; a new endpoint shows its secret once", async () => {
    const a = api(adminMe(), {
      "webhooks.list": () => ({ endpoints: [endpoint], next: null }),
      "webhooks.event_types": () => ({
        event_types: [{ type: "flag.updated", subscribable: true, description: "A flag changed." }],
      }),
      "incoming_webhooks.list": () => ({
        endpoints: [
          {
            id: "whk_in",
            name: "Stripe",
            scheme: "stripe",
            url: "https://ket/i/hook",
            enabled: true,
          },
        ],
        next: null,
      }),
      "webhooks.create": (i) => ({ ...endpoint, id: "whk_2", url: i.url, secret: "whsec_once" }),
    });
    const { findByRole, findByText, user } = renderRoute("/acme/app/production/webhooks", {
      api: a,
    });
    expect(
      (
        await within(await findByRole("table", { name: "Outgoing" })).findByRole("link", {
          name: "https://example.com/hook",
        })
      ).getAttribute("href"),
    ).toBe("/acme/app/production/webhooks/whk_1");
    expect(
      await within(await findByRole("table", { name: "Incoming" })).findByRole("link", {
        name: "Stripe",
      }),
    ).toBeTruthy();

    await user.click(await findByRole("button", { name: "Add endpoint" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("combobox", { name: "Events" }));
    await user.click(await findByRole("option", { name: /flag\.updated/ }));
    await user.keyboard("{Escape}");
    await user.type(within(dialog).getByLabelText("URL"), "https://new.example.com");
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    expect(await findByText("whsec_once")).toBeTruthy();
    expect(opCalls(a, "webhooks.create")).toEqual([
      {
        org_id: "org_acme",
        env_id: "env_production",
        events: ["flag.updated"],
        url: "https://new.example.com",
      },
    ]);
  });

  it("an endpoint's delivery log redelivers one delivery", async () => {
    const a = api(adminMe(), {
      "webhooks.get": () => endpoint,
      "webhooks.event_types": () => ({ event_types: [] }),
      "webhooks.deliveries": () => ({
        deliveries: [
          {
            id: "wdl_1",
            type: "flag.updated",
            status: "failed",
            response_status: 500,
            attempts: 3,
          },
        ],
        next: null,
      }),
      "webhooks.redeliver": () => ({ id: "wdl_2", status: "pending" }),
    });
    const { findByRole, user } = renderRoute("/acme/app/production/webhooks/whk_1", { api: a });
    const log = await findByRole("table", { name: "Delivery log" });
    expect(await within(log).findByText("failed")).toBeTruthy();
    await user.click(within(log).getByRole("button", { name: "Redeliver wdl_1" }));
    await waitFor(() =>
      expect(opCalls(a, "webhooks.redeliver")).toEqual([
        { org_id: "org_acme", env_id: "env_production", id: "whk_1", delivery_id: "wdl_1" },
      ]),
    );
  });

  it("org webhooks call the Ops without env_id", async () => {
    const a = api(adminMe(ADMIN, ["pipelines:read", "pipelines:write", "projects:read"]), {
      "webhooks.list": () => ({ endpoints: [], next: null }),
      "webhooks.event_types": () => ({ event_types: [] }),
    });
    const { findByText } = renderRoute("/acme/settings/webhooks", { api: a });
    expect(await findByText("No endpoints yet.")).toBeTruthy();
    expect(opCalls(a, "webhooks.list")).toEqual([{ org_id: "org_acme", limit: 200 }]);
  });
});

describe("exports", () => {
  it("lists destinations and runs an ad-hoc SQL export", async () => {
    const a = api(adminMe(), {
      "export_destinations.list": () => ({
        destinations: [
          {
            id: "whk_d",
            kind: "s3",
            url: "https://b.s3.amazonaws.com/ket",
            interval: "hour",
            format: "parquet",
            tables: ["events"],
            enabled: false,
          },
        ],
        next: null,
      }),
      "exports.list_adhoc": () => ({ exports: [], next: null }),
      "exports.create": () => ({ id: "exr_1", status: "pending" }),
    });
    const { findByRole, findByLabelText, user } = renderRoute("/acme/app/production/exports", {
      api: a,
    });
    const table = await findByRole("table", { name: "Destinations" });
    expect(await within(table).findByText("Paused")).toBeTruthy();
    await user.type(await findByLabelText("SQL"), "SELECT 1");
    await user.click(await findByRole("button", { name: "Run export" }));
    await waitFor(() =>
      expect(opCalls(a, "exports.create")).toEqual([
        { env_id: "env_production", format: "csv", source: { kind: "sql", query: "SELECT 1" } },
      ]),
    );
  });
});

describe("members", () => {
  const grace = {
    id: "mem_2",
    email: "grace@example.com",
    name: "Grace Hopper",
    role: "member",
    disabled: false,
    grants: [{ project_id: "prj_app", role: "analyst" }],
    created_at: "2026-10-01T00:00:00Z",
  };

  it("filters members, edits org and project roles in a sheet and removes a member", async () => {
    const a = api(
      adminMe(ADMIN, ["members:read", "members:write", "members:delete", "projects:read"]),
      {
        // the server's q (search reaches members past the loaded pages)
        "members.list": (i) => {
          const members = [
            {
              ...grace,
              id: "mem_1",
              email: "ada@example.com",
              name: "Ada",
              role: "owner",
              grants: [],
            },
            grace,
          ].filter(
            (m) => !i.q || `${m.name} ${m.email}`.toLowerCase().includes(String(i.q).toLowerCase()),
          );
          return { members, next: null, total: members.length };
        },
        "members.update": (i) => ({ ...grace, role: i.role ?? grace.role }),
        "members.remove": (i) => ({ member_id: i.member_id, removed: true }),
      },
    );
    const { findByRole, user } = renderRoute("/acme/settings/members", { api: a });
    const table = await findByRole("table", { name: "Members" });
    expect(await within(table).findByText("APP · Analyst")).toBeTruthy();

    // the search narrows the rows (URL-synced)
    await user.type(await findByRole("textbox", { name: "Search members" }), "grace");
    await waitFor(() => expect(within(table).queryByText("Ada")).toBeNull());

    await user.click(await findByRole("button", { name: "Actions for Grace Hopper" }));
    await user.click(await findByRole("menuitem", { name: "Edit roles" }));
    const sheet = await findByRole("dialog");
    await user.click(within(sheet).getByRole("combobox", { name: "Org role" }));
    await user.click(await findByRole("option", { name: "Admin" }));
    await user.click(within(sheet).getByRole("combobox", { name: "Role in APP" }));
    await user.click(await findByRole("option", { name: "Developer" }));
    await user.click(within(sheet).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(opCalls(a, "members.update")).toEqual([
        {
          org_id: "org_acme",
          member_id: "mem_2",
          role: "admin",
          grants: [{ project_id: "prj_app", role: "developer" }],
        },
      ]),
    );

    await user.click(await findByRole("button", { name: "Actions for Grace Hopper" }));
    await user.click(await findByRole("menuitem", { name: "Remove from organization" }));
    await user.click(
      within(await findByRole("alertdialog")).getByRole("button", {
        name: "Remove from organization",
      }),
    );
    await waitFor(() =>
      expect(opCalls(a, "members.remove")).toEqual([{ org_id: "org_acme", member_id: "mem_2" }]),
    );
  });

  it("an admin cannot edit an owner nor offer the owner role", async () => {
    const admin = me({
      orgs: [
        {
          ...org("acme", [project("app", envs(), ADMIN)], "admin"),
          permissions: ["members:read", "members:write", "members:delete"],
        },
      ],
    });
    const a = api(admin, {
      "members.list": () => ({
        members: [{ ...grace, id: "mem_3", name: "Olive", role: "owner" }, grace],
        next: null,
      }),
    });
    const { findByRole, queryByRole, user } = renderRoute("/acme/settings/members", { api: a });
    await user.click(await findByRole("button", { name: "Actions for Olive" }));
    const item = await findByRole("menuitem", { name: /Only an owner can change an owner/ });
    expect(item.getAttribute("aria-disabled")).toBe("true");
    expect(queryByRole("menuitem", { name: "Remove from organization" })).toBeNull();
    await user.keyboard("{Escape}");

    await user.click(await findByRole("button", { name: "Actions for Grace Hopper" }));
    await user.click(await findByRole("menuitem", { name: "Edit roles" }));
    const sheet = await findByRole("dialog");
    await user.click(within(sheet).getByRole("combobox", { name: "Org role" }));
    expect(await findByRole("option", { name: "Admin" })).toBeTruthy();
    expect(queryByRole("option", { name: "Owner" })).toBeNull();
  });

  it("shows no row actions without members:write", async () => {
    const a = api(adminMe(ADMIN, ["members:read"]), {
      "members.list": () => ({ members: [grace], next: null }),
    });
    const { findByRole, queryByRole } = renderRoute("/acme/settings/members", { api: a });
    expect(await within(await findByRole("table", { name: "Members" })).findByText("Grace Hopper"));
    expect(queryByRole("button", { name: "Actions for Grace Hopper" })).toBeNull();
  });
});

describe("org settings", () => {
  it("renames the org and lists members with their roles", async () => {
    const a = api(adminMe(ADMIN, ["projects:read", "projects:admin", "members:read"]), {
      "orgs.get": () => ({ id: "org_acme", slug: "acme", name: "Acme Inc" }),
      "orgs.update": (i) => ({ id: "org_acme", slug: "acme", name: i.name }),
      "members.list": () => ({
        members: [
          {
            id: "mem_1",
            email: "ada@example.com",
            name: "Ada",
            role: "owner",
            disabled: false,
            grants: [{ project_id: "prj_app", role: "developer" }],
          },
        ],
        next: null,
      }),
    });
    const { findByLabelText, findByRole, user, unmount } = renderRoute("/acme/settings/general", {
      api: a,
    });
    const nav = await findByRole("navigation", { name: "Main" });
    expect(within(nav).getByRole("link", { name: "Members" })).toBeTruthy();
    const name = await findByLabelText("Name");
    await user.clear(name);
    await user.type(name, "Acme Corp");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(opCalls(a, "orgs.update")).toEqual([{ org_id: "org_acme", name: "Acme Corp" }]),
    );
    unmount();

    const m = renderRoute("/acme/settings/members", { api: a });
    const table = await m.findByRole("table", { name: "Members" });
    expect(await within(table).findByText("Owner")).toBeTruthy();
    expect(within(table).getByText("APP · Developer")).toBeTruthy();
  });

  it("a slug rename lands on the renamed org's page, not a 404", async () => {
    let m = adminMe(ADMIN, ["projects:read", "projects:admin"]);
    let slug = "acme";
    const a = mockApi({
      requests: { ...signedIn(m), "GET /me": () => m },
      ops: {
        "orgs.get": () => ({ id: "org_acme", slug, name: "Acme Inc" }),
        "orgs.update": (i) => {
          slug = String(i.slug);
          m = { ...m, orgs: m.orgs.map((o) => ({ ...o, slug })) };
          return { id: "org_acme", slug, name: "Acme Inc" };
        },
      },
    });
    const { router, findByLabelText, findByRole, user } = renderRoute("/acme/settings/general", {
      api: a,
    });
    const input = await findByLabelText("Slug");
    await user.clear(input);
    await user.type(input, "acme2");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() => expect(router.state.location.pathname).toBe("/acme2/settings/general"));
    expect(await findByRole("heading", { name: "Organization settings" })).toBeTruthy();
  });

  it("/acme/settings goes to general", async () => {
    const a = api(adminMe(ADMIN, ["projects:read"]), {
      "orgs.get": () => ({ id: "org_acme", slug: "acme", name: "Acme Inc" }),
    });
    const { router, findByRole } = renderRoute("/acme/settings", { api: a });
    expect(await findByRole("heading", { name: "Organization settings" })).toBeTruthy();
    expect(router.state.location.pathname).toBe("/acme/settings/general");
  });
});

describe("instance admin", () => {
  const health = () => ({
    node: {
      name: "ket@n1",
      version: "0.1.0",
      roles: ["api"],
      failed_roles: [],
      uptime_s: 7200,
      admin_port: 9090,
    },
    cluster: { nodes: ["ket@n1"], roles: { api: ["ket@n1"] } },
    ready: false,
    checks: { app_db: "ok", clickhouse: "down" },
    details: { app_db: { latency_ms: 3, pool: "4/4" }, clickhouse: "timeout" },
    queues: [
      { queue: "default", available: 4, scheduled: 0, executing: 1, retryable: 0, discarded: 2 },
    ],
  });

  it("an instance admin sees nodes, health and queues; config is redacted text", async () => {
    const a = api(adminMe(ADMIN, ["instance:admin", "projects:read"]), {
      "admin.health": health,
      "admin.config": () => ({
        config: { app_db_url: "postgres://ket:[REDACTED]@db/ket" },
        env_vars: ["KET_APP_DB_URL"],
      }),
      "vault.status": () => ({ backend: "keyring", active_kid: "k1", kids: [] }),
      "plugins.list": () => ({ enabled: false, plugins: [] }),
    });
    const r1 = renderRoute("/admin", { api: a });
    expect(await r1.findByText("0.1.0")).toBeTruthy();
    expect(
      within(await r1.findByRole("table", { name: "Cluster" })).getByText(/ket@n1/),
    ).toBeTruthy();
    r1.unmount();

    const r2 = renderRoute("/admin/health", { api: a });
    expect(await r2.findByRole("heading", { name: "Not ready" })).toBeTruthy();
    const checks = await r2.findByRole("table", { name: "Readiness checks" });
    expect(within(checks).getByText("timeout")).toBeTruthy();
    expect(within(checks).getByText("latency 3 ms, pool 4/4")).toBeTruthy();
    r2.unmount();

    const r3 = renderRoute("/admin/queues", { api: a });
    expect(
      within(await r3.findByRole("table", { name: "Job queues" })).getByText("default"),
    ).toBeTruthy();
    r3.unmount();

    const r4 = renderRoute("/admin/settings", { api: a });
    expect(await r4.findByText("postgres://ket:[REDACTED]@db/ket")).toBeTruthy();
    expect(await r4.findByText("Plugins are off (KET_PLUGINS_ENABLED).")).toBeTruthy();
    expect(opCalls(a, "admin.config")).toEqual([{ org_id: "org_acme" }]);
  });

  it("is not found without instance:admin", async () => {
    const { findByText } = renderRoute("/admin/settings", { api: api(adminMe()) });
    expect(await findByText("Page not found")).toBeTruthy();
  });
});

describe("instance settings and plugin sources (/admin/settings)", () => {
  const settings = [
    {
      key: "workerd_procs",
      env_var: "KET_WORKERD_PROCS",
      type: "integer",
      min: 1,
      unit: null,
      value: 4,
      default: 1,
      source: "instance",
      restart: true,
    },
    {
      key: "scripts_allow_http",
      env_var: "KET_SCRIPTS_ALLOW_HTTP",
      type: "bool",
      value: true,
      default: false,
      source: "env",
      restart: false,
    },
  ];
  const ops = (flags: boolean): Partial<Record<OpName, Handler>> => ({
    "admin.config": () => ({ config: {}, env_vars: [] }),
    "vault.status": () => ({ backend: "keyring", active_kid: "k1", kids: [] }),
    "instance_settings.get": () => ({ settings, restart_allowed: flags }),
    "instance_settings.update": () => ({ settings, restart_allowed: flags }),
    "plugins.list": () => ({ enabled: true, files_editable: flags, dir: "/p", plugins: [] }),
    "plugin_files.list": () => ({
      dir: "/p",
      files: [{ path: "a/lib/a.ex", size: 10, modified_at: "2026-12-01T10:00:00Z" }],
    }),
  });
  const admin = () => adminMe(ADMIN, ["instance:admin", "projects:read"]);

  it("shows each value's source, locks env-set ones and saves the rest", async () => {
    const a = api(admin(), ops(false));
    const r = renderRoute("/admin/settings", { api: a });
    const procs = (await r.findByRole("spinbutton", {
      name: "Script workers",
    })) as HTMLInputElement;
    expect(procs.value).toBe("4");
    expect(procs.disabled).toBe(false);
    expect(r.getByText("Instance · Applies after restart")).toBeTruthy();
    expect(r.getByText("Set by KET_SCRIPTS_ALLOW_HTTP")).toBeTruthy();
    const http = r.getByRole("switch", { name: "Scripts may fetch plain http://" });
    expect(
      http.hasAttribute("data-disabled") || http.getAttribute("aria-disabled") === "true",
    ).toBe(true);

    // flags off: no restart, no plugin source buttons, no plugin_files call
    expect(r.queryByRole("button", { name: "Restart instance" })).toBeNull();
    expect(r.queryByRole("button", { name: "Upload" })).toBeNull();
    expect(opCalls(a, "plugin_files.list")).toEqual([]);

    await r.user.clear(procs);
    await r.user.type(procs, "6");
    await r.user.click(r.getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(opCalls(a, "instance_settings.update")).toEqual([
        { org_id: "org_acme", workerd_procs: 6 },
      ]),
    );
  });

  it("the restart and plugin source buttons follow the env flags", async () => {
    const r = renderRoute("/admin/settings", { api: api(admin(), ops(true)) });
    expect(await r.findByRole("button", { name: "Restart instance" })).toBeTruthy();
    expect(await r.findByRole("button", { name: "Upload" })).toBeTruthy();
    expect(await r.findByText("a/lib/a.ex")).toBeTruthy();
  });
});

describe("network (/admin/network, 12 §3.5)", () => {
  const view = (over: Record<string, unknown> = {}) => ({
    settings: [
      {
        key: "trusted_proxies",
        env_var: "KET_TRUSTED_PROXIES",
        type: "list",
        value: ["cloudflare"],
        default: [],
        source: "instance",
        restart: false,
      },
      {
        key: "geo_source",
        env_var: "KET_GEO_SOURCE",
        type: "enum",
        options: ["headers_then_geoip", "geoip", "headers"],
        value: "headers_then_geoip",
        default: "headers_then_geoip",
        source: "env",
        restart: false,
      },
    ],
    trusted_cidrs: [],
    presets: [
      {
        name: "cloudflare",
        active: true,
        ranges: 22,
        source: "fetched",
        fetched_at: "2026-12-03T04:29:00Z",
        error: null,
        headers: ["cf-connecting-ip"],
        geo: "cloudflare",
      },
      {
        name: "fastly",
        active: false,
        ranges: 24,
        source: "bundled",
        fetched_at: null,
        error: "HTTP 503",
        headers: ["fastly-client-ip"],
        geo: "fastly",
      },
    ],
    client_ip_headers: ["cf-connecting-ip", "forwarded", "x-forwarded-for"],
    geo_headers: "auto",
    geo_source: "headers_then_geoip",
    auto_update: true,
    deprecated_alias: true,
    request: {
      peer: "172.70.1.9",
      trusted: true,
      preset: "cloudflare",
      presets: ["cloudflare"],
      header: "cf-connecting-ip",
      client_ip: "203.0.113.7",
      scheme: "https",
      geo: { country_code: "DE", city: "Berlin" },
    },
    ...over,
  });
  const admin = () => adminMe(ADMIN, ["instance:admin", "projects:read"]);

  it("shows the request, presets and settings; saves and refreshes through the Ops", async () => {
    const a = api(admin(), {
      "proxy_settings.get": () => view(),
      "proxy_settings.update": () => view(),
      "proxy_settings.refresh_ranges": () => view(),
    });
    const r = renderRoute("/admin/network", { api: a });
    expect(await r.findByText("203.0.113.7")).toBeTruthy();
    expect(r.getByText("172.70.1.9")).toBeTruthy();
    expect(r.getByText("Berlin")).toBeTruthy();
    expect(r.getByText(/rename it to KET_TRUSTED_PROXIES/)).toBeTruthy();
    const presets = r.getByRole("table", { name: "CDN and proxy presets" });
    expect(within(presets).getByText("cloudflare")).toBeTruthy();
    expect(within(presets).getByText("HTTP 503")).toBeTruthy();
    expect(r.getByText("Set by KET_GEO_SOURCE")).toBeTruthy();

    await r.user.click(r.getByRole("button", { name: "Refresh ranges" }));
    const dialog = await r.findByRole("alertdialog");
    await r.user.click(within(dialog).getByRole("button", { name: "Refresh ranges" }));
    await waitFor(() =>
      expect(opCalls(a, "proxy_settings.refresh_ranges")).toEqual([{ org_id: "org_acme" }]),
    );
  });

  it("hides the refresh without auto-update and the request outside HTTP", async () => {
    const a = api(admin(), {
      "proxy_settings.get": () =>
        view({ auto_update: false, request: null, deprecated_alias: false }),
    });
    const r = renderRoute("/admin/network", { api: a });
    expect(await r.findByRole("table", { name: "CDN and proxy presets" })).toBeTruthy();
    expect(r.queryByRole("button", { name: "Refresh ranges" })).toBeNull();
    expect(r.queryByText("Your request")).toBeNull();
    expect(r.queryByText(/rename it/)).toBeNull();
  });
});

describe("analytics backend (11 §13)", () => {
  const CAPS = {
    clickhouse: { cluster: false, native_ttl: true, rollups: "mv", server_export: ["s3", "file"] },
    duckdb: { cluster: false, native_ttl: false, rollups: "writer", server_export: ["file"] },
    doris: { cluster: true, native_ttl: "partial", rollups: "writer", fold: "udaf", extra: "x" },
  } as const;
  const info = (backend: keyof typeof CAPS, over: Record<string, unknown> = {}) => ({
    backend,
    backends: ["clickhouse", "duckdb", "doris"],
    version: `${backend}-1.2.3`,
    database: "ket",
    configured: true,
    running: true,
    reachable: true,
    dialects: ["ketql", backend],
    capabilities: CAPS[backend],
    freeze: { available: false, frozen: false, since: null, by: null },
    janitor: null,
    backup: null,
    ...over,
  });
  const instanceAdmin = () => adminMe(ADMIN, ["instance:admin", "projects:read"]);
  const base = {
    "admin.health": () => ({ ready: true, checks: { app_db: "ok" }, details: {}, queues: [] }),
    "admin.config": () => ({ config: {}, env_vars: [] }),
    "vault.status": () => ({ backend: "keyring", active_kid: "k1", kids: [] }),
    "plugins.list": () => ({ enabled: false, plugins: [] }),
  };

  it.each([
    ["clickhouse", "ClickHouse", "KetQL, ClickHouse", "s3, file"],
    ["duckdb", "DuckDB", "KetQL, DuckDB", "file"],
    ["doris", "Doris", "KetQL, Doris", "partial"],
  ] as const)(
    "shows %s's info and capabilities on health and settings",
    async (b, label, dialects, cap) => {
      const a = api(instanceAdmin(), { ...base, "instance.analytics_info": () => info(b) });
      for (const path of ["/admin/health", "/admin/settings"]) {
        const r = renderRoute(path, { api: a });
        const facts = await r.findByRole("table", { name: "Analytics database" });
        expect(within(facts).getByText(label)).toBeTruthy();
        expect(within(facts).getByText(`${b}-1.2.3`)).toBeTruthy();
        expect(within(facts).getByText(dialects)).toBeTruthy();
        expect(within(facts).getByText("Not available on this version")).toBeTruthy();
        // the janitor row only for backends that do not expire rows themselves
        expect(!!within(facts).queryByText("Janitor (expired rows)")).toBe(b !== "clickhouse");
        const caps = r.getByRole("table", { name: "Capabilities" });
        expect(within(caps).getByText(cap)).toBeTruthy();
        expect(within(caps).getByText("rollups")).toBeTruthy();
        // no freeze control until the server offers analytics.freeze (#200)
        expect(r.queryByRole("button", { name: "Freeze analytics writes" })).toBeNull();
        r.unmount();
      }
      expect(opCalls(a, "instance.analytics_info")[0]).toEqual({ org_id: "org_acme" });
    },
  );

  it("lists unknown capability flags after the known ones and says when the backend is away", async () => {
    const a = api(instanceAdmin(), {
      ...base,
      "instance.analytics_info": () => info("doris", { reachable: false, version: null }),
    });
    const r = renderRoute("/admin/settings", { api: a });
    const facts = await r.findByRole("table", { name: "Analytics database" });
    expect(within(facts).getByText("Unreachable")).toBeTruthy();
    const rows = within(r.getByRole("table", { name: "Capabilities" })).getAllByRole("row");
    expect(rows.map((row) => (row as HTMLTableRowElement).cells[0].textContent)).toEqual([
      "Capability",
      "cluster",
      "native_ttl",
      "rollups",
      "fold",
      "extra",
    ]);
  });

  it("freezes and unfreezes writes when the server offers it", async () => {
    let frozen = false;
    const a = api(instanceAdmin(), {
      ...base,
      "instance.analytics_info": () =>
        info("clickhouse", {
          freeze: frozen
            ? { available: true, frozen, since: "2026-11-25T10:00:00Z", by: "ada@example.com" }
            : { available: true, frozen, since: null, by: null },
        }),
      ["analytics.freeze" as OpName]: () => {
        frozen = true;
        return { frozen };
      },
      ["analytics.unfreeze" as OpName]: () => {
        frozen = false;
        return { frozen };
      },
    });
    const r = renderRoute("/admin/settings", { api: a });
    const facts = await r.findByRole("table", { name: "Analytics database" });
    expect(within(facts).getByText("Writing")).toBeTruthy();
    await r.user.click(r.getByRole("button", { name: "Freeze analytics writes" }));
    const dlg = await r.findByRole("alertdialog");
    await r.user.click(within(dlg).getByRole("button", { name: "Freeze analytics writes" }));
    expect(await within(facts).findByText("Frozen")).toBeTruthy();
    expect(within(facts).getByText(/by ada@example.com/)).toBeTruthy();
    expect(opCalls(a, "analytics.freeze")).toEqual([{ org_id: "org_acme" }]);

    await r.user.click(r.getByRole("button", { name: "Unfreeze writes" }));
    await r.user.click(
      within(await r.findByRole("alertdialog")).getByRole("button", { name: "Unfreeze writes" }),
    );
    expect(await within(facts).findByText("Writing")).toBeTruthy();
    expect(opCalls(a, "analytics.unfreeze")).toEqual([{ org_id: "org_acme" }]);
  });
});
