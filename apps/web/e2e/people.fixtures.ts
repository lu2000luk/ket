// Mocked Ops of the people and data area's screenshots (users, user detail, events, definitions, properties,
// warnings, cohorts, groups, User Store): deterministic, realistic data with a few worst cases (a long event name,
// a non-Latin name, a 7-digit count, missing fields).
import type { Fixture } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const day = (n: number) => new Date(Date.now() - n * 86_400_000).toISOString().slice(0, 10);

const USERS = [
  ["usr_01jada", "ada@lovelace.dev", "Ada Lovelace", 3, 1_920, "GB", "iOS", "4.2.0", "pro"],
  [
    "usr_01jgrace",
    "grace.hopper@navy.mil",
    "Grace Hopper",
    14,
    1_204,
    "US",
    "macOS",
    "4.2.0",
    "team",
  ],
  ["usr_01jlin", "u_8812", "林 美玲", 42, 877, "TW", "Android", "4.1.3", "pro"],
  ["usr_01jalan", "alan@turing.org", null, 95, 312, "GB", "Windows", "4.1.3", "free"],
  [
    "usr_01jkat",
    "katherine.johnson.with.a.very.long.address@nasa-langley-research.gov",
    "Katherine Johnson",
    180,
    2_310_455,
    "US",
    "iOS",
    "4.2.0",
    "enterprise",
  ],
  ["usr_01jmar", "u_10023", "Margaret Hamilton", 420, 96, "US", "Android", "4.0.9", "free"],
  ["usr_01janon", null, null, 600, 14, "DE", "Linux", null, null],
  ["usr_01jhed", "hedy@lamarr.at", "Hedy Lamarr", 1_440, 501, "AT", "iOS", "4.1.3", "pro"],
  [
    "usr_01jbar",
    "barbara@liskov.mit.edu",
    "Barbara Liskov",
    2_880,
    66,
    "US",
    "macOS",
    "4.0.9",
    "team",
  ],
  ["usr_01jjoan", "u_77", "Joan Clarke", 4_320, 7, null, null, null, "free"],
] as const;

// the users.get / users.list `os` list (02 §9.7) from a raw OS: that OS's app, plus a browser for every other user
// and a server SDK for every third, so lists show one, two and "+n" platforms
const OS_NAMES: Record<string, [string, "mobile" | "desktop"]> = {
  iOS: ["ios", "mobile"],
  Android: ["android", "mobile"],
  macOS: ["macos", "desktop"],
  Windows: ["win32", "desktop"],
  Linux: ["linux", "desktop"],
};
const client = (kind: string, lib: string, extra: Record<string, string | null> = {}) => ({
  kind,
  lib,
  lib_version: lib === "web" ? "1.4.0" : "2.3.1",
  browser: null,
  browser_version: null,
  app_version: null,
  device_model: null,
  ...extra,
});
function platforms(os: string | null, version: string | null, mins: number, n: number, i: number) {
  if (!os) return [];
  const [name, type] = OS_NAMES[os];
  const list: object[] = [
    {
      name,
      type,
      last_use: ago(mins),
      first_use: ago(mins + 90_000),
      event_count: Math.ceil(n * 0.7),
      os_version: type === "mobile" ? "19.1" : "15.2",
      associated_client:
        type === "mobile"
          ? client("app", name === "ios" ? "ket-swift" : "android", {
              app_version: version,
              device_model: name === "ios" ? "iPhone 17 Pro" : "Pixel 9",
            })
          : client("browser", "web", { browser: "Chrome", browser_version: "142.0" }),
    },
  ];
  if (i % 2 === 0 && type === "mobile")
    list.push({
      name: "macos",
      type: "desktop",
      last_use: ago(mins + 600),
      first_use: ago(mins + 80_000),
      event_count: Math.floor(n * 0.2),
      os_version: "15.2",
      associated_client: client("browser", "web", { browser: "Safari", browser_version: "18.2" }),
    });
  if (i % 3 === 0)
    list.push({
      name: "server",
      type: "server",
      last_use: ago(mins + 1_200),
      first_use: ago(mins + 85_000),
      event_count: Math.floor(n * 0.1),
      os_version: null,
      associated_client: client("server", "ket-node"),
    });
  return list;
}

export const users = USERS.map(([user_id, app, name, mins, n, country, os, version, plan], i) => ({
  user_id,
  app_user_id: app,
  first_seen: ago(mins + 60 * 24 * (30 + i * 9)),
  last_seen: ago(mins),
  event_count: n,
  country,
  os: platforms(os, version, mins, n, i),
  last_os: os,
  app_version: version,
  properties: {
    ...(app?.includes("@") ? { email: app } : {}),
    ...(name ? { name } : {}),
    ...(plan ? { plan } : {}),
    ...(i % 3 === 0 ? { seats: 5 + i, company: "Analytical Engines Ltd" } : {}),
  },
}));

const ada = users[0];

const EVENTS = [
  ["$pageview", { $current_url: "https://app.example.com/billing", title: "Billing" }, "/billing"],
  ["checkout_completed", { plan: "pro", amount: 49, currency: "EUR", coupon: null }, "/checkout"],
  ["checkout_started", { plan: "pro", amount: 49 }, "/checkout"],
  [
    "feature_flag_called",
    { $feature_flag: "new-onboarding", $feature_flag_response: "variant-b" },
    null,
  ],
  ["$screen", { $screen_name: "Settings" }, null],
  [
    "search_performed_with_a_very_long_event_name_from_the_legacy_tracker",
    { query: "invoice 2026", results: 12 },
    "/search",
  ],
  ["$identify", { $anon_distinct_id: "anon-7f3a" }, null],
  ["signup_completed", { method: "google" }, "/signup"],
] as const;

export const events = Array.from({ length: 24 }, (_, i) => {
  const [event, properties, pathname] = EVENTS[i % EVENTS.length];
  const u = users[i % 4];
  return {
    uuid: `0190f6a0-0000-7000-8000-${String(i).padStart(12, "0")}`,
    event,
    ts: ago(i * 7 + 1),
    distinct_id: u.app_user_id ?? `anon-${i}`,
    user_id: u.user_id,
    session_id: `${["0193a1e2", "0193b7c4", "0193c9f0"][i % 3]}-5e55-7000-8000-00000000000${i % 3}`,
    properties,
    os: u.last_os,
    browser: i % 2 ? "Safari" : "Chrome",
    device_type: i % 2 ? "Mobile" : "Desktop",
    country: u.country,
    city: i % 2 ? "London" : "Berlin",
    pathname,
    screen_name: pathname ? null : "Settings",
    app_version: u.app_version,
    lib: i % 2 ? "ket-swift" : "ket-js",
    is_bot: i === 9,
  };
});

const profile = {
  ...ada,
  initial_referring_domain: "news.ycombinator.com",
  initial_utm_source: "launch-week",
  distinct_ids: [
    {
      distinct_id: "ada@lovelace.dev",
      first_seen: ago(90_000),
      last_seen: ago(3),
      event_count: 1_640,
    },
    {
      distinct_id: "anon-7f3a91c2",
      first_seen: ago(95_000),
      last_seen: ago(90_000),
      event_count: 280,
    },
  ],
  merged_ids: [
    {
      user_id: "usr_01janon7f3a",
      distinct_id: "anon-7f3a91c2",
      reason: "identify",
      merged_at: ago(90_000),
    },
    { user_id: "usr_01jipad", distinct_id: "ipad-ada", reason: "alias", merged_at: ago(40_000) },
  ],
};

const cohortList = [
  ["coh_pro", "Pro subscribers", "dynamic", "Paying users on the Pro plan", 4_812, 40],
  [
    "coh_churn",
    "At risk of churning",
    "dynamic",
    "No session in 14 days after an active month",
    1_093,
    300,
  ],
  ["coh_beta", "Beta testers", "static", "Hand-picked from the waitlist", 250, 4_000],
  ["coh_eu", "EU users (GDPR)", "dynamic", null, 31_407, 60],
  [
    "coh_long",
    "Enterprise accounts with more than fifty seats and an annual contract signed in 2026",
    "dynamic",
    "Used by the account team's weekly review",
    88,
    1_440,
  ],
] as const;

export const cohorts = cohortList.map(([id, name, kind, description, size, mins]) => ({
  id,
  name,
  kind,
  description,
  definition:
    kind === "dynamic"
      ? {
          match: "all",
          rules: [
            { scope: "user", prop: "plan", op: "eq", value: "pro" },
            { scope: "behavior", event: "checkout_completed", op: "gte", value: 1, days: 30 },
          ],
        }
      : { id_type: "app_user_id", id_count: 250 },
  materializations: [
    {
      env_id: "env_production",
      size,
      version: 12,
      materialized_at: ago(mins),
      last_error: null,
    },
  ],
  updated_at: ago(mins * 3),
}));

const definitions = [
  ["$pageview", "A page was viewed (automatic)", ["web", "core"], true, false, true, 1_482_330, 1],
  [
    "checkout_completed",
    "Payment captured for an order",
    ["revenue"],
    true,
    false,
    false,
    12_408,
    4,
  ],
  [
    "checkout_started",
    "The checkout page opened",
    ["revenue", "funnel"],
    true,
    false,
    false,
    30_112,
    4,
  ],
  ["signup_completed", null, [], false, false, false, 2_906, 31],
  ["feature_flag_called", "SDK evaluated a flag", [], false, true, true, 802_111, 1],
  [
    "search_performed_with_a_very_long_event_name_from_the_legacy_tracker",
    null,
    ["legacy"],
    false,
    false,
    false,
    742,
    2_880,
  ],
  ["$exception", "A captured exception", ["reliability"], true, false, true, 318, 90],
] as const;

const props = [
  ["email", "string", "hash", "The user's email address", 2],
  ["plan", "string", null, "Billing plan: free, pro, team, enterprise", 2],
  ["amount", "number", null, "Order amount in the order currency", 4],
  ["$current_url", "string", null, null, 1],
  ["phone_number", "string", "drop", "Never stored (dropped at ingest)", 600],
  ["coupon", "string", null, null, 1_440],
  ["seats", "number", null, "Seats on the account", 60],
] as const;

const groupRows = [
  ["acme", 41, 12_031, { name: "Acme Inc", plan: "enterprise", seats: 120 }],
  ["initech", 18, 4_120, { name: "Initech", plan: "team", seats: 25 }],
  ["globex", 9, 980, { name: "Globex Corporation", plan: "pro" }],
  ["umbrella-industries-international-holdings", 3, 77, {}],
] as const;

const dailyCounts = Array.from({ length: 60 }, (_, i) => ({
  day: day(59 - i),
  count: Math.max(0, Math.round(30 + 22 * Math.sin(i / 3.1) + (i % 7 === 5 ? -25 : 0))),
}));

export const peopleOps: Record<string, Fixture> = {
  "users.list": { users, next: null },
  "users.get": profile,
  "users.event_counts": {
    events: [
      { event: "$pageview", count: 1_204, last_day: day(0) },
      { event: "checkout_completed", count: 31, last_day: day(0) },
      { event: "checkout_started", count: 44, last_day: day(1) },
      { event: "feature_flag_called", count: 512, last_day: day(0) },
      {
        event: "search_performed_with_a_very_long_event_name_from_the_legacy_tracker",
        count: 9,
        last_day: day(12),
      },
    ],
    daily: dailyCounts,
  },
  "users.devices": {
    devices: [
      {
        device_id: "dev_8c1f2e",
        first_seen: ago(90_000),
        last_seen: ago(3),
        event_count: 1_402,
        os: "iOS",
        os_version: "19.1",
        browser: null,
        device_type: "Mobile",
        device_model: "iPhone 17 Pro",
        app_version: "4.2.0",
      },
      {
        device_id: "dev_40aa71",
        first_seen: ago(60_000),
        last_seen: ago(2_000),
        event_count: 518,
        os: "macOS",
        os_version: "16.2",
        browser: "Safari",
        device_type: "Desktop",
        device_model: null,
        app_version: null,
      },
    ],
  },
  "users.timeline": { events: events.filter((e) => e.user_id === ada.user_id), next: null },
  "users.kv_list": {
    entries: [
      {
        key: "$consent",
        value: { analytics: true, marketing: false },
        version: 2,
        expires_at: null,
      },
      { key: "onboarding.step", value: 4, version: 7, expires_at: null },
      { key: "settings.theme", value: "dark", version: 1, expires_at: null },
      {
        key: "cart.draft",
        value: { items: [{ sku: "PRO-12", qty: 1 }], currency: "EUR" },
        version: 3,
        expires_at: new Date(Date.now() + 2 * 86_400_000).toISOString(),
      },
    ],
    next: null,
  },
  "cohorts.member_of": { cohorts: ["coh_pro", "coh_eu"] },
  "cohorts.list": { cohorts, next: null },
  "groups.of_user": {
    groups: [
      { group_type: "company", group_key: "acme", last_seen: ago(3), event_count: 1_640 },
      { group_type: "workspace", group_key: "ws_design", last_seen: ago(400), event_count: 210 },
    ],
  },
  "experiments.list": {
    experiments: [
      {
        id: "exp_1",
        key: "checkout-v2",
        name: "Checkout v2",
        flag_key: "checkout-v2",
        control_variant: "control",
        status: "running",
      },
      {
        id: "exp_2",
        key: "pricing-page",
        name: "Pricing page headline",
        flag_key: "pricing-headline",
        control_variant: "control",
        status: "running",
      },
    ],
    next: null,
  },
  "flags.evaluate": {
    version: 7,
    flags: {
      "checkout-v2": { value: true, variant: "treatment", reason: "SPLIT" },
      "pricing-headline": { value: false, variant: null, reason: "DEFAULT" },
    },
  },
  "computed.list": {
    definitions: [
      { key: "ltv_eur", scope: "user", description: "Lifetime value in EUR" },
      { key: "churn_score", scope: "user", description: "0..1, higher is riskier" },
    ],
    next: null,
  },
  "computed.get": (input: Record<string, unknown>) => ({
    value: input.key === "ltv_eur" ? 588 : 0.12,
    updated_at: ago(300),
    version: 3,
  }),
  "behavior.vector_get": {
    vectors: [
      {
        space_key: "engagement",
        cluster: 3,
        current: true,
        model_version: 5,
        window_end: day(1),
        top: [
          { dim: "sessions_7d", value: 2.41 },
          { dim: "checkout_completed_30d", value: 1.87 },
          { dim: "search_performed_30d", value: 0.92 },
          { dim: "settings_opened_30d", value: -0.44 },
        ],
      },
      {
        space_key: "monetization",
        cluster: 1,
        current: false,
        model_version: 2,
        window_end: day(9),
        top: [
          { dim: "revenue_90d", value: 3.1 },
          { dim: "discount_used_90d", value: -1.2 },
        ],
      },
    ],
  },
  "policies.list": {
    policies: [
      { id: "pol_1", key: "discount-banner", name: "Discount banner", status: "active" },
      { id: "pol_2", key: "onboarding-tour", name: "Onboarding tour", status: "learning" },
    ],
    next: null,
  },
  "policies.explain": (input: Record<string, unknown>) =>
    input.id === "pol_1"
      ? {
          policy_id: "pol_1",
          key: "discount-banner",
          status: "active",
          user_id: ada.user_id,
          assignment: { "discount-banner": "ten" },
          model_version: 3,
          current_model: 3,
          assigned_model: 3,
          biased: false,
          badge: null,
          reason: "policy",
          arm: "exploit",
          served: { "discount-banner": { variant: "ten", reason: "TARGETING_MATCH" } },
          scores: [
            {
              key: "ten",
              assignment: { "discount-banner": "ten" },
              margin: 0.042,
              sigma: 0.011,
              passes: true,
            },
            {
              key: "five",
              assignment: { "discount-banner": "five" },
              margin: 0.008,
              sigma: 0.012,
              passes: false,
            },
          ],
          choice: { "discount-banner": "ten" },
        }
      : {
          policy_id: "pol_2",
          key: "onboarding-tour",
          status: "learning",
          user_id: ada.user_id,
          assignment: null,
          model_version: null,
          current_model: null,
          assigned_model: null,
          biased: true,
          badge: "possibly biased (observational)",
          reason: "learning",
          arm: "explore",
          served: {},
          scores: [],
          choice: null,
        },
  "flags.list_user_overrides": {
    user_id: ada.user_id,
    overrides: [
      {
        flag_key: "new-onboarding",
        variant: "variant-b",
        expires_at: null,
        set_at: 1,
        source: "member:mem_1",
      },
      {
        flag_key: "dark-mode-beta",
        variant: "on",
        expires_at: Date.now() + 5 * 86_400_000,
        set_at: 1,
        source: "script:support_tools",
        ignored: true,
      },
    ],
  },
  "flags.list": {
    flags: [
      {
        key: "new-onboarding",
        name: "New onboarding",
        variants: [{ key: "control" }, { key: "variant-b" }],
      },
      { key: "dark-mode-beta", name: "Dark mode beta", variants: [{ key: "on" }, { key: "off" }] },
    ],
    next: null,
  },
  "ai_conversations.list": {
    conversations: [
      {
        id: "cnv_01",
        external_id: "support-chat-8812",
        turns: 14,
        messages: 28,
        usage: { tokens: 48_210, cost_micros: 312_000 },
        model_override: null,
        first_seen_at: ago(300),
        last_seen_at: ago(12),
        ended_at: null,
      },
      {
        id: "cnv_02",
        external_id: null,
        turns: 3,
        messages: 6,
        usage: { tokens: 2_204, cost_micros: 9_800 },
        model_override: "claude-haiku",
        first_seen_at: ago(9_000),
        last_seen_at: ago(8_950),
        ended_at: ago(8_950),
      },
    ],
    next: null,
  },
  "crashes.list": {
    occurrences: [
      {
        id: "0193f1c2-5a2b-7c3d-8e4f-000000000001",
        ts: ago(45),
        release: "ios@4.2.0",
        platform: "cocoa",
        level: "fatal",
        handled: false,
        exception_type: "EXC_BAD_ACCESS",
        message: "Attempted to dereference garbage pointer 0x10",
        issue_id: "iss_01",
      },
      {
        id: "0193f1c2-5a2b-7c3d-8e4f-000000000002",
        ts: ago(2_000),
        release: "web@4.1.3",
        platform: "javascript",
        level: "error",
        handled: true,
        exception_type: "TypeError",
        message: "Cannot read properties of undefined (reading 'items')",
        issue_id: "iss_02",
      },
    ],
    next: null,
  },
  "consent_records.list": {
    records: [
      {
        id: "c1",
        ts: ago(3_000),
        granted: ["analytics", "functional"],
        source: "banner",
        policy_version: "2026-09",
        gpc: false,
        region: "EU",
      },
      {
        id: "c2",
        ts: ago(90_000),
        granted: [],
        source: "banner",
        policy_version: "2026-03",
        gpc: false,
        region: "EU",
      },
    ],
    next: null,
  },
  "dsr.list": {
    requests: [
      {
        id: "dsr_01",
        type: "access",
        status: "complete",
        reference: "ZD-48812",
        requested_at: ago(20_000),
        deadline_at: ago(-20_000),
      },
    ],
    next: null,
  },
  "cohorts.get": cohorts[0],
  "cohorts.size_history": {
    points: Array.from({ length: 14 }, (_, i) => ({
      materialized_at: ago(i * 360),
      size: 4_812 - i * 37 + (i % 3) * 20,
      version: 12 - i,
    })),
  },
  "cohorts.members": { members: users.slice(0, 9).map((u) => u.user_id), next: "more" },
  "events.list": (input: Record<string, unknown>) => {
    const names = input.events as string[] | undefined;
    return {
      events: names?.length ? events.filter((e) => names.includes(e.event)) : events,
      next: null,
    };
  },
  "events.list_definitions": {
    definitions: definitions.map(
      ([name, description, tags, verified, hidden, builtin, volume_30d, mins]) => ({
        name,
        description,
        tags,
        verified,
        hidden,
        builtin,
        volume_30d,
        first_seen: ago(mins + 200_000),
        last_seen: ago(mins),
      }),
    ),
  },
  "events.get_definition": {
    definition: {
      name: "checkout_completed",
      description: "Payment captured for an order",
      tags: ["revenue"],
      verified: true,
      hidden: false,
      volume_30d: 12_408,
      first_seen: ago(200_000),
      last_seen: ago(4),
    },
    expected_properties: ["amount", "currency", "plan", "coupon"],
    required_properties: ["amount", "currency"],
  },
  "events.list_properties": {
    properties: props.map(([key, type, pii, description, mins]) => ({
      key,
      type,
      pii,
      description,
      tags: [],
      hidden: key === "coupon",
      last_seen: ago(mins),
    })),
  },
  "ingest.list_warnings": {
    warnings: [
      ["old_timestamp", "checkout_completed", 1_204, ["ket-swift"], 30],
      ["clock_skew_corrected", "$pageview", 88, ["ket-js"], 4],
      [
        "property_truncated",
        "search_performed_with_a_very_long_event_name_from_the_legacy_tracker",
        12,
        ["ket-js", "ket-node"],
        90,
      ],
      ["unknown_event_rejected", "", 3, [], 600],
    ].map(([code, event, count, libs, mins]) => ({
      code,
      event,
      count,
      libs,
      first_seen: ago((mins as number) * 20),
      last_seen: ago(mins as number),
      sample: JSON.stringify({
        event,
        timestamp: "2019-01-01T00:00:00Z",
        properties: { amount: 49 },
      }),
    })),
  },
  "groups.list_types": {
    group_types: [
      { name: "company", index: 0, display_name: "Company", display_name_plural: "Companies" },
      { name: "workspace", index: 1, display_name: null, display_name_plural: null },
    ],
  },
  "groups.list": (input: Record<string, unknown>) => ({
    groups: groupRows.map(([group_key, n, ev, properties], i) => ({
      group_type: input.group_type,
      group_key,
      first_seen: ago(200_000),
      last_seen: ago(i * 90 + 3),
      event_count: ev,
      users: n,
      properties,
    })),
    next: null,
  }),
  "groups.property_definitions": [
    { key: "name", type: "string", groups: 3 },
    { key: "plan", type: "string", groups: 3 },
    { key: "seats", type: "number", groups: 2 },
  ],
  "groups.get": {
    group_type: "company",
    group_key: "acme",
    group_type_index: 0,
    properties: { name: "Acme Inc", plan: "enterprise", seats: 120, industry: "Manufacturing" },
  },
  "groups.users": {
    users: users.slice(0, 6).map((u, i) => ({
      user_id: u.user_id,
      last_seen: ago(i * 40 + 3),
      event_count: u.event_count,
    })),
    next: null,
  },
  "feedback.list": {
    feedback: [
      fb(
        "fb_1",
        "bug",
        "new",
        "negative",
        "The coupon field rejects PRO-12 at checkout, says it expired yesterday.",
        25,
      ),
      fb(
        "fb_2",
        "idea",
        "triaged",
        "positive",
        "Would love a dark theme for the billing page too.",
        2_900,
      ),
      fb(
        "fb_3",
        "praise",
        "closed",
        "positive",
        "New onboarding is great, set up my team in two minutes.",
        21_000,
      ),
    ],
    next: null,
  },
};

function fb(
  id: string,
  kind: string,
  status: string,
  sentiment: string,
  message: string,
  min: number,
) {
  return {
    id,
    env_id: "env_production",
    source: "widget",
    kind,
    status,
    priority: null,
    category: null,
    tags: [],
    assignee_member_id: null,
    message,
    rating: null,
    rating_scale: null,
    sentiment: {
      value: sentiment,
      label: sentiment === "positive" ? "Positive" : "Negative",
      score: sentiment === "positive" ? 1 : 0,
    },
    estimated_score: null,
    email: "ada@lovelace.dev",
    url: "https://app.acme.dev/billing",
    user_id: "usr_01jada",
    app_user_id: "ada@lovelace.dev",
    anonymous_id: null,
    identity_verified: true,
    session_id: null,
    crash_id: null,
    issue_id: null,
    event_id: null,
    ai_conversation_id: null,
    ai_message_id: null,
    ai_request_id: null,
    has_screenshot: false,
    metadata: {},
    ai: null,
    cluster_id: null,
    survey_id: null,
    ai_triaged_at: null,
    inserted_at: ago(min),
    updated_at: ago(min),
  };
}

/** One SSE frame of the live tail. */
export const liveStream = `retry: 3600000
event: rows\ndata: ${JSON.stringify({
  rows: events.slice(0, 18),
  dropped: 0,
  sampled_out: 0,
  seq: 0,
})}\n\n`;
