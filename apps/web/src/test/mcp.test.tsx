// #109: the MCP consent screen, the proposal approval page and /:org/settings/mcp against a mocked API.
import { waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { approval, type Consent, grantedScopes, safeRedirect } from "@/lib/mcp";
import { leave } from "@/routes/oauth.consent";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const ada = me();

const data = (over: Partial<Consent> = {}): Consent => ({
  client: {
    id: "oac_1",
    client_id: "https://editor.example.com/client.json",
    name: "Example Editor",
    host: "editor.example.com",
    kind: "cimd",
    logo_uri: null,
    client_uri: null,
  },
  redirect_uri: "http://127.0.0.1:5000/cb",
  redirect_host: "127.0.0.1",
  resource: "https://ket.example.com/mcp",
  scopes: [
    { scope: "mcp:connect", description: "Connect to Ket and read its docs", read: true },
    { scope: "flags:read", description: "Read flags", read: true },
    { scope: "flags:write", description: "Create and change flags", read: false },
  ],
  orgs: [
    {
      id: "org_acme",
      slug: "acme",
      name: "Acme Inc",
      held: ["mcp:connect", "flags:read"],
      allowed: true,
      projects: [
        {
          id: "prj_app",
          slug: "app",
          name: "APP",
          environments: [
            { id: "env_production", slug: "production", name: "Production", kind: "production" },
            { id: "env_staging", slug: "staging", name: "Staging", kind: "staging" },
          ],
        },
      ],
    },
  ],
  ...over,
});

afterEach(() => vi.restoreAllMocks());

describe("consent helpers", () => {
  it("grants only held scopes, only reading ones when read-only", () => {
    const d = data();
    expect([...grantedScopes(d.scopes, d.orgs[0], false)]).toEqual(["mcp:connect", "flags:read"]);
    expect([...grantedScopes(d.scopes, d.orgs[0], true)]).toEqual(["mcp:connect", "flags:read"]);
    expect([...grantedScopes(d.scopes, undefined, false)]).toEqual([]);
    expect(approval(d.orgs[0], null, true)).toEqual({
      approve: true,
      org_id: "org_acme",
      read_only: true,
    });
    expect(approval(d.orgs[0], ["env_staging"], false).env_ids).toEqual(["env_staging"]);
    expect(safeRedirect("javascript:alert(1)")).toBeNull();
    expect(safeRedirect("http://127.0.0.1:5000/cb?code=x")).toBe("http://127.0.0.1:5000/cb?code=x");
    expect(safeRedirect("not a url")).toBeNull();
  });
});

describe("/oauth/consent", () => {
  it("shows the app and its host, greys scopes not held, restricts to an environment and sends the decision", async () => {
    const go = vi.spyOn(leave, "to").mockImplementation(() => {});
    const sent: unknown[] = [];
    const api = mockApi({
      requests: {
        ...signedIn(ada),
        "GET /oauth/consent?request=req-1": () => data(),
        "POST /oauth/decision": (b) => {
          sent.push(b);
          return { redirect_to: "http://127.0.0.1:5000/cb?code=c1&state=s&iss=x" };
        },
      },
    });
    const { findByRole, getByRole, getByText, user } = renderRoute("/oauth/consent?request=req-1", {
      api,
    });
    expect(await findByRole("heading", { name: "Connect Example Editor" })).toBeTruthy();
    expect(getByText("editor.example.com")).toBeTruthy();
    expect(getByText("Verified by its domain")).toBeTruthy();
    expect(getByText("Create and change flags").className).toContain("line-through");

    await user.click(getByRole("radio", { name: "Only some environments" }));
    expect((getByRole("button", { name: "Allow" }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(getByRole("checkbox", { name: "APP · Staging" }));
    await user.click(getByRole("switch", { name: "Read-only" }));
    await user.click(getByRole("button", { name: "Allow" }));

    await waitFor(() =>
      expect(go).toHaveBeenCalledWith("http://127.0.0.1:5000/cb?code=c1&state=s&iss=x"),
    );
    expect(sent).toEqual([
      {
        request: "req-1",
        approve: true,
        org_id: "org_acme",
        read_only: true,
        env_ids: ["env_staging"],
      },
    ]);
  });

  it("warns about self-registered apps, blocks orgs that disallow the host, and denies", async () => {
    const go = vi.spyOn(leave, "to").mockImplementation(() => {});
    const sent: unknown[] = [];
    const d = data({
      client: { ...data().client, kind: "dcr", host: "127.0.0.1" },
      orgs: [{ ...data().orgs[0], allowed: false }],
    });
    const api = mockApi({
      requests: {
        ...signedIn(ada),
        "GET /oauth/consent?request=req-2": () => d,
        "POST /oauth/decision": (b) => {
          sent.push(b);
          return { redirect_to: "http://127.0.0.1:5000/cb?error=access_denied" };
        },
      },
    });
    const { findByText, getByRole, user } = renderRoute("/oauth/consent?request=req-2", { api });
    expect(await findByText(/This app registered itself/)).toBeTruthy();
    expect(await findByText("Acme Inc does not allow apps from 127.0.0.1.")).toBeTruthy();
    expect((getByRole("button", { name: "Allow" }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(getByRole("button", { name: "Deny" }));
    await waitFor(() => expect(go).toHaveBeenCalled());
    expect(sent).toEqual([{ request: "req-2", approve: false }]);
  });

  it("explains an expired request", async () => {
    const api = mockApi({ requests: signedIn(ada) });
    const { findByText } = renderRoute("/oauth/consent", { api });
    expect(await findByText(/This sign-in request expired/)).toBeTruthy();
  });
});

const proposal = (over: Record<string, unknown> = {}) => ({
  id: "prp_1",
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: "env_production",
  source: "mcp",
  tool: "flags.update",
  op: "flags.update",
  input: { env_id: "env_production", key: "checkout-v2" },
  dry_run: {},
  risk: "write",
  policy: "url",
  status: "pending",
  requested_for: "mem_1",
  actor_key_id: "key_1",
  decided_by: null,
  decided_via: null,
  decision_note: null,
  decided_at: null,
  result: null,
  approve_url: "https://ket.example.com/approve/prp_1?org=org_acme",
  expires_at: "2099-01-01T00:00:00Z",
  created_at: "2026-11-25T10:00:00Z",
  updated_at: "2026-11-25T10:00:00Z",
  ...over,
});

describe("/approve/$proposalId", () => {
  it("shows the change and approves it with a note", async () => {
    const sent: unknown[] = [];
    const api = mockApi({
      requests: signedIn(ada),
      ops: {
        "proposals.get": () => proposal(),
        "proposals.approve": (i) => {
          sent.push(i);
          return proposal({ status: "approved", decided_by: "mem_1", decided_via: "dashboard" });
        },
      },
    });
    const { findByRole, getByRole, getByText, findByText, user } = renderRoute(
      "/approve/prp_1?org=org_acme",
      {
        api,
      },
    );
    expect(await findByRole("heading", { name: "Approve a change" })).toBeTruthy();
    expect(getByText("flags.update")).toBeTruthy();
    expect(getByText("APP · Production (production)")).toBeTruthy();
    await user.type(getByRole("textbox", { name: "Note (optional)" }), "ok for the sale");
    await user.click(getByRole("button", { name: "Approve" }));
    expect(await findByText(/Approved\. Go back to your MCP client/)).toBeTruthy();
    expect(sent).toEqual([{ org_id: "org_acme", id: "prp_1", note: "ok for the sale" }]);
    expect(api.calls.find((c) => c.name === "proposals.get")?.input).toEqual({
      org_id: "org_acme",
      id: "prp_1",
    });
  });

  it("a second-member proposal cannot be approved by its own member", async () => {
    const api = mockApi({
      requests: signedIn(ada),
      ops: { "proposals.get": () => proposal({ policy: "second_member" }) },
    });
    const { findByText, getByRole } = renderRoute("/approve/prp_1?org=org_acme", { api });
    expect(await findByText(/A second member must approve/)).toBeTruthy();
    expect((getByRole("button", { name: "Approve" }) as HTMLButtonElement).disabled).toBe(true);
    expect((getByRole("button", { name: "Reject" }) as HTMLButtonElement).disabled).toBe(false);
  });

  it("a decided proposal only shows its outcome", async () => {
    const done = mockApi({
      requests: signedIn(ada),
      ops: { "proposals.get": () => proposal({ status: "applied" }) },
    });
    const view = renderRoute("/approve/prp_1?org=org_acme", { api: done });
    expect(await view.findByText("This proposal is applied.")).toBeTruthy();
    expect(view.queryAllByRole("button", { name: "Approve" })).toEqual([]);
  });
});

describe("/:org/settings/mcp", () => {
  const owner = me({
    orgs: [
      {
        ...org("acme", [project("app", [env("production", "production")])], "owner"),
        permissions: ["mcp:connect", "mcp:read", "mcp:admin", "projects:read"],
      },
    ],
  });

  it("lists connected apps and pending changes, revokes an app, edits the settings", async () => {
    const revoked: unknown[] = [];
    const grant = {
      id: "aut_1",
      member_id: "mem_2",
      client: {
        id: "oac_1",
        client_id: "ket-cli",
        name: "Ket CLI",
        host: "127.0.0.1",
        kind: "preregistered",
        logo_uri: null,
        client_uri: null,
      },
      scopes: ["mcp:connect", "flags:read"],
      restrictions: { project_ids: [], env_ids: ["env_production"], read_only: true },
      last_used_at: "2026-11-25T10:00:00Z",
      expires_at: "2026-12-25T10:00:00Z",
      created_at: "2026-11-20T10:00:00Z",
    };
    const api = mockApi({
      requests: signedIn(owner),
      ops: {
        "oauth_grants.list": () => ({ grants: [grant], next: null }),
        "oauth_grants.revoke": (i) => {
          revoked.push(i);
          return grant;
        },
        "proposals.list": () => ({ proposals: [proposal()], next: null }),
        "mcp_settings.get": () => ({ confirmation: "standard", allowed_client_hosts: [] }),
      },
    });
    const { findByRole, getByRole, findByText, user } = renderRoute("/acme/settings/mcp", { api });
    const table = await findByRole("table", { name: "Connected apps" });
    expect(within(table).getByText("Ket CLI")).toBeTruthy();
    expect(within(table).getByText("2 scopes · 1 environments · read-only")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "oauth_grants.list")?.input).toEqual({
      org_id: "org_acme",
      all: true,
    });
    expect(await findByText("flags.update")).toBeTruthy();
    expect(getByRole("link", { name: "Review" }).getAttribute("href")).toBe(
      "/approve/prp_1?org=org_acme",
    );

    await user.click(within(table).getByRole("button", { name: "Revoke Ket CLI" }));
    await user.click(await findByRole("button", { name: "Revoke" }));
    await waitFor(() => expect(revoked).toEqual([{ org_id: "org_acme", id: "aut_1" }]));
  });
});
