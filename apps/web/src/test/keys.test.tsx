// #146: /:org/settings/api-keys and /account/tokens against a mocked keys.* API.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { pickWhere } from "@/components/keys/grant-editor";
import type { ApiKey } from "@/lib/keys";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const owner = me({
  orgs: [
    {
      ...org(
        "acme",
        [project("app", [env("production", "production"), env("staging", "staging")])],
        "owner",
      ),
      permissions: ["keys:read", "keys:write", "pipelines:read"],
    },
  ],
});

function key(over: Partial<ApiKey> = {}): ApiKey {
  return {
    id: "key_1",
    kind: "sat",
    name: "ci deploys",
    description: "GitHub Actions",
    org_id: "org_acme",
    env_id: null,
    member_id: null,
    display_prefix: "ket_sat_4fQ2",
    grants: [{ perm: "flags:write", envs: ["env_staging"] }],
    scopes: ["all"],
    ip_allow: ["203.0.113.0/24"],
    surfaces: ["rest", "git"],
    family_id: null,
    rotated_from: null,
    expires_at: null,
    last_used_at: "2026-11-21T10:00:00Z",
    last_used_ip: "203.0.113.7",
    revoked_at: null,
    created_by: "mem_1",
    created_at: "2026-11-01T10:00:00Z",
    updated_at: null,
    exceeds_creator: false,
    ...over,
  };
}

const TOKEN = "ket_sat_9kLmxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";

describe("/:org/settings/api-keys", () => {
  it("flags a key that still calls a deprecated Op (08 §3.2)", async () => {
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({
          keys: [
            key({
              last_deprecated_op: "flags.old_list",
              last_deprecated_call_at: "2026-11-21T09:00:00Z",
            }),
          ],
          next: null,
        }),
      },
    });
    const { findByRole } = renderRoute("/acme/settings/api-keys", { api });
    const table = await findByRole("table", { name: "API keys" });
    expect(await within(table).findByText("Calls deprecated flags.old_list")).toBeTruthy();
  });

  it("lists keys with grants, restrictions, expiry and the exceeds-creator warning", async () => {
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({
          keys: [key(), key({ id: "key_2", name: "old bot", exceeds_creator: true })],
          next: null,
        }),
      },
    });
    const { findByRole } = renderRoute("/acme/settings/api-keys", { api });
    const table = await findByRole("table", { name: "API keys" });
    expect(await within(table).findByText("ci deploys")).toBeTruthy();
    expect(within(table).getAllByText("flags:write on APP · Staging").length).toBe(2);
    expect(within(table).getAllByText("REST API, Git · 1 IP ranges").length).toBe(2);
    expect(within(table).getAllByText("Never").length).toBe(2);
    expect(within(table).getByText("Exceeds its creator")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "keys.list")?.input).toEqual({ org_id: "org_acme" });
  });

  it("creates a service account token from the grant matrix and shows the token once", async () => {
    const sent: Record<string, unknown>[] = [];
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [], next: null }),
        "keys.create": (input) => {
          sent.push(input);
          return key({ token: TOKEN });
        },
      },
    });
    const { findByRole, getByRole, findByText, user } = renderRoute("/acme/settings/api-keys", {
      api,
    });
    await user.click(await findByRole("button", { name: "New API key" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByLabelText("Name"), "ci");

    // without a grant a sat is refused before any call
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    expect(
      await within(dialog).findByText("A service account token needs at least one grant."),
    ).toBeTruthy();
    expect(sent).toEqual([]);

    await user.click(
      within(dialog).getByRole("combobox", { name: /^Permission or role of row 1/ }),
    );
    await user.click(await findByRole("option", { name: /^flags:write/ }));
    await user.click(within(dialog).getByRole("combobox", { name: /^Where row 1 applies/ }));
    await user.click(await findByRole("option", { name: "APP · Staging" }));
    await user.keyboard("{Escape}");
    expect(within(dialog).getByText("Read and write flags in APP/Staging")).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Add IP allowlist" }));
    await user.type(within(dialog).getByLabelText("IP allowlist"), "203.0.113.0/24");
    await user.click(within(dialog).getByRole("button", { name: "Add Works on" }));
    await user.click(within(dialog).getByRole("combobox", { name: "Works on" }));
    await user.click(await findByRole("option", { name: "SDK endpoints" }));
    await user.keyboard("{Escape}");
    await user.click(within(dialog).getByRole("button", { name: "Create" }));

    await waitFor(() => expect(sent.length).toBe(1));
    const s = sent[0];
    expect(s).toMatchObject({
      org_id: "org_acme",
      kind: "sat",
      name: "ci",
      grants: [{ perm: "flags:write", envs: ["env_staging"] }],
      ip_allow: ["203.0.113.0/24"],
      surfaces: ["rest", "mcp", "git", "obs"],
    });
    // 90 days is the suggested default
    const days = (Date.parse(String(s.expires_at)) - Date.now()) / 86_400_000;
    expect(Math.round(days)).toBe(90);

    expect(await findByText("Key created")).toBeTruthy();
    expect((getByRole("textbox", { name: "Token" }) as HTMLInputElement).value).toBe(TOKEN);
  });

  it("allows a key that never expires", async () => {
    const sent: Record<string, unknown>[] = [];
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [], next: null }),
        "keys.create": (input) => {
          sent.push(input);
          return key({ kind: "sk", token: TOKEN });
        },
      },
    });
    const { findByRole, user } = renderRoute("/acme/settings/api-keys", { api });
    await user.click(await findByRole("button", { name: "New API key" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("radio", { name: "Secret key" }));
    await user.type(within(dialog).getByLabelText("Name"), "backend");
    await user.click(within(dialog).getByRole("combobox", { name: "Environment" }));
    await user.click(await findByRole("option", { name: "APP · Staging" }));
    await user.click(within(dialog).getByRole("button", { name: "Never" }));
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(sent.length).toBe(1));
    expect(sent[0]).toMatchObject({ kind: "sk", env_id: "env_staging", name: "backend" });
    expect(sent[0]).not.toHaveProperty("expires_at");
    expect(sent[0]).not.toHaveProperty("grants");
  });

  it("rotates with a grace period and revokes", async () => {
    const rotated: unknown[] = [];
    const revoked: unknown[] = [];
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [key()], next: null }),
        "keys.rotate": (input) => {
          rotated.push(input);
          return key({ id: "key_9", rotated_from: "key_1", family_id: "key_1", token: TOKEN });
        },
        "keys.revoke": (input) => {
          revoked.push(input);
          return key({ revoked_at: "2026-11-22T10:00:00Z" });
        },
      },
    });
    const { findByRole, findByText, user } = renderRoute("/acme/settings/api-keys", { api });
    await user.click(await findByRole("button", { name: "Actions for ci deploys" }));
    await user.click(await findByRole("menuitem", { name: "Rotate" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("radio", { name: "1 hour" }));
    await user.click(within(dialog).getByRole("button", { name: "Rotate" }));
    await waitFor(() =>
      expect(rotated).toEqual([{ org_id: "org_acme", key_id: "key_1", grace_s: 3600 }]),
    );
    expect(await findByText("Key rotated")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Done" }));

    await user.click(await findByRole("button", { name: "Actions for ci deploys" }));
    await user.click(await findByRole("menuitem", { name: "Revoke" }));
    const confirm = await findByRole("alertdialog");
    await user.type(within(confirm).getByRole("textbox"), "ci deploys");
    await user.click(within(confirm).getByRole("button", { name: "Revoke" }));
    await waitFor(() => expect(revoked).toEqual([{ org_id: "org_acme", key_id: "key_1" }]));
  });

  it("shows usage by Op, surface and IP, the audit trail, and checks an Op", async () => {
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [key()], next: null }),
        "keys.usage": () => ({
          since: "2026-11-15T00:00:00Z",
          summary: {
            total: { calls: 42, errors: 1 },
            series: [{ hour: "2026-11-21T09:00:00Z", calls: 42, errors: 1 }],
            ops: [{ op: "scripts.deploy", calls: 40, errors: 1 }],
          },
          rows: [
            {
              op: "scripts.deploy",
              surface: "rest",
              ip: "203.0.113.7",
              calls: 40,
              errors: 1,
              last_at: "2026-11-21T09:59:00Z",
            },
          ],
          truncated: false,
          next: null,
        }),
        "keys.audit": () => ({
          entries: [
            {
              id: "aud_1",
              op: "scripts.deploy",
              actor_kind: "service_account",
              actor_id: "key_1",
              on_behalf_of: null,
              key_id: "key_1",
              via: "git",
              resource_type: "scripts",
              resource_id: "scr_1",
              project_id: null,
              env_id: null,
              changes: {},
              request_id: "req_77",
              ip: "203.0.113.7",
              user_agent: null,
              at: "2026-11-21T09:00:00Z",
            },
          ],
          next: null,
        }),
        "keys.check": () => ({
          allowed: false,
          permission: "flags:write",
          reason: "the key's grants or kind do not cover flags:write here",
        }),
      },
    });
    const { findByRole, findByText, user } = renderRoute("/acme/settings/api-keys", { api });
    await user.click(await findByRole("button", { name: "ci deploys" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("tab", { name: "Usage" }));
    expect(await findByText("42 calls, 1 errors")).toBeTruthy();
    const rows = await findByRole("table", { name: "Calls by Op, surface and IP" });
    expect(within(rows).getByText("203.0.113.7")).toBeTruthy();
    expect(within(rows).getByText("REST API")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "keys.usage")?.input).toMatchObject({
      org_id: "org_acme",
      key_id: "key_1",
    });

    await user.click(within(dialog).getByRole("tab", { name: "Audit" }));
    const audit = await findByRole("table", { name: "Audit" });
    expect(within(audit).getByText("req_77")).toBeTruthy();
    expect(within(audit).getByText("Git")).toBeTruthy();

    await user.click(within(dialog).getByRole("tab", { name: "Check" }));
    await user.type(within(dialog).getByLabelText("Op"), "flags.update");
    await user.click(within(dialog).getByRole("button", { name: "Check" }));
    expect(await findByText("Denied (flags:write)")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "keys.check")?.input).toEqual({
      org_id: "org_acme",
      key_id: "key_1",
      op: "flags.update",
    });
  });

  it("edits restrictions: only the changed fields are sent", async () => {
    const sent: unknown[] = [];
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [key()], next: null }),
        "keys.update": (input) => {
          sent.push(input);
          return key({ ip_allow: ["10.0.0.1"] });
        },
      },
    });
    const { findByRole, user } = renderRoute("/acme/settings/api-keys", { api });
    await user.click(await findByRole("button", { name: "ci deploys" }));
    const dialog = await findByRole("dialog");
    const ips = within(dialog).getByLabelText("IP allowlist");
    await user.clear(ips);
    await user.type(ips, "10.0.0.1");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(sent).toEqual([{ org_id: "org_acme", key_id: "key_1", ip_allow: ["10.0.0.1"] }]),
    );
  });

  it("fills grants from a preset, narrows them by name chips and summarises what the key can do", async () => {
    const sent: Record<string, unknown>[] = [];
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [], next: null }),
        "keys.create": (input) => {
          sent.push(input);
          return key({ token: TOKEN });
        },
      },
    });
    const { findByRole, user } = renderRoute("/acme/settings/api-keys", { api });
    await user.click(await findByRole("button", { name: "New API key" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByLabelText("Name"), "deployer");
    await user.click(within(dialog).getByRole("button", { name: "Deploy scripts" }));
    // the preset row is collapsed to its summary; open it and narrow it to script slugs
    await user.click(
      within(dialog).getByRole("button", { name: "Edit row 1: scripts:deploy · Everywhere" }),
    );
    await user.click(within(dialog).getByRole("combobox", { name: "Name kind of row 1" }));
    await user.click(await findByRole("option", { name: "Script slug" }));
    const names = within(dialog).getByLabelText("Name patterns of row 1");
    await user.type(names, "checkout-*{Enter}api-*,");
    await user.click(within(dialog).getByRole("button", { name: "Remove api-*" }));
    expect(
      within(dialog).getByText("Deploy scripts everywhere, only script slug checkout-*"),
    ).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Done with row 1" }));
    expect(
      within(dialog).getByRole("button", {
        name: "Edit row 1: scripts:deploy · Everywhere · checkout-*",
      }),
    ).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(sent.length).toBe(1));
    expect(sent[0].grants).toEqual([
      { perm: "scripts:deploy", projects: "*", match: { script: "checkout-*" } },
    ]);
  });

  it("refuses a half-filled grant row instead of creating an unrestricted key", async () => {
    const sent: unknown[] = [];
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [], next: null }),
        "keys.create": (input) => {
          sent.push(input);
          return key({ kind: "sk", token: TOKEN });
        },
      },
    });
    const { findByRole, user } = renderRoute("/acme/settings/api-keys", { api });
    await user.click(await findByRole("button", { name: "New API key" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("radio", { name: "Secret key" }));
    await user.type(within(dialog).getByLabelText("Name"), "backend");
    await user.click(within(dialog).getByRole("combobox", { name: "Environment" }));
    await user.click(await findByRole("option", { name: "APP · Staging" }));
    await user.click(
      within(dialog).getByRole("combobox", { name: /^Permission or role of row 1/ }),
    );
    await user.click(await findByRole("option", { name: /^flags:read/ }));
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    expect(
      await within(dialog).findByText(
        "Row 1: tick where it applies (everywhere, a project or an environment).",
      ),
    ).toBeTruthy();
    expect(sent).toEqual([]);
  });

  it("keeps the token dialog open on Escape: only Done closes it", async () => {
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [key()], next: null }),
        "keys.rotate": () => key({ id: "key_9", rotated_from: "key_1", token: TOKEN }),
      },
    });
    const { findByRole, findByText, queryByText, user } = renderRoute("/acme/settings/api-keys", {
      api,
    });
    await user.click(await findByRole("button", { name: "Actions for ci deploys" }));
    await user.click(await findByRole("menuitem", { name: "Rotate" }));
    const dialog = await findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Rotate" }));
    expect(await findByText("Key rotated")).toBeTruthy();
    await user.keyboard("{Escape}");
    expect(await findByText("Key rotated")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Done" }));
    await waitFor(() => expect(queryByText("Key rotated")).toBeNull());
  });

  it("leaves API-made grants the matrix cannot show alone when only the name changes", async () => {
    const sent: unknown[] = [];
    const multi = key({
      grants: [{ perm: "flags:write", projects: "*", match: { flag: "a-*", script: "b-*" } }],
    });
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({ keys: [multi], next: null }),
        "keys.update": (input) => {
          sent.push(input);
          return multi;
        },
      },
    });
    const { findByRole, user } = renderRoute("/acme/settings/api-keys", { api });
    await user.click(await findByRole("button", { name: "ci deploys" }));
    const dialog = await findByRole("dialog");
    expect(within(dialog).getByText(/do not fit the matrix/)).toBeTruthy();
    const name = within(dialog).getByLabelText("Name");
    await user.clear(name);
    await user.type(name, "ci 2");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(sent).toEqual([{ org_id: "org_acme", key_id: "key_1", name: "ci 2" }]),
    );
  });

  it("is a no-access page without keys:read, and hidden from the nav", async () => {
    const api = mockApi({ requests: signedIn(me()) });
    const { findByText, queryByRole } = renderRoute("/acme/settings/api-keys", { api });
    expect(await findByText("Your role cannot see this organization's API keys.")).toBeTruthy();
    expect(queryByRole("link", { name: "API keys" })).toBeNull();
    expect(api.calls.some((c) => c.name === "keys.list")).toBe(false);
  });
});

describe("/account/tokens", () => {
  it("lists the member's personal tokens and creates one that must expire", async () => {
    const sent: Record<string, unknown>[] = [];
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "keys.list": () => ({
          keys: [key({ kind: "pat", name: "laptop", member_id: "mem_1", grants: null })],
          next: null,
        }),
        "keys.create": (input) => {
          sent.push(input);
          return key({ kind: "pat", token: TOKEN });
        },
      },
    });
    const { findByRole, user } = renderRoute("/account/tokens", { api });
    const table = await findByRole("table", { name: "Personal access tokens" });
    expect(await within(table).findByText("laptop")).toBeTruthy();
    expect(within(table).getByText("Your roles (no grants)")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "keys.list")?.input).toEqual({
      org_id: "org_acme",
      kind: "pat",
      member_id: "mem_1",
    });

    await user.click(await findByRole("button", { name: "New token" }));
    const dialog = await findByRole("dialog");
    expect(within(dialog).queryByRole("radio", { name: "Service account" })).toBeNull();
    // a personal token must expire within a year: no "Never", no intro text beyond "Shown once."
    expect(within(dialog).queryByRole("button", { name: "Never" })).toBeNull();
    expect(within(dialog).getByText("Shown once.")).toBeTruthy();
    expect(within(dialog).getByText("Everything your roles allow.")).toBeTruthy();
    await user.type(within(dialog).getByLabelText("Name"), "laptop 2");
    await user.click(within(dialog).getByRole("button", { name: "1 year" }));
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(sent.length).toBe(1));
    expect(sent[0]).toMatchObject({ org_id: "org_acme", kind: "pat", name: "laptop 2" });
    expect(sent[0]).not.toHaveProperty("grants");
    expect(Math.round((Date.parse(String(sent[0].expires_at)) - Date.now()) / 86_400_000)).toBe(
      365,
    );
  });

  it("lets a member without keys:* manage its own tokens (self-service)", async () => {
    const api = mockApi({
      requests: signedIn(me()),
      ops: { "keys.list": () => ({ keys: [], next: null }) },
    });
    const { findByRole } = renderRoute("/account/tokens", { api });
    expect(await findByRole("button", { name: "New token" })).toBeTruthy();
    expect(api.calls.find((c) => c.name === "keys.list")?.input).toMatchObject({ kind: "pat" });
  });
});

describe("pickWhere", () => {
  const o = owner.orgs[0];
  const [prod, staging] = o.projects[0].environments.map((e) => e.id);
  const app = o.projects[0].id;
  it("lets the newest pick win over what it overlaps", () => {
    expect(pickWhere(o, [`e:${prod}`], [`e:${prod}`, "*"])).toEqual({
      all: true,
      projects: [],
      envs: [],
    });
    expect(pickWhere(o, ["*"], ["*", `e:${staging}`])).toEqual({
      all: false,
      projects: [],
      envs: [staging],
    });
    expect(pickWhere(o, [`e:${prod}`], [`e:${prod}`, `p:${app}`])).toEqual({
      all: false,
      projects: [app],
      envs: [],
    });
    expect(pickWhere(o, [`p:${app}`], [`p:${app}`, `e:${prod}`])).toEqual({
      all: false,
      projects: [],
      envs: [prod],
    });
  });
});
