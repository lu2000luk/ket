// Screenshot fixtures of the settings, compliance and admin area (OXU-335 / OXU-339): org, account, project and
// env settings, webhooks, exports, compliance and instance admin. Realistic mocked Op outputs, deterministic
// relative to now, with worst-case rows (long names, non-Latin text, zero counts) mixed in.
import type { Shot } from "./shots.manifest";
import { SELF_OPS } from "./shots.nodes";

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

/** the instance settings, one per input kind */
const instanceSettings = {
  restart_allowed: true,
  settings: [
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
      value: false,
      default: false,
      source: "env",
      restart: false,
    },
  ],
};

const analyticsInfo = {
  backend: "clickhouse",
  backends: ["clickhouse"],
  version: "25.8.33.6",
  database: "ket",
  configured: true,
  reachable: true,
  running: true,
  dialects: ["ketql", "clickhouse"],
  capabilities: { cluster: false, native_ttl: true, rollups: "mv", server_export: ["s3"] },
  freeze: { available: true, frozen: false, since: null, by: null },
  janitor: null,
  backup: { last_run_at: "2026-11-28T03:00:00Z", status: "succeeded" },
};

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
    name: "account-tokens-new",
    route: "/account/tokens",
    ops: { "keys.list": { keys: [], next: null } },
    click: "New token",
  },
  {
    area: "settings",
    name: "account-tokens-created",
    route: "/account/tokens",
    ops: {
      "keys.list": { keys: [], next: null },
      "keys.create": key({
        id: "pat_9",
        kind: "pat",
        name: "laptop",
        display_prefix: "ket_pat_Zx91",
        member_id: "mem_1",
        expires_at: ahead(90),
        token: "ket_pat_Zx91mQ8vT2kL0pN4rS6uW8yA1cE3gI5",
      }),
    },
    click: "New token",
    steps: [{ fill: "Name", value: "laptop" }, { click: "Create" }],
  },
  {
    area: "settings",
    name: "api-keys-new",
    route: "/acme/settings/api-keys",
    ops: { "keys.list": { keys: KEYS, next: null } },
    click: "New API key",
  },
  {
    area: "settings",
    name: "api-keys-new-filled",
    route: "/acme/settings/api-keys",
    ops: { "keys.list": { keys: KEYS, next: null } },
    click: "New API key",
    steps: [{ click: "Deploy scripts" }, { click: "Add a grant" }, { click: "Date" }],
  },
  {
    area: "settings",
    name: "api-keys-new-picker",
    route: "/acme/settings/api-keys",
    ops: { "keys.list": { keys: KEYS, next: null } },
    click: "New API key",
    play: async (page) => {
      await page.getByRole("combobox", { name: /^Permission or role of row 1/ }).click();
      await page.getByPlaceholder("Search permissions").fill("flag");
    },
  },
  {
    area: "settings",
    name: "api-keys-new-where",
    route: "/acme/settings/api-keys",
    ops: { "keys.list": { keys: KEYS, next: null } },
    click: "New API key",
    play: async (page) => {
      const where = page.getByRole("combobox", { name: /^Where row 1 applies/ });
      await where.click();
      await page
        .getByRole("option", { name: /Production$/ })
        .first()
        .click();
      await page
        .getByRole("option", { name: /Staging$/ })
        .first()
        .click();
      await page.getByRole("option", { name: /Dev$/ }).first().click();
      await page.keyboard.press("Escape");
      await page.getByRole("combobox", { name: "Name kind of row 1" }).click();
      await page.getByRole("option", { name: "Flag key" }).click();
      await page.getByLabel("Name patterns of row 1").fill("checkout-*");
      await page.keyboard.press("Enter");
      await page.getByLabel("Name patterns of row 1").fill("pricing-experiment-long-name-*");
      await page.keyboard.press("Enter");
      await page.getByRole("combobox", { name: /^Where row 1 applies/ }).click();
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

// --- audit, webhooks, exports, project and env settings -------------------------------------------------------

const auditEntries = [
  [
    "flags.update",
    "member",
    "mem_2",
    "flag",
    "checkout-v2",
    "env_production",
    3,
    { enabled: [false, true] },
  ],
  ["read:dsr.download", "member", "mem_1", "dsr", "dsr_01hx9", "env_production", 14, {}],
  [
    "keys.rotate",
    "service_account",
    "key_ci",
    "api_key",
    "key_backend",
    null,
    52,
    { grace_s: [null, 86400] },
  ],
  [
    "scripts.deploy",
    "agent",
    "agt_7",
    "script",
    "welcome_email_with_a_long_script_name_v2",
    "env_staging",
    130,
    { version: [11, 12], source_hash: ["9f2c…", "a71b…"] },
  ],
  [
    "members.update",
    "member",
    "mem_1",
    "member",
    "mem_4",
    null,
    600,
    { role: ["viewer", "member"] },
  ],
  [
    "environments.update",
    "system",
    "system",
    "environment",
    "env_dev",
    "env_dev",
    2900,
    { retention_days: [365, 90] },
  ],
].map(([op, actor_kind, actor_id, resource_type, resource_id, env_id, mins, changes], i) => ({
  id: `aud_${i}`,
  op,
  actor_kind,
  actor_id,
  on_behalf_of: actor_kind === "agent" ? "mem_2" : null,
  key_id: actor_kind === "service_account" ? "key_ci" : null,
  via: actor_kind === "service_account" ? "rest" : null,
  resource_type,
  resource_id,
  project_id: env_id ? APP : null,
  env_id,
  changes,
  request_id: `req_${1000 + i}`,
  ip: i % 2 ? "203.0.113.7" : null,
  user_agent: null,
  at: ago(mins as number),
}));

const days = (n: number) =>
  Array.from({ length: n }, (_, i) =>
    new Date(Date.now() - (i + 1) * 86_400_000).toISOString().slice(0, 10),
  );

const sinks = [
  {
    id: "asi_1",
    name: "SIEM",
    kind: "webhook",
    config: { url: "https://siem.example.com/ingest/ket" },
    enabled: true,
    delivered_count: 184_220,
    last_delivered_at: ago(1),
    failures: 0,
    last_error: null,
    has_secret: true,
    created_at: ago(60 * 24 * 90),
  },
  {
    id: "asi_2",
    name: "Archive (S3)",
    kind: "s3",
    config: { url: "s3://acme-audit/ket" },
    enabled: true,
    delivered_count: 9_812,
    last_delivered_at: ago(60 * 7),
    failures: 4,
    last_error: "403 AccessDenied: the bucket policy changed",
    has_secret: true,
    created_at: ago(60 * 24 * 30),
  },
  {
    id: "asi_3",
    name: "Syslog",
    kind: "syslog",
    config: { host: "logs.internal", port: 6514 },
    enabled: false,
    delivered_count: 0,
    last_delivered_at: null,
    failures: 0,
    last_error: null,
    has_secret: false,
    created_at: ago(60 * 24 * 2),
  },
];

const eventTypes = {
  event_types: [
    ["flag.updated", "A flag's rules, variants or state changed"],
    ["flag.toggled", "A flag was turned on or off"],
    ["script.deployed", "A script version went live"],
    ["issue.created", "A new crash issue was opened"],
    ["issue.regressed", "A resolved issue came back"],
    ["export.failed", "A scheduled export run failed"],
  ].map(([type, description]) => ({ type, description, subscribable: true })),
};

const endpoint = (o: Record<string, unknown>) => ({
  org_id: ORG,
  env_id: "env_production",
  description: null,
  enabled: true,
  disabled_reason: null,
  created_at: ago(60 * 24 * 20),
  updated_at: ago(60 * 24 * 2),
  ...o,
});

const endpoints = [
  endpoint({
    id: "whk_1",
    url: "https://hooks.slack.com/services/T000/B000/XXXXXXXX",
    description: "#releases channel",
    events: ["flag.updated", "flag.toggled", "script.deployed"],
  }),
  endpoint({
    id: "whk_2",
    url: "https://api.pagerduty.com/integration/ket/events/v2/enqueue-with-a-long-path",
    events: ["issue.created", "issue.regressed"],
    enabled: false,
    disabled_reason: "410 Gone from the endpoint 50 times in a row",
  }),
  endpoint({ id: "whk_3", url: "https://ci.example.com/ket", events: ["*"] }),
];

const deliveries = {
  deliveries: [
    ["flag.updated", "delivered", 200, 1, 2, null],
    ["script.deployed", "delivered", 204, 1, 30, null],
    ["flag.toggled", "failed", 500, 5, 95, "upstream timed out after 10 s"],
    ["flag.updated", "pending", null, 2, 3, null],
    ["flag.updated", "delivered", 200, 1, 600, null],
  ].map(([type, status, response_status, attempts, mins, error], i) => ({
    id: `wdl_${i}`,
    endpoint_id: "whk_1",
    type,
    status,
    response_status,
    attempts,
    error,
    response_body: response_status === 500 ? '{"error":"timeout"}' : "ok",
    created_at: ago(mins as number),
    last_attempt_at: ago((mins as number) - 0.5),
  })),
  next: null,
};

const incoming = [
  {
    id: "iwh_1",
    env_id: "env_production",
    name: "Stripe",
    scheme: "stripe",
    url: "https://ket.example.com/i/hooks/iwh_1",
    enabled: true,
    description: "Billing events into revenue",
    handlers: ["stripe_revenue"],
    allowed_cidrs: [],
    signature_header: "Stripe-Signature",
    previous_secret_valid_until: null,
    created_at: ago(60 * 24 * 60),
  },
  {
    id: "iwh_2",
    env_id: "env_production",
    name: "GitHub releases",
    scheme: "github",
    url: "https://ket.example.com/i/hooks/iwh_2",
    enabled: false,
    handlers: [],
    allowed_cidrs: ["192.30.252.0/22"],
    created_at: ago(60 * 24 * 10),
  },
];

const destination = (o: Record<string, unknown>) => ({
  env_id: "env_production",
  description: null,
  interval: "hour",
  format: "parquet",
  compression: "zstd",
  tables: ["events"],
  path_template: "{table}/{yyyy}/{mm}/{dd}/{hh}.parquet",
  region: "eu-central-1",
  columns: null,
  filters: null,
  enabled: true,
  next_window_at: ahead(1 / 24),
  created_at: ago(60 * 24 * 40),
  updated_at: ago(60 * 24),
  ...o,
});

const destinations = [
  destination({
    id: "exd_1",
    kind: "s3",
    url: "s3://acme-warehouse/ket/events",
    description: "Snowflake external stage",
    tables: ["events", "users", "sessions"],
  }),
  destination({
    id: "exd_2",
    kind: "gcs",
    url: "gs://acme-bi-exports/ket",
    interval: "day",
    format: "csv",
    tables: ["feedback", "crash_occurrences"],
    enabled: false,
  }),
];

const runs = {
  runs: [
    ["succeeded", 60, 1, null, false],
    ["succeeded", 120, 1, null, false],
    ["failed", 180, 5, "S3 PutObject: 503 SlowDown", false],
    ["running", 2, 1, null, false],
    ["succeeded", 60 * 24 * 3, 2, null, true],
  ].map(([status, mins, attempts, error, backfill], i) => ({
    id: `exr_${i}`,
    destination_id: "exd_1",
    status,
    attempts,
    error,
    backfill,
    window_start: ago((mins as number) + 60),
    window_end: ago(mins as number),
    finished_at: status === "running" ? null : ago((mins as number) - 2),
    rows: 18_200 + i * 1_000,
  })),
  next: null,
};

const adhoc = {
  exports: [
    ["signups_by_week", "csv", "succeeded", 48_210, 30, false],
    ["all_events_2026_q3", "parquet", "running", null, 3, false],
    ["churn_cohort", "jsonl", "failed", null, 600, false],
    ["old_report", "csv", "succeeded", 1_204, 60 * 24 * 9, true],
  ].map(([filename, format, status, rows, mins, expired], i) => ({
    id: `exa_${i}`,
    env_id: "env_production",
    filename,
    format,
    status,
    rows,
    bytes: rows ? (rows as number) * 64 : null,
    error: status === "failed" ? "Code: 241. Memory limit exceeded" : null,
    expired,
    created_by: "mem_1",
    created_at: ago(mins as number),
  })),
  next: null,
};

const environments = {
  environments: [
    ["env_production", "production", "Production", "production", 730, null],
    ["env_staging", "staging", "Staging", "staging", 90, "env_production"],
    ["env_dev", "dev", "Dev", "development", 30, null],
  ].map(([id, slug, name, kind, retention_days, identity_link_env_id]) => ({
    id,
    slug,
    name,
    kind,
    retention_days,
    identity_link_env_id,
    project_id: APP,
  })),
  next: null,
};

export const SETTINGS_SHOTS_2: Shot[] = [
  {
    area: "settings",
    name: "audit",
    route: "/acme/settings/audit",
    ops: {
      "audit.list": { entries: auditEntries, next: null },
      "audit.checkpoints": {
        checkpoints: days(5).map((day, i) => ({
          day,
          entry_count: 1200 - i * 90,
          root_hash: `${(9_871_234_567 * (i + 3)).toString(16)}e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`,
          prev_root_hash: "f4c8996fb92427ae41e4649b934ca495991b7852b855e3b0c44298fc1c149a",
          created_at: ago(60 * 24 * i),
        })),
      },
      "audit_sinks.list": { sinks, next: null },
    },
  },
  {
    area: "settings",
    name: "org-webhooks",
    route: "/acme/settings/webhooks",
    ops: {
      "webhooks.list": { endpoints: endpoints.map((e) => ({ ...e, env_id: null })), next: null },
      "webhooks.event_types": eventTypes,
    },
  },
  {
    area: "settings",
    name: "webhooks",
    route: "/acme/app/production/webhooks",
    ops: {
      "webhooks.list": { endpoints, next: null },
      "webhooks.event_types": eventTypes,
      "incoming_webhooks.list": { endpoints: incoming, next: null },
    },
  },
  {
    area: "settings",
    name: "webhooks-empty",
    route: "/acme/web/dev/webhooks",
    ops: {
      "webhooks.list": { endpoints: [], next: null },
      "webhooks.event_types": eventTypes,
      "incoming_webhooks.list": { endpoints: [], next: null },
    },
  },
  {
    area: "settings",
    name: "webhook",
    route: "/acme/app/production/webhooks/whk_1",
    ops: {
      "webhooks.get": {
        ...endpoints[0],
        health: {
          last_24h: { succeeded: 412, failed: 3, pending: 1 },
          success_rate: 0.9927,
          last_success_at: ago(2),
          last_failure_at: ago(95),
          failing_since: null,
        },
      },
      "webhooks.event_types": eventTypes,
      "webhooks.deliveries": deliveries,
    },
  },
  {
    area: "settings",
    name: "webhook-incoming",
    route: "/acme/app/production/webhooks/incoming/iwh_1",
    ops: {
      "incoming_webhooks.get": incoming[0],
      "incoming_webhooks.deliveries": {
        deliveries: [
          ["received", null, 2],
          ["duplicate", "event id already seen", 9],
          ["rejected", "signature mismatch", 40],
          ["received", null, 300],
        ].map(([status, reason, mins], i) => ({
          id: `iwd_${i}`,
          status,
          reason,
          ip: "54.187.174.169",
          body_bytes: 2_412 + i * 13,
          replay_of: i === 3 ? "iwd_0" : null,
          received_at: ago(mins as number),
        })),
        next: null,
      },
    },
  },
  {
    area: "settings",
    name: "exports",
    route: "/acme/app/production/exports",
    ops: {
      "export_destinations.list": { destinations, next: null },
      "exports.list_adhoc": adhoc,
    },
  },
  {
    area: "settings",
    name: "export-destination",
    route: "/acme/app/production/exports/exd_1",
    ops: { "export_destinations.get": destinations[0], "exports.list": runs },
  },
  {
    area: "settings",
    name: "project-general",
    route: "/acme/app/production/settings/general",
    ops: {
      "projects.get": {
        id: APP,
        org_id: ORG,
        slug: "app",
        name: "Mobile app",
        timezone: "Europe/Rome",
        inserted_at: ago(60 * 24 * 300),
        updated_at: ago(60 * 24),
      },
    },
  },
  {
    area: "settings",
    name: "project-general-copy",
    route: "/acme/app/production/settings/general",
    ops: {
      "projects.get": {
        id: APP,
        org_id: ORG,
        slug: "app",
        name: "Mobile app",
        timezone: "Europe/Rome",
        inserted_at: ago(60 * 24 * 300),
        updated_at: ago(60 * 24),
      },
    },
    // the copy button of the Project ID row, hovered: its "Copy" tooltip
    play: async (page) => {
      await page.getByText("prj_app", { exact: true }).hover();
      await page.getByRole("button", { name: "Copy Project ID" }).hover();
      await page.locator("[data-slot=tooltip-popup]").waitFor();
    },
  },
  {
    area: "settings",
    name: "environments",
    route: "/acme/app/production/settings/environments",
    ops: { "environments.list": environments },
  },
  {
    area: "settings",
    name: "environment-create-custom",
    route: "/acme/app/production/settings/environments",
    ops: { "environments.list": environments },
    play: async (page) => {
      await page.getByRole("button", { name: "Create environment" }).click();
      const sheet = page.getByRole("dialog");
      await sheet.getByRole("combobox", { name: "Kind" }).click();
      await page.getByRole("option", { name: "Custom" }).click();
      await sheet.getByText("Ask for confirmation").waitFor();
    },
  },
  {
    area: "settings",
    name: "environment",
    route: "/acme/app/production/settings/environments/env_staging",
    ops: {
      "environments.get": {
        ...environments.environments[1],
        require_approval: ["scripts:deploy"],
        behaviour: {
          confirm_changes: true,
          production_warnings: false,
          agent_auto_mode: true,
          deploy_elsewhere_first: false,
          bridge_read_only: false,
          lock_secret_redaction: false,
        },
        config_version: 7,
        inserted_at: ago(60 * 24 * 200),
        updated_at: ago(60 * 24 * 3),
      },
      "environments.identity_get": {
        id: "env_staging",
        require_verified_identity: true,
        secrets: [
          { kid: "kid_2026_11_a9f3", created_at: ago(60 * 24 * 12) },
          { kid: "kid_2026_06_77c1", created_at: ago(60 * 24 * 160) },
        ],
      },
    },
  },
  {
    area: "settings",
    name: "ingest",
    route: "/acme/app/production/settings/ingest",
    ops: {
      "ingest.get_settings": {
        store_ip: "truncated",
        bot_policy: "tag",
        primary_source: "import:posthog",
        strict_schema: false,
        blocked_events: ["debug_*", "test_event"],
        event_allowlist: [],
        property_allowlist: [],
        pii_props: { email: "hash" },
        key_settings: {},
      },
      "ingest.list_warnings": {
        warnings: [
          ["unknown_property_type", "purchase", 1_284, 'amount: "12,90" (string, expected number)'],
          ["clock_skew", "$pageview", 312, "timestamp 2026-11-25T09:14:00Z is 3 h in the future"],
          ["payload_too_large", null, 7, "batch of 2.1 MB dropped (limit 1 MB)"],
        ].map(([code, event, count, sample]) => ({
          code,
          event,
          count,
          sample,
          first_seen: ago(60 * 24 * 3),
          last_seen: ago(Math.max(1, (count as number) % 300)),
          libs: ["@ket/js 2.4.1"],
        })),
      },
    },
  },
  {
    area: "settings",
    name: "automation",
    route: "/acme/app/production/settings/automation",
    ops: {
      "script_settings.get": { env_id: "env_production", capture_ok_rate: 0.1 },
      "script_egress.get": {
        block_private_network: true,
        allow_hosts: ["api.stripe.com", "*.slack.com"],
        deny_hosts: [],
      },
      "connector_settings.get": { model_queries: false },
    },
  },
];

// --- compliance and instance admin -----------------------------------------------------------------------------

const PII_CTX = ["event_props", "crash", "breadcrumbs", "feedback", "ai_outbound"];
const dsr = (o: Record<string, unknown>) => ({
  env_id: "env_production",
  jurisdiction: "gdpr",
  reference: null,
  requested_by: "mem_2",
  options: { retain_consent_proof: true, include_derived: true },
  error: null,
  report_url: null,
  export_ready: false,
  export_expires_at: null,
  logically_done_at: null,
  completed_at: null,
  tasks: [],
  ...o,
});
const dsrs = [
  dsr({
    id: "dsr_01jab7k2",
    type: "erase",
    status: "processing",
    subject: { kind: "app_user_id", value: "u_4f81a2" },
    reference: "ZD-4411",
    requested_at: ago(60 * 26),
    deadline_at: ahead(28),
    tasks: [
      ["ch:events", "done", 18_230, 1, null],
      ["ch:sessions", "done", 412, 1, null],
      ["pg:users", "done", 1, 1, null],
      ["ch:feedback", "running", null, 1, null],
      ["s3:attachments", "failed", null, 3, "AccessDenied on 2 objects"],
      ["ch:ai_requests", "pending", null, 0, null],
    ].map(([store, state, rows_affected, attempts, error]) => ({
      store,
      state,
      rows_affected,
      attempts,
      error,
    })),
  }),
  dsr({
    id: "dsr_01jab1zz",
    type: "access",
    status: "complete",
    subject: { kind: "email", value: "ada@example.com" },
    requested_at: ago(60 * 24 * 5),
    deadline_at: ahead(25),
    completed_at: ago(60 * 24 * 4),
    export_ready: true,
    export_expires_at: ahead(2),
  }),
  dsr({
    id: "dsr_01ja9q01",
    type: "object",
    status: "received",
    subject: { kind: "anonymous_id", value: "anon_7d3e9b2c4a1f" },
    reference: "Ticket 9912 — opted out by email",
    requested_at: ago(60 * 24 * 40),
    deadline_at: ago(60 * 24 * 10),
  }),
  dsr({
    id: "dsr_01ja7rr3",
    type: "rectify",
    status: "failed",
    subject: { kind: "app_user_id", value: "u_19ab" },
    jurisdiction: "ccpa",
    requested_at: ago(60 * 24 * 12),
    deadline_at: ahead(33),
    error: "rectify: property plan is not stored for this user",
  }),
];

const health = {
  ready: true,
  checks: {
    repo: "ok",
    clickhouse: "ok",
    oban: "ok",
    workerd: "ok",
    object_store: "ok",
    vault: "ok",
  },
  details: { clickhouse: { latency_ms: 3 }, workerd: { pool: "4/4" } },
  node: {
    name: "ket@ket-0.ket.svc",
    version: "1.0.0",
    roles: ["web", "ingest", "jobs", "scripts", "ai"],
    failed_roles: [],
    uptime_s: 1_123_400,
    memory_bytes: 912_000_000,
    processes: 4_812,
    schedulers: 8,
    otp_release: "29",
    elixir: "1.20.5",
    admin_port: 9090,
  },
  cluster: {
    nodes: ["ket@ket-0.ket.svc", "ket@ket-1.ket.svc"],
    roles: {
      web: ["ket@ket-0.ket.svc", "ket@ket-1.ket.svc"],
      ingest: ["ket@ket-0.ket.svc", "ket@ket-1.ket.svc"],
      jobs: ["ket@ket-0.ket.svc"],
      scripts: ["ket@ket-0.ket.svc"],
      ai: ["ket@ket-1.ket.svc"],
      git: [],
    },
  },
  queues: [
    ["default", 0, 2, 1, 0, 0],
    ["exports", 3, 12, 1, 2, 0],
    ["webhooks", 14, 0, 4, 1, 0],
    ["dsr", 1, 0, 1, 0, 0],
    ["scripts", 0, 31, 0, 0, 1],
    ["squash", 0, 1, 0, 0, 0],
  ].map(([queue, available, scheduled, executing, retryable, discarded]) => ({
    queue,
    available,
    scheduled,
    executing,
    retryable,
    discarded,
  })),
};

const vault = {
  backend: "kms",
  active_kid: "vk_2026_11",
  keyring: ["vk_2026_11", "vk_2026_05"],
  kms: { provider: "aws", key: "arn:aws:kms:eu-central-1:123456789012:key/1a2b3c" },
  kids: [
    { kid: "vk_2026_11", values: 1_204, current: true, known: true },
    { kid: "vk_2026_05", values: 88, current: false, known: true },
  ],
  rewrap_pending: 88,
  unsealed: 0,
  unreadable: 0,
};

export const SETTINGS_SHOTS_3: Shot[] = [
  {
    area: "settings",
    name: "consent",
    route: "/acme/app/production/compliance/consent",
    ops: {
      "consent_configs.get": {
        env_id: "env_production",
        mode: "auto",
        enforcement: "strict",
        region_overrides: { US: "opt_out" },
        region_map: { EU: "opt_in", UK: "opt_in", BR: "opt_in", US: "opt_out", default: "opt_out" },
      },
      "consent_records.list": {
        records: [
          ["u_4f81a2", ["analytics", "marketing"], false, "banner", "DE", 3],
          [null, [], true, "gpc", "US-CA", 40],
          ["u_19ab", ["analytics"], false, "api", "FR", 180],
          [null, ["analytics", "ai", "marketing", "crash_reports"], false, "banner", "IT", 900],
        ].map(([user, granted, gpc, source, region, mins], i) => ({
          id: `cr_${i}`,
          app_user_id: user,
          anonymous_id: user ? null : `anon_${i}a7f3`,
          granted,
          gpc,
          source,
          region,
          mode: "opt_in",
          policy_version: "2026-09",
          banner_version: "v4",
          ts: ago(mins as number),
        })),
        next: null,
      },
    },
  },
  {
    area: "settings",
    name: "pii",
    route: "/acme/app/production/compliance/pii",
    ops: {
      "privacy_settings.get": {
        env_id: "env_production",
        ip_mode: "truncate",
        geo_precision: "city",
        ua_mode: "parsed",
      },
      "pii_rules.list": {
        env_id: "env_production",
        production: true,
        detectors: [
          ["email", "contact", true, true, false],
          ["phone", "contact", true, true, false],
          ["credit_card", "secret", true, true, true],
          ["iban", "secret", true, false, false],
          ["jwt", "secret", true, true, true],
          ["order_ref", "identifier", false, true, false, "ORD-\\d{6}"],
        ].map(([name, cls, builtin, enabled, locked, pattern]) => ({
          name,
          class: cls,
          builtin,
          enabled,
          locked,
          pattern: pattern ?? null,
        })),
        actions: {
          secret: Object.fromEntries(
            PII_CTX.map((c) => [c, c === "crash" ? "drop_event" : "redact"]),
          ),
          contact: Object.fromEntries(
            PII_CTX.map((c) => [c, c === "feedback" ? "flag_only" : "redact"]),
          ),
          identifier: Object.fromEntries(PII_CTX.map((c) => [c, "hash"])),
        },
        next: null,
      },
      "pii_findings.list": {
        findings: [
          ["event_props", "email", "contact", "redact", "/properties/note", 4],
          ["feedback", "phone", "contact", "flag_only", "/text", 60],
          [
            "breadcrumbs",
            "jwt",
            "secret",
            "redact",
            "/breadcrumbs/3/data/headers/authorization",
            220,
          ],
        ].map(([context, detector, cls, action, path, mins], i) => ({
          id: `pf_${i}`,
          context,
          detector,
          class: cls,
          action,
          path,
          ref: `evt_${i}9f2`,
          inserted_at: ago(mins as number),
        })),
        next: null,
      },
    },
  },
  {
    area: "settings",
    name: "retention",
    route: "/acme/app/production/compliance/retention",
    ops: {
      "retention_policies.list": {
        policies: [
          ["events", "ClickHouse events, sessions", 730, 365, false],
          ["crashes", "ClickHouse crash occurrences, minidumps in object storage", 90, 90, false],
          ["feedback", "ClickHouse feedback, attachments", 365, 365, false],
          ["ai_requests", "ClickHouse AI request log", 30, 90, true],
          ["consent_records", "Postgres consent proof ledger", 1825, 1825, false],
          ["audit", "Postgres audit log", null, null, false],
        ].map(([data_kind, stores, days, default_days, custom]) => ({
          env_id: "env_production",
          data_kind,
          stores,
          days,
          default_days,
          custom,
          min_days: 1,
          max_days: 3650,
          updated_at: ago(60 * 24 * 9),
        })),
        next: null,
      },
    },
  },
  {
    area: "settings",
    name: "requests",
    route: "/acme/app/production/compliance/requests",
    ops: { "dsr.list": { requests: dsrs, next: null } },
  },
  {
    area: "settings",
    name: "request",
    route: "/acme/app/production/compliance/requests/dsr_01jab7k2",
    ops: { "dsr.get": dsrs[0] },
  },
  {
    area: "settings",
    name: "encryption",
    route: "/acme/app/production/compliance/encryption",
    ops: {
      "env_data_keys.list": {
        encrypted_kinds: ["attachments", "minidumps", "exports", "dsr_exports"],
        keys: [
          ["odk_7f2a", "active", "vk_2026_11", 12],
          ["odk_19c4", "retired", "vk_2026_05", 200],
        ].map(([kid, state, wrap_kid, days]) => ({
          kid,
          state,
          wrap_kid,
          created_at: ago(60 * 24 * (days as number)),
          updated_at: ago(60 * 24 * 2),
        })),
      },
      "vault.status": vault,
    },
  },
  {
    area: "settings",
    name: "kit",
    route: "/acme/app/production/compliance/kit",
    ops: {
      "compliance.controls": {
        controls: [
          [
            "CC6.1",
            "Access control",
            "Role-based access with org, project and key grants",
            "built",
            "CC6.1",
            ["A.5.15", "A.8.2"],
            ["roles.json", "keys.csv"],
          ],
          [
            "CC6.6",
            "Encryption",
            "Data keys per environment, KMS-wrapped vault keys",
            "built",
            "CC6.6",
            ["A.8.24"],
            ["vault.json"],
          ],
          [
            "CC7.2",
            "Monitoring",
            "Audit log with daily hash-chain checkpoints and sinks",
            "built",
            "CC7.2",
            ["A.8.15"],
            ["audit_checkpoints.csv"],
          ],
          [
            "CC8.1",
            "Change management",
            "Deploy requests and approvals on protected environments",
            "partial",
            "CC8.1",
            ["A.8.32"],
            ["approvals.csv"],
          ],
          [
            "A1.2",
            "Backups",
            "Database and object storage backups (your infrastructure)",
            "operator",
            "A1.2",
            ["A.8.13"],
            [],
          ],
        ].map(([id, area, control, status, tsc, iso, evidence]) => ({
          id,
          area,
          control,
          status,
          tsc,
          iso,
          evidence,
        })),
      },
      "compliance.subprocessors": {
        items: [
          ["Hosting", "Your infrastructure", null, "Runs Ket and stores all data", "All", null],
          [
            "AI",
            "OpenAI",
            "api.openai.com",
            "AI proxy upstream (only prompts you send)",
            "Prompts, completions",
            "US",
          ],
          [
            "Email",
            "Postmark",
            "api.postmarkapp.com",
            "Transactional email",
            "Email addresses",
            "US",
          ],
        ].map(([category, name, host, purpose, data, region]) => ({
          category,
          name,
          host,
          purpose,
          data,
          region,
        })),
        markdown:
          "| Name | Purpose | Data |\n|---|---|---|\n| OpenAI | AI proxy upstream | Prompts, completions |\n| Postmark | Transactional email | Email addresses |",
      },
      "compliance.privacy_notice": {
        markdown:
          "## Analytics\n\nWe use Ket, hosted on our own servers, to understand how the app is used. IP addresses are truncated; we keep events for 730 days.",
      },
    },
  },
  {
    area: "settings",
    name: "admin-nodes",
    route: "/admin",
    ops: { "admin.health": health, ...SELF_OPS },
  },
  {
    area: "settings",
    name: "revenue-rates",
    route: "/acme/app/production/settings/revenue",
    ops: {
      "revenue_settings.get": {
        reporting_currency: "EUR",
        fx_rates: {},
        default_rates: { EUR: 1, USD: 1.0842, GBP: 0.8571, JPY: 162.31, CHF: 0.9563 },
      },
      "revenue_sources.list": { sources: [], next: null },
    },
    play: async (page) => {
      await page.getByRole("button", { name: "Built-in exchange rates" }).click();
      await page.getByRole("tree", { name: "Built-in exchange rates" }).waitFor();
    },
  },
  {
    area: "settings",
    name: "admin-health",
    route: "/admin/health",
    ops: { "admin.health": health, "instance.analytics_info": analyticsInfo },
  },
  {
    area: "settings",
    name: "admin-queues",
    route: "/admin/queues",
    ops: { "admin.health": health },
  },
  {
    area: "settings",
    name: "admin-network",
    route: "/admin/network",
    ops: {
      "proxy_settings.get": {
        settings: [
          {
            key: "trusted_proxies",
            env_var: "KET_TRUSTED_PROXIES",
            type: "list",
            value: ["cloudflare", "10.0.0.0/8"],
            default: [],
            source: "instance",
            restart: false,
          },
          {
            key: "client_ip_headers",
            env_var: "KET_CLIENT_IP_HEADERS",
            type: "list",
            value: ["auto"],
            default: ["auto"],
            source: "default",
            restart: false,
          },
          {
            key: "geo_headers",
            env_var: "KET_GEO_HEADERS",
            type: "enum",
            options: ["auto", "off", "cloudflare", "vercel", "cloudfront", "fastly", "custom"],
            value: "auto",
            default: "auto",
            source: "default",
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
          {
            key: "proxy_ranges_auto_update",
            env_var: "KET_PROXY_RANGES_AUTO_UPDATE",
            type: "bool",
            value: true,
            default: true,
            source: "default",
            restart: false,
          },
        ],
        trusted_cidrs: ["10.0.0.0/8"],
        presets: [
          ["cloudflare", true, 22, "fetched", "2026-12-03T04:29:00Z", null],
          ["fastly", false, 24, "bundled", "2026-12-03T12:36:00Z", null],
          ["cloudfront", false, 89, "fetched", "2026-12-02T04:29:00Z", "HTTP 503"],
          ["vercel", false, 1, "listed", null, null],
          ["akamai", false, 1, "listed", null, null],
          ["private", false, 7, "fixed", null, null],
        ].map(([name, active, ranges, source, fetched_at, error]) => ({
          name,
          active,
          ranges,
          source,
          fetched_at,
          error,
          headers: [],
          geo: null,
        })),
        client_ip_headers: [
          "cf-connecting-ipv6",
          "cf-connecting-ip",
          "true-client-ip",
          "forwarded",
          "x-forwarded-for",
        ],
        geo_headers: "auto",
        geo_source: "headers_then_geoip",
        auto_update: true,
        deprecated_alias: false,
        request: {
          peer: "2400:cb00:2049:1::a29f:1804",
          trusted: true,
          preset: "cloudflare",
          presets: ["cloudflare"],
          header: "cf-connecting-ip",
          client_ip: "203.0.113.7",
          scheme: "https",
          geo: { country_code: "DE", region_code: "BE", region: "Berlin", city: "Berlin" },
        },
      },
    },
  },
  {
    area: "settings",
    name: "admin-settings",
    route: "/admin/settings",
    ops: {
      "instance.analytics_info": analyticsInfo,
      "instance_settings.get": instanceSettings,
      "admin.config": {
        config: {
          KET_PUBLIC_URL: "https://ket.example.com",
          KET_ROLES: "web,ingest,jobs,scripts,ai",
          KET_DB: "postgres",
          DATABASE_URL: "postgres://ket:[redacted]@db:5432/ket",
          KET_CLICKHOUSE_URL: "http://clickhouse:8123",
          KET_SECRET_KEY_BASE: "[redacted]",
          KET_RETENTION_DEFAULT_DAYS: 365,
          KET_SMTP: null,
        },
        env_vars: ["KET_PUBLIC_URL", "KET_ROLES", "KET_DB", "DATABASE_URL", "KET_CLICKHOUSE_URL"],
      },
      "vault.status": vault,
      "plugins.list": {
        dir: "/var/lib/ket/plugins",
        enabled: true,
        plugins: [
          {
            path: "/var/lib/ket/plugins/acme_sso",
            app: "acme_sso",
            vsn: "0.3.1",
            status: "loaded",
            hooks: ["auth.login", "auth.logout"],
            error: null,
          },
          {
            path: "/var/lib/ket/plugins/broken",
            app: "legacy_exporter",
            vsn: "0.1.0",
            status: "error",
            hooks: [],
            error: "undefined function :exporter.start/0",
          },
        ],
      },
    },
  },
  // owner item 17: kind values as logo + cased label (KindLabel) in lists and detail headers
  {
    area: "kinds",
    name: "connectors",
    route: "/acme/app/production/connectors",
    ops: {
      "connectors.list": {
        connectors: [
          ["con_1", "orders_db", "postgres"],
          ["con_2", "sessions_cache", "redis"],
          ["con_3", "catalog", "mongodb"],
          ["con_4", "warehouse", "clickhouse"],
          ["con_5", "billing_api", "http"],
        ].map(([id, name, kind]) => ({
          id,
          name,
          kind,
          description: null,
          updated_at: "2026-11-28T09:30:00Z",
        })),
        next: null,
      },
    },
  },
  {
    area: "kinds",
    name: "connector",
    route: "/acme/app/production/connectors/con_1",
    ops: {
      "connectors.get": {
        id: "con_1",
        name: "orders_db",
        kind: "postgres",
        description: "Orders replica",
        environments: [],
        updated_at: "2026-11-28T09:30:00Z",
      },
    },
  },
  {
    area: "kinds",
    name: "configs",
    route: "/acme/app/production/configs",
    ops: {
      "config_vars.resolve": {
        vars: {
          checkout_timeout_ms: 3000,
          support_email: "help@example.com",
          beta_enabled: false,
          pricing: { pro: 20 },
        },
      },
      "config_vars.list": {
        config_vars: [
          ["checkout_timeout_ms", "number", 3000],
          ["support_email", "string", "help@example.com"],
          ["beta_enabled", "boolean", false],
          ["pricing", "json", { pro: 20 }],
        ].map(([key, type, def]) => ({ key, type, default: def, description: null, values: [] })),
        next: null,
      },
    },
  },
];
