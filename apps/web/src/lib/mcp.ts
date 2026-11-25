// The MCP consent screen and approvals (07 §4.7, §4.10): the consent data of `GET /api/v1/oauth/consent`, the
// decision body of `POST /api/v1/oauth/decision`, and small pure helpers the pages and tests share.
import type { Api } from "./api";

export interface ConsentScope {
  scope: string;
  description: string;
  read: boolean;
}
export interface ConsentEnv {
  id: string;
  slug: string;
  name: string;
  kind: string;
}
export interface ConsentOrg {
  id: string;
  slug: string;
  name: string;
  /** the requested scopes this member holds in the org; the rest is shown greyed and not granted */
  held: string[];
  /** false: the org's client allowlist does not list this app's host */
  allowed: boolean;
  projects: { id: string; slug: string; name: string; environments: ConsentEnv[] }[];
}
export interface Consent {
  client: {
    id: string;
    client_id: string;
    name: string;
    host: string | null;
    kind: "cimd" | "dcr" | "preregistered";
    logo_uri: string | null;
    client_uri: string | null;
  };
  redirect_uri: string;
  redirect_host: string | null;
  resource: string;
  scopes: ConsentScope[];
  orgs: ConsentOrg[];
}
export interface Decision {
  approve: boolean;
  org_id?: string;
  env_ids?: string[];
  read_only?: boolean;
}

export const consent = (api: Api, request: string) =>
  api.request<Consent>("GET", `/oauth/consent?${new URLSearchParams({ request })}`);

export const decide = (api: Api, request: string, d: Decision) =>
  api.request<{ redirect_to: string }>("POST", "/oauth/decision", { request, ...d });

/** The first org that accepts the app, else the first org. */
export function defaultOrg(orgs: ConsentOrg[]): ConsentOrg | undefined {
  return orgs.find((o) => o.allowed) ?? orgs[0];
}

/** Which scopes are granted in `org` (held, and only reading ones when read-only), for the list's check marks. */
export function grantedScopes(
  scopes: ConsentScope[],
  org: ConsentOrg | undefined,
  readOnly: boolean,
) {
  const held = new Set(org?.held ?? []);
  return new Set(
    scopes.filter((s) => held.has(s.scope) && (!readOnly || s.read)).map((s) => s.scope),
  );
}

/** The decision body for an approval: `env_ids` only when restricting. */
export function approval(org: ConsentOrg, envIds: string[] | null, readOnly: boolean): Decision {
  return {
    approve: true,
    org_id: org.id,
    read_only: readOnly,
    ...(envIds ? { env_ids: envIds } : {}),
  };
}

/** Only a consent's own redirect (with code or error) leaves the dashboard: http(s) or an app scheme, no script. */
export function safeRedirect(url: string): string | null {
  try {
    const u = new URL(url);
    return /^(javascript|data|vbscript|file):$/i.test(u.protocol) ? null : u.toString();
  } catch {
    return null;
  }
}

/** `oauth_grants.*` output (one connected app). */
export interface Grant {
  id: string;
  member_id: string;
  client: Consent["client"];
  scopes: string[];
  restrictions: { project_ids: string[]; env_ids: string[]; read_only: boolean };
  last_used_at: string | null;
  expires_at: string;
  created_at: string;
}

/** `proposals.*` output (07 §4.7). */
export interface Proposal {
  id: string;
  org_id: string;
  project_id: string | null;
  env_id: string | null;
  source: string;
  tool: string;
  op: string;
  input: Record<string, unknown>;
  dry_run: Record<string, unknown>;
  risk: string;
  policy: "card" | "card_typed" | "form" | "url" | "second_member";
  status: string;
  requested_for: string | null;
  actor_key_id: string | null;
  decided_by: string | null;
  decided_via: string | null;
  decision_note: string | null;
  decided_at: string | null;
  result: Record<string, unknown> | null;
  approve_url: string;
  expires_at: string;
  created_at: string;
  updated_at: string;
}
