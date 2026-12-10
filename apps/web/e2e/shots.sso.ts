// Screenshot fixtures of #126: the org security and SSO settings, the account's two-factor section (on, enrolling)
// and the org gate. Deterministic relative to now, with a long issuer and an unverified domain mixed in.
import type { Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const ORIGIN = "https://ket.acme.example";

const conn = (o: Record<string, unknown>) => ({
  protocol: "oidc",
  has_client_secret: true,
  scopes: "openid email profile",
  token_auth: "client_secret_basic",
  email_claim: "email",
  name_claim: "name",
  groups_claim: "groups",
  role_map: {},
  require_email_verified: true,
  allowed_domains: [],
  jit_enabled: true,
  default_role: "member",
  enforced: false,
  enabled: true,
  redirect_uri: `${ORIGIN}/oauth/oidc/callback`,
  sign_in_path: "/api/v1/session/sso/acme",
  created_at: ago(60 * 24 * 30),
  updated_at: ago(60 * 24 * 2),
  ...o,
});

const connections = {
  connections: [
    conn({
      id: "sso_01okta",
      name: "Okta",
      issuer: "https://acme.okta.com",
      client_id: "0oa1b2c3d4e5f6g7h8i9",
      enforced: true,
      role_map: { "ket-admins": "admin", "ket-viewers": "viewer" },
      allowed_domains: ["acme.com", "acme.co.uk"],
      last_login_at: ago(14),
    }),
    conn({
      id: "sso_02keycloak",
      name: "Keycloak (contractors, staging realm for the EU subsidiary)",
      issuer:
        "https://login.contractors.eu-subsidiary.acme-group.example/realms/contractors-staging",
      client_id: "ket-dashboard",
      enabled: false,
      last_login_at: null,
    }),
  ],
  next: null,
};

const domains = {
  domains: [
    {
      id: "dom_01",
      domain: "acme.com",
      txt_record: "ket-verification=Zm9vYmFyYmF6cXV4cXV1eA",
      verified: true,
      verified_at: ago(60 * 24 * 20),
      checked_at: ago(60 * 24 * 20),
      created_at: ago(60 * 24 * 21),
    },
    {
      id: "dom_02",
      domain: "contractors.eu-subsidiary.acme-group.example",
      txt_record: "ket-verification=cXV1eGJhcmJhemZvb3F1eA",
      verified: false,
      verified_at: null,
      checked_at: ago(3),
      created_at: ago(10),
    },
  ],
};

const sessions = { items: [] };
const twoFactorOn = {
  enabled: true,
  enabled_at: ago(60 * 24 * 40),
  recovery_codes_left: 7,
  required_by: ["acme"],
};

/** `ME` comes in as an argument: the manifest imports this module. */
export const ssoShots = (ME: Record<string, unknown>): Shot[] => [
  {
    area: "sso",
    name: "org-security",
    route: "/acme/settings/security",
    ops: {
      "org_security.get": {
        require_2fa: true,
        sso_enforced: true,
        members: 6,
        members_without_2fa: 2,
      },
    },
  },
  {
    area: "sso",
    name: "org-sso",
    route: "/acme/settings/sso",
    ops: { "sso_connections.list": connections, "verified_domains.list": domains },
  },
  {
    area: "sso",
    name: "org-sso-empty",
    route: "/acme/settings/sso",
    ops: {
      "sso_connections.list": { connections: [], next: null },
      "verified_domains.list": { domains: [] },
    },
  },
  {
    area: "sso",
    name: "org-sso-new",
    route: "/acme/settings/sso",
    ops: { "sso_connections.list": connections, "verified_domains.list": domains },
    click: "New connection",
  },
  {
    area: "sso",
    name: "account-2fa-on",
    route: "/account/security",
    me: { ...ME, two_factor: twoFactorOn },
    requests: { "GET /me/sessions": sessions },
  },
  {
    area: "sso",
    name: "account-2fa-enrol",
    route: "/account/security",
    me: {
      ...ME,
      two_factor: {
        enabled: false,
        enabled_at: null,
        recovery_codes_left: 0,
        required_by: ["acme"],
      },
    },
    requests: {
      "GET /me/sessions": sessions,
      "POST /me/2fa/setup": {
        secret: "JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP",
        uri: "otpauth://totp/Ket:ada%40example.com?algorithm=SHA1&digits=6&issuer=Ket&period=30&secret=JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP",
        enrollment: "sealed",
      },
    },
    play: async (page) => {
      await page.getByRole("button", { name: "Turn on", exact: true }).click();
      await page.getByText("Setup key").first().waitFor();
    },
  },
  {
    area: "sso",
    name: "org-gate-2fa",
    route: "/acme/settings/general",
    me: { ...ME, org_gates: { acme: "two_factor_required" } },
    waitFor: "Acme Inc requires two-factor sign-in",
  },
  {
    area: "sso",
    name: "org-gate-sso",
    route: "/acme/app/production",
    me: { ...ME, org_gates: { acme: "sso_required" } },
    waitFor: "Acme Inc requires single sign-on",
  },
  ...(["login", "login-sso"] as const).map((name) => ({
    area: "sso",
    name,
    route: "/login",
    me: null,
    instance: { auth_methods: ["password", "sso"] },
    clicks: name === "login-sso" ? ["Continue with SSO"] : [],
  })),
  {
    area: "sso",
    name: "login-sso-error",
    route: "/login?sso_error=sso_domain_not_allowed",
    me: null,
    instance: { auth_methods: ["password", "sso"] },
  },
];
