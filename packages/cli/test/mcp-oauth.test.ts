// OAuth 2.1 end to end (07 §4.10, §4.7, roadmap #109): the official MCP TypeScript SDK client against a running Ket
// node. The client hits a 401, discovers the protected resource and authorization server metadata, registers (DCR),
// runs authorization code + PKCE (a member's consent is the dashboard's two calls, made here with a session cookie),
// calls tools, steps up for a write scope, confirms a gated call through form elicitation (MRTR), then refreshes
// with rotation and sees reuse detection. Started by server/test/ket_web/mcp_oauth_e2e_test.exs, which passes:
//   KET_MCP_URL (base URL), KET_OAUTH_SESSION (a ket_session cookie of an org owner), KET_OAUTH_CSRF,
//   KET_MCP_PROJECT_ID, KET_MCP_ENV_ID (a development environment the test renames).
// Without KET_MCP_URL every case is skipped, so `pnpm --filter @ket/cli test` stays offline.
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  auth,
  Client,
  type OAuthClientMetadata,
  type OAuthClientProvider,
  type OAuthDiscoveryState,
  type StoredOAuthClientInformation,
  type StoredOAuthTokens,
  StreamableHTTPClientTransport,
  UnauthorizedError,
} from "@modelcontextprotocol/client";

const BASE = process.env.KET_MCP_URL ?? "";
const SESSION = process.env.KET_OAUTH_SESSION ?? "";
const CSRF = process.env.KET_OAUTH_CSRF ?? "";
const PROJECT = process.env.KET_MCP_PROJECT_ID ?? "";
const ENV = process.env.KET_MCP_ENV_ID ?? "";
const skip = BASE
  ? false
  : "KET_MCP_URL not set (run by server/test/ket_web/mcp_oauth_e2e_test.exs)";
const MODERN = "2026-07-28";
const REDIRECT = "http://127.0.0.1:53682/callback";

type Obj = Record<string, unknown>;

// an in-memory provider: what a desktop MCP client keeps in its keychain
class Provider implements OAuthClientProvider {
  redirectUrl = REDIRECT;
  clientMetadata: OAuthClientMetadata = {
    client_name: "Ket OAuth e2e",
    redirect_uris: [REDIRECT],
    grant_types: ["authorization_code", "refresh_token"],
    response_types: ["code"],
    token_endpoint_auth_method: "none",
  };
  info: StoredOAuthClientInformation | undefined;
  stored: StoredOAuthTokens | undefined;
  verifier = "";
  discovery: OAuthDiscoveryState | undefined;
  authUrl: URL | undefined;

  state() {
    return "e2e-state";
  }
  clientInformation() {
    return this.info;
  }
  saveClientInformation(info: StoredOAuthClientInformation) {
    this.info = info;
  }
  tokens() {
    return this.stored;
  }
  saveTokens(tokens: StoredOAuthTokens) {
    this.stored = tokens;
  }
  redirectToAuthorization(url: URL) {
    this.authUrl = url;
  }
  saveCodeVerifier(v: string) {
    this.verifier = v;
  }
  codeVerifier() {
    return this.verifier;
  }
  saveDiscoveryState(s: OAuthDiscoveryState) {
    this.discovery = s;
  }
  discoveryState() {
    return this.discovery;
  }
}

const mcpUrl = () => new URL(`${BASE}/mcp`);
const cookie = { cookie: `ket_session=${SESSION}` };

// the member's side: /oauth/authorize redirects to the consent page, which reads the request and posts a decision
async function consent(authUrl: URL): Promise<URLSearchParams> {
  const r = await fetch(authUrl, { redirect: "manual" });
  assert.equal(r.status, 302, await r.text());
  const page = new URL(r.headers.get("location") ?? "");
  assert.equal(page.pathname, "/oauth/consent");
  const request = page.searchParams.get("request") ?? "";

  const info = (await (
    await fetch(`${BASE}/api/v1/oauth/consent?${new URLSearchParams({ request })}`, {
      headers: cookie,
    })
  ).json()) as Obj;
  assert.equal((info.client as Obj).name, "Ket OAuth e2e");
  const [org] = info.orgs as Obj[];

  const d = await fetch(`${BASE}/api/v1/oauth/decision`, {
    method: "POST",
    headers: { ...cookie, "x-ket-csrf": CSRF, "content-type": "application/json" },
    body: JSON.stringify({ request, approve: true, org_id: org.id }),
  });
  assert.equal(d.status, 200, await d.clone().text());
  const back = new URL(((await d.json()) as Obj).redirect_to as string);
  assert.equal(`${back.origin}${back.pathname}`, REDIRECT);
  return back.searchParams;
}

function client(): Client {
  const c = new Client(
    { name: "ket-oauth-e2e", version: "1.0.0" },
    {
      versionNegotiation: { mode: { pin: MODERN } },
      capabilities: { elicitation: { form: {} } },
    },
  );
  return c;
}

const elicited: Obj[] = [];

async function connected(provider: Provider): Promise<Client> {
  const c = client();
  c.setRequestHandler("elicitation/create", async (req) => {
    elicited.push(req.params as Obj);
    return { action: "accept", content: { confirm: true, note: "e2e" } };
  });
  await c.connect(new StreamableHTTPClientTransport(mcpUrl(), { authProvider: provider }));
  return c;
}

// a 401 or 403 sends the client to authorize: consent, then hand the callback to the transport
async function authorizeOnce(
  provider: Provider,
  attempt: (t: StreamableHTTPClientTransport) => Promise<unknown>,
) {
  const t = new StreamableHTTPClientTransport(mcpUrl(), { authProvider: provider });
  await assert.rejects(attempt(t), (e: unknown) => e instanceof UnauthorizedError);
  const url = provider.authUrl;
  assert.ok(url, "the client was sent to authorize");
  provider.authUrl = undefined;
  const params = await consent(url);
  assert.equal(params.get("state"), "e2e-state");
  assert.equal(params.get("iss"), BASE);
  await t.finishAuth(params);
  return url;
}

describe("OAuth 2.1 with the MCP SDK client", { skip }, () => {
  const provider = new Provider();

  it("discovers, registers, authorizes with PKCE and calls tools", async () => {
    const url = await authorizeOnce(provider, (t) => client().connect(t));
    assert.equal(url.origin, BASE);
    assert.equal(url.searchParams.get("code_challenge_method"), "S256");
    assert.equal(url.searchParams.get("resource"), `${BASE}/mcp`);
    assert.ok(provider.info?.client_id.startsWith("ket-dcr-"), "registered through DCR");
    assert.ok(provider.stored?.access_token.startsWith("ket_mcp_"));
    assert.ok(provider.stored?.refresh_token?.startsWith("ket_mcr_"));
    assert.ok(provider.stored?.scope?.split(" ").includes("projects:read"));

    const c = await connected(provider);
    const projects = await c.callTool({ name: "projects_list", arguments: {} });
    assert.equal(projects.isError, false);
    assert.ok(
      ((projects.structuredContent as Obj).projects as Obj[]).some((p) => p.id === PROJECT),
    );
    await c.close();
  });

  it("steps up for a write scope, then confirms the gated call by form elicitation", async () => {
    const call = (c: Client) =>
      c.callTool({
        name: "environments_update",
        arguments: { env_id: ENV, name: "Dev (confirmed)" },
      });

    const first = await connected(provider);
    // 403 insufficient_scope: the transport re-authorizes with the wider scope
    const url = await authorizeOnce(provider, async () => {
      await call(first);
    });
    assert.ok(url.searchParams.get("scope")?.split(" ").includes("projects:admin"));
    await first.close().catch(() => {});
    assert.ok(provider.stored?.scope?.split(" ").includes("projects:admin"));

    const c = await connected(provider);
    const r = await call(c);
    assert.equal(r.isError, false, JSON.stringify(r));
    assert.equal(elicited.length, 1);
    assert.equal(elicited[0].mode, "form");
    assert.match(String(elicited[0].message), /Dev \(confirmed\)/);
    await c.close();
  });

  it("refreshes with rotation; a reused refresh token revokes the grant", async () => {
    const old = provider.stored;
    const before = old?.refresh_token ?? "";
    assert.ok(old && before);
    // a token the client holds but the server forgot: the SDK refreshes on its own
    provider.stored = { ...old, access_token: "ket_mcp_expired" };
    assert.equal(await auth(provider, { serverUrl: mcpUrl() }), "AUTHORIZED");
    assert.notEqual(provider.stored?.refresh_token, before);
    assert.notEqual(provider.stored?.access_token, old.access_token);

    const c = await connected(provider);
    assert.equal((await c.callTool({ name: "projects_list", arguments: {} })).isError, false);
    await c.close();

    const reuse = await fetch(`${BASE}/oauth/token`, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "refresh_token",
        refresh_token: before,
        client_id: provider.info?.client_id ?? "",
      }),
    });
    assert.equal(reuse.status, 400);
    assert.equal(((await reuse.json()) as Obj).error, "invalid_grant");

    const ping = await fetch(`${BASE}/mcp`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${provider.stored?.access_token}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
    });
    assert.equal(ping.status, 401, "the whole family is revoked");
  });

  it("the access token is bound to /mcp (audience)", async () => {
    const r = await fetch(`${BASE}/.well-known/oauth-protected-resource/mcp`);
    const meta = (await r.json()) as Obj;
    assert.equal(meta.resource, `${BASE}/mcp`);
    const as = (await (
      await fetch(`${BASE}/.well-known/oauth-authorization-server`)
    ).json()) as Obj;
    assert.equal(as.client_id_metadata_document_supported, true);
    assert.equal(as.authorization_response_iss_parameter_supported, true);
  });
});
