// Screenshot fixtures of the settings, compliance and admin area (OXU-335 / OXU-339): org, account, project and
// env settings, webhooks, exports, compliance and instance admin. Realistic mocked Op outputs, deterministic
// relative to now, with worst-case rows (long names, non-Latin text, zero counts) mixed in.
import type { Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const ahead = (days: number) => new Date(Date.now() + days * 86_400_000).toISOString();
const ORG = "org_acme";
const APP = "prj_app";
const WEB = "prj_web";

const members = [
  ["mem_1", "ada@example.com", "Ada Lovelace", "owner", [], false, 900_000],
  ["mem_2", "grace@example.com", "Grace Hopper", "admin", [], false, 600_000],
  [
    "mem_3",
    "linus.torvalds.with.a.very.long.address@contractors.example.com",
    "Linus Benedict Torvalds-Sørensen the Third",
    "member",
    [
      [APP, "developer"],
      [WEB, "analyst"],
    ],
    false,
    120_000,
  ],
  ["mem_4", "yuki@example.jp", "山田 由紀", "member", [[APP, "project_admin"]], false, 40_000],
  ["mem_5", "viewer@example.com", null, "viewer", [], false, 9_000],
  ["mem_6", "former@example.com", "Former Contractor", "member", [[WEB, "viewer"]], true, 300_000],
].map(([id, email, name, role, grants, disabled, mins]) => ({
  id,
  email,
  name,
  role,
  disabled,
  grants: (grants as string[][]).map(([project_id, r]) => ({ project_id, role: r })),
  created_at: ago(mins as number),
}));

const key = (o: Record<string, unknown>) => ({
  description: null,
  org_id: ORG,
  env_id: null,
  member_id: null,
  grants: null,
  scopes: [],
  ip_allow: [],
  surfaces: ["rest", "mcp", "git", "sdk"],
  expires_at: null,
  revoked_at: null,
  last_used_at: null,
  last_used_ip: null,
  family_id: null,
  rotated_from: null,
  exceeds_creator: false,
  created_at: ago(60 * 24 * 40),
  ...o,
});

export const KEYS = [
  key({
    id: "key_ci",
    kind: "sat",
    name: "CI deploys",
    description: "GitHub Actions: deploys scripts on merge to main",
    display_prefix: "ket_sat_3fA9",
    grants: [
      { perm: "scripts:deploy", projects: [APP], envs: ["env_staging", "env_production"] },
      { perm: "flags:write", projects: [APP], envs: ["env_staging"] },
    ],
    surfaces: ["rest", "git"],
    ip_allow: ["203.0.113.0/24"],
    expires_at: ahead(64),
    last_used_at: ago(12),
    last_used_ip: "203.0.113.7",
  }),
  key({
    id: "key_backend",
    kind: "sk",
    name: "Backend (production)",
    display_prefix: "ket_sk_9QzL",
    env_id: "env_production",
    grants: [{ role: "developer", projects: [APP], envs: ["env_production"] }],
    surfaces: ["sdk"],
    expires_at: ahead(12),
    last_used_at: ago(1),
    last_used_ip: "10.0.4.21",
    rotated_from: "key_backend_old",
  }),
  key({
    id: "key_backend_old",
    kind: "sk",
    name: "Backend (production) — previous",
    display_prefix: "ket_sk_1aBc",
    env_id: "env_production",
    surfaces: ["sdk"],
    expires_at: ahead(1),
    last_used_at: ago(3),
    last_used_ip: "10.0.4.22",
    family_id: "fam_1",
  }),
  key({
    id: "key_ios",
    kind: "pk",
    name: "iOS app",
    display_prefix: "ket_pk_ios7",
    env_id: "env_production",
    surfaces: ["sdk"],
    last_used_at: ago(0.2),
    last_used_ip: "198.51.100.23",
  }),
  key({
    id: "key_analytics",
    kind: "sat",
    name: "Warehouse sync with an exceptionally long descriptive name for the nightly job",
    display_prefix: "ket_sat_Wh01",
    grants: [{ role: "analyst", projects: "*", envs: "*" }],
    surfaces: ["rest"],
    exceeds_creator: true,
    expires_at: ahead(200),
    last_used_at: ago(60 * 24 * 45),
  }),
  key({
    id: "key_old",
    kind: "sat",
    name: "Old Zapier hook",
    display_prefix: "ket_sat_zap1",
    grants: [{ perm: "events:write", projects: [WEB], envs: "*" }],
    surfaces: ["rest"],
    revoked_at: ago(60 * 24 * 3),
  }),
];

const sessions = {
  items: [
    {
      id: "mss_1",
      ip: "203.0.113.7",
      user_agent:
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15",
      inserted_at: ago(60 * 24 * 2),
      last_seen_at: ago(0.5),
      expires_at: ahead(12),
      current: true,
    },
    {
      id: "mss_2",
      ip: "198.51.100.40",
      user_agent:
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36",
      inserted_at: ago(60 * 24 * 6),
      last_seen_at: ago(60 * 5),
      expires_at: ahead(8),
      current: false,
    },
    {
      id: "mss_3",
      ip: "2001:db8::42",
      user_agent:
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1",
      inserted_at: ago(60 * 24 * 9),
      last_seen_at: ago(60 * 26),
      expires_at: ahead(5),
      current: false,
    },
  ],
};

export const SETTINGS_SHOTS: Shot[] = [
  {
    area: "settings",
    name: "org-general",
    route: "/acme/settings/general",
    ops: {
      "orgs.get": {
        id: ORG,
        slug: "acme",
        name: "Acme Inc",
        inserted_at: ago(60 * 24 * 400),
        updated_at: ago(60 * 24 * 3),
      },
    },
  },
  {
    area: "settings",
    name: "members",
    route: "/acme/settings/members",
    ops: { "members.list": { members, next: null } },
  },
  {
    area: "settings",
    name: "api-keys",
    route: "/acme/settings/api-keys",
    ops: { "keys.list": { keys: KEYS, next: null } },
  },
  {
    area: "settings",
    name: "api-keys-empty",
    route: "/acme/settings/api-keys",
    ops: { "keys.list": { keys: [], next: null } },
  },
  {
    area: "settings",
    name: "account-tokens",
    route: "/account/tokens",
    ops: {
      "keys.list": {
        keys: [
          key({
            id: "pat_1",
            kind: "pat",
            name: "laptop",
            display_prefix: "ket_pat_Lp01",
            member_id: "mem_1",
            expires_at: ahead(300),
            last_used_at: ago(30),
            last_used_ip: "203.0.113.7",
          }),
          key({
            id: "pat_2",
            kind: "pat",
            name: "Claude Code (MCP)",
            display_prefix: "ket_pat_Mc02",
            member_id: "mem_1",
            grants: [{ perm: "mcp:connect" }, { role: "developer", projects: [APP], envs: "*" }],
            surfaces: ["mcp"],
            expires_at: ahead(20),
          }),
        ],
        next: null,
      },
    },
  },
  {
    area: "settings",
    name: "account-security",
    route: "/account/security",
    requests: { "GET /me/sessions": sessions },
  },
  { area: "settings", name: "account-profile", route: "/account/profile" },
  { area: "settings", name: "account-appearance", route: "/account/appearance" },
];
