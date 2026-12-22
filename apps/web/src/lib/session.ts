// Session and bootstrap (08 §2.6, §2.8) over KetWeb.Session: `/me`, `/instance`, sign-in/out, sudo re-auth.
import { type QueryClient, queryOptions } from "@tanstack/react-query";
import type { Api } from "./api";
import { forgetHeights } from "./held-heights";

export type EnvKind = "production" | "staging" | "development" | "custom";
/** The behaviour switches an environment's kind implies (server: Ket.Tenancy.EnvBehaviour). */
export const ENV_SWITCHES = [
  "confirm_changes",
  "production_warnings",
  "agent_auto_mode",
  "deploy_elsewhere_first",
  "bridge_read_only",
  "lock_secret_redaction",
] as const;
export type EnvSwitch = (typeof ENV_SWITCHES)[number];
export interface MeEnv {
  id: string;
  slug: string;
  name: string;
  kind: EnvKind;
  /** the switches in effect */
  behaviour?: Partial<Record<EnvSwitch, boolean>>;
}

/** The switches `kind` implies: production is strict, every other kind relaxed. */
export function switchDefaults(kind: string | undefined): Record<EnvSwitch, boolean> {
  const prod = kind === "production";
  return {
    confirm_changes: prod,
    production_warnings: prod,
    agent_auto_mode: !prod,
    deploy_elsewhere_first: prod,
    bridge_read_only: prod,
    lock_secret_redaction: prod,
  };
}

/** Whether switch `key` is on for `env` (the kind's default when the server sent none). */
export function envSwitch(
  env: { kind?: string; behaviour?: Partial<Record<EnvSwitch, boolean>> } | undefined,
  key: EnvSwitch,
): boolean {
  return env?.behaviour?.[key] ?? switchDefaults(env?.kind)[key];
}
export interface MeProject {
  id: string;
  slug: string;
  name: string;
  timezone: string;
  role: string | null;
  permissions: string[];
  environments: MeEnv[];
}
export interface MeOrg {
  id: string;
  slug: string;
  name: string;
  role: string;
  permissions: string[];
  projects: MeProject[];
}
export interface Me {
  member: { id: string; email: string; name: string | null };
  orgs: MeOrg[];
  csrf_token: string;
  session: {
    id: string;
    expires_at: string;
    sudo_until: string | null;
    auth_method?: "password" | "sso";
  };
  two_factor?: TwoFactorStatus;
  /** orgs this session may not act in yet, by slug (08 §2.8, §9.3) */
  org_gates?: Record<string, "sso_required" | "two_factor_required">;
  /** dashboard feature flags (08 §2.6) */
  features: Record<string, boolean>;
}
export interface TwoFactorStatus {
  enabled: boolean;
  enabled_at: string | null;
  recovery_codes_left: number;
  /** slugs of the orgs that require it */
  required_by: string[];
}
export interface Instance {
  version: string;
  auth_methods: string[];
  setup_required: boolean;
  source_url: string | null;
  /** the docs site when one is set (30 §14.6), else null: the help menu links the source instead */
  docs_url?: string | null;
}
export interface SessionRow {
  id: string;
  ip: string | null;
  user_agent: string | null;
  inserted_at: string;
  last_seen_at: string;
  expires_at: string;
  current: boolean;
}

const remember = (api: Api, me: Me) => {
  api.setCsrf(me.csrf_token);
  return me;
};

export const meQuery = (api: Api) =>
  queryOptions({
    queryKey: ["me"],
    queryFn: async ({ signal }) =>
      remember(api, await api.request<Me>("GET", "/me", undefined, { signal })),
    staleTime: 60_000,
    retry: false,
  });

export const instanceQuery = (api: Api) =>
  queryOptions({
    queryKey: ["instance"],
    queryFn: ({ signal }) => api.request<Instance>("GET", "/instance", undefined, { signal }),
    staleTime: Number.POSITIVE_INFINITY,
  });

export const sessionsQuery = (api: Api) =>
  queryOptions({
    queryKey: ["me.sessions"],
    queryFn: ({ signal }) =>
      api.request<{ items: SessionRow[] }>("GET", "/me/sessions", undefined, { signal }),
  });

/** `second`: the authenticator code or a recovery code, once the first try answered `totp_required`. */
export async function login(
  api: Api,
  qc: QueryClient,
  email: string,
  password: string,
  second?: { code?: string; recovery_code?: string },
) {
  const me = remember(
    api,
    await api.request<Me>("POST", "/session", { email, password, ...second }),
  );
  qc.setQueryData(meQuery(api).queryKey, me);
  return me;
}

/**
 * Where the browser goes to start an org's SSO sign-in (the server redirects to the IdP). `next` must be a relative
 * path; the server checks it again.
 */
export function ssoStartUrl(slug: string, next?: string, loginHint?: string) {
  const q = new URLSearchParams();
  if (next?.startsWith("/") && !next.startsWith("//")) q.set("next", next);
  if (loginHint) q.set("login_hint", loginHint);
  const qs = q.toString();
  return `/api/v1/session/sso/${encodeURIComponent(slug)}${qs ? `?${qs}` : ""}`;
}

export async function logout(api: Api, qc: QueryClient) {
  try {
    await api.request("DELETE", "/session");
  } finally {
    signedOut(api, qc);
    broadcast({ type: "logout" });
  }
}

/** Local half of a sign-out: forget the CSRF token, every cached response and the page heights. */
export function signedOut(api: Api, qc: QueryClient) {
  api.setCsrf(null);
  qc.clear();
  forgetHeights();
}

export async function reauth(api: Api, qc: QueryClient, password: string) {
  const me = remember(api, await api.request<Me>("POST", "/session/reauth", { password }));
  qc.setQueryData(meQuery(api).queryKey, me);
  return me;
}

// Multi-tab (08 §2.8): logout and env switches reach the other tabs.
export type TabMessage = { type: "logout" } | { type: "env"; path: string };
const channel = typeof BroadcastChannel === "undefined" ? null : new BroadcastChannel("ket");
// Node (tests, prerender) must not stay alive for it
(channel as { unref?: () => void } | null)?.unref?.();

export function broadcast(msg: TabMessage) {
  channel?.postMessage(msg);
}

export function onTabMessage(fn: (msg: TabMessage) => void) {
  const h = (e: MessageEvent<TabMessage>) => fn(e.data);
  channel?.addEventListener("message", h);
  return () => channel?.removeEventListener("message", h);
}

/** Whether `perm` is granted (08 §2.6 permission-aware UI); the server still enforces. */
export function can(scope: { permissions: string[] } | undefined, perm: string) {
  return !!scope?.permissions.includes(perm);
}
