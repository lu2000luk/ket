// Screenshot fixtures of the broadcast pages (22 §27, #421): the list with each broadcast's latest-run numbers, the
// composer (audience parts with live counts, two email variants in a test-then-winner, holdout, goal, send-time
// optimization) and its review dialog, the runs list, a finished run (winner, intervals, probability over time,
// click map, lift) and one waiting for a manual pick, and audience lists with the upload mapping and a list's sheet.
// Mocked Op outputs relative to now, long names mixed in.
import type { Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const ahead = (min: number) => new Date(Date.now() + min * 60_000).toISOString();
const hourAt = (h: number) => {
  const d = new Date(Date.now() - 2 * 86_400_000);
  d.setUTCMinutes(0, 0, 0);
  return new Date(d.getTime() + h * 3_600_000).toISOString();
};
const W = [1280, 768];
const P = "/acme/app/production";
const ENV = "env_production";

// --- blocks ---------------------------------------------------------------------------------------------------------

const AB_BLOCK = {
  audience: {
    include: [{ cohort: "coh_active" }, { list: "aul_webinar" }],
    match: "any",
    exclude: [
      { list: "aul_unsub_import" },
      { filter: [{ prop: "plan", op: "eq", value: "enterprise" }] },
    ],
  },
  channels: [{ channel: "email", topic: "product_updates" }, { channel: "in_app" }],
  delivery: "first_reachable",
  variants: [
    {
      key: "a",
      name: "Short subject",
      weight: 50_000,
      content: { email: { template: "weekly-digest" }, in_app: { message: "upgrade-modal" } },
    },
    {
      key: "b",
      name: "Long subject with the year in review",
      weight: 50_000,
      content: {
        email: { template: "weekly-digest", vars: { headline: "Your 2026 in review" } },
        in_app: { message: "upgrade-modal" },
      },
    },
  ],
  ab: {
    mode: "test_then_winner",
    test_fraction: 20_000,
    metric: "click_rate",
    decide_after_ms: 4 * 3_600_000,
    guardrails: ["unsubscribe_rate", "complaint_rate"],
    fallback: "best_observed",
  },
  holdout: { fraction: 5_000 },
  schedule: { time: "sto", sto: { window_ms: 86_400_000, fallback: "audience_best" } },
  goal: { event: "subscription_started", within_ms: 7 * 86_400_000, revenue: "revenue_table" },
};

const SIMPLE_BLOCK = {
  audience: { include: [{ cohort: "coh_trial" }], match: "any", exclude: [] },
  channels: [{ channel: "email" }],
  delivery: "first_reachable",
  variants: [{ key: "a", name: "A", weight: 100_000, content: { email: { template: "welcome" } } }],
  ab: { mode: "off" },
  holdout: { fraction: 0 },
  schedule: { time: "absolute" },
  goal: null,
};

const stats = (delivered: number, clicks: number, goals?: number) => ({
  delivered,
  clicks,
  click_rate: clicks / delivered,
  ...(goals !== undefined ? { goals, goal_rate: goals / delivered } : {}),
});

const bc = <T extends Record<string, unknown>>(o: T) => ({
  env_id: ENV,
  description: null,
  kind: "broadcast",
  status: "draft",
  cohort: null,
  at: null,
  recurrence: null,
  next_run_at: null,
  eta_seconds: null,
  live_version: null,
  runs: 0,
  run: null,
  draft: { broadcast: SIMPLE_BLOCK },
  draft_rev: 4,
  created_at: ago(60 * 24 * 10),
  updated_at: ago(60 * 3),
  ...o,
});

const BROADCASTS = [
  bc({
    id: "jrn_dec",
    key: "december-newsletter",
    name: "December newsletter",
    status: "live",
    at: ago(60 * 48),
    live_version: 2,
    runs: 2,
    draft: { broadcast: AB_BLOCK },
    run: {
      run: 2,
      run_id: "bcr_dec2",
      state: "completed",
      started_at: ago(60 * 48),
      stats: stats(10_060, 448, 230),
    },
  }),
  bc({
    id: "jrn_weekly",
    key: "weekly-digest",
    name: "Weekly digest",
    status: "live",
    at: ago(60 * 24 * 21),
    recurrence: "rrule:FREQ=WEEKLY",
    next_run_at: ahead(60 * 24 * 2),
    live_version: 3,
    runs: 3,
    draft: {
      broadcast: {
        ...SIMPLE_BLOCK,
        audience: { include: [{ cohort: "coh_active" }], match: "any", exclude: [] },
      },
    },
    run: {
      run: 3,
      run_id: "bcr_wk3",
      state: "completed",
      started_at: ago(60 * 24 * 5),
      stats: stats(12_120, 302),
    },
  }),
  bc({
    id: "jrn_launch",
    key: "launch-announcement",
    name: "Launch announcement for the new analytics workspace and the AI assistant",
    status: "live",
    live_version: 1,
    runs: 1,
    draft: {
      broadcast: {
        ...AB_BLOCK,
        channels: [{ channel: "email" }],
        holdout: { fraction: 0 },
        goal: null,
        variants: [
          {
            key: "a",
            name: "Feature tour",
            weight: 50_000,
            content: { email: { template: "weekly-digest" } },
          },
          {
            key: "b",
            name: "Founder letter",
            weight: 50_000,
            content: { email: { template: "welcome" } },
          },
        ],
        audience: {
          include: [{ cohort: "coh_active" }, { cohort: "coh_trial" }],
          match: "all",
          exclude: [],
        },
      },
    },
    run: {
      run: 1,
      run_id: "bcr_l1",
      state: "waiting_for_winner",
      started_at: ago(60 * 6),
      stats: stats(2_380, 61),
    },
  }),
  bc({ id: "jrn_draft", key: "spring-sale", name: "Spring sale" }),
];

const COHORTS = {
  cohorts: [
    { id: "coh_trial", name: "Trial users" },
    { id: "coh_active", name: "Active last 30 days" },
    { id: "coh_lapsed", name: "Lapsed customers" },
  ],
  next: null,
};

// --- lists ----------------------------------------------------------------------------------------------------------

const list = <T extends Record<string, unknown>>(o: T) => ({
  env_id: ENV,
  description: null,
  source: "upload",
  url: null,
  refresh_s: null,
  next_refresh_at: null,
  id_column: "Email",
  id_kind: "email",
  columns: [],
  parse: {},
  default_region: null,
  unmatched_policy: "skip",
  consent_basis: null,
  status: "ready",
  created_at: ago(60 * 24 * 9),
  updated_at: ago(60 * 24 * 2),
  ...o,
});
const imp = (rows: number, matched: number, min: number, o: Record<string, unknown> = {}) => ({
  id: "ali_1",
  status: "done",
  source: "upload",
  rows,
  matched,
  unmatched: rows - matched - Math.round(rows * 0.004),
  invalid: Math.round(rows * 0.004),
  duplicates: 12,
  created: 0,
  members: matched,
  error: null,
  queued_at: ago(min + 2),
  finished_at: ago(min),
  ...o,
});
const LISTS = [
  list({
    id: "aul_webinar",
    name: "Webinar attendees (December)",
    columns: ["First name", "Company"],
    size: 1_842,
    import: imp(2_010, 1_842, 60 * 26),
  }),
  list({
    id: "aul_sheet",
    name: "Partner referrals from the shared Google Sheet maintained by the partnerships team",
    source: "url",
    url: "https://docs.google.com/spreadsheets/d/e/2PACX-1vT9x/pub?output=csv",
    refresh_s: 86_400,
    next_refresh_at: ahead(60 * 9),
    id_column: "user",
    id_kind: "app_user_id",
    size: 318,
    import: imp(331, 318, 60 * 15, { source: "url" }),
  }),
  list({
    id: "aul_unsub_import",
    name: "Unsubscribed in the old tool",
    size: 6_204,
    import: imp(6_410, 6_204, 60 * 24 * 6),
  }),
  list({
    id: "aul_phones",
    name: "SMS pilot (Italy)",
    id_column: "Phone",
    id_kind: "phone",
    default_region: "IT",
    status: "importing",
    size: 0,
    import: { id: "ali_2", status: "running", source: "upload", queued_at: ago(1) },
  }),
];
const PREVIEW = {
  format: "csv",
  encoding: "utf-8",
  delimiter: ";",
  header: true,
  columns: ["Email", "First name", "Company", "Signed up"],
  rows: [
    ["ada@example.com", "Ada", "Analytical Engines Ltd", "2026-11-02"],
    ["grace@example.com", "Grace", "Navy Labs", "2026-11-04"],
    ["linus@example.org", "Linus", "Kernel & Co", "2026-11-09"],
    ["margaret@example.com", "Margaret", "Apollo Software Engineering Division", "2026-11-11"],
    ["tim@example.net", "Tim", null, "2026-11-12"],
  ],
  suggested_id_column: "Email",
  suggested_id_kind: "email",
};

// --- runs and stats -------------------------------------------------------------------------------------------------

const run = (o: Record<string, unknown> & { id: string }) => ({
  version: 2,
  paused_from: null,
  mode: "test_then_winner",
  counts: {
    recipients: 12_000,
    phases: { holdout: 600, test: 2_280, remainder: 9_120 },
    variants: { a: 1_140, b: 1_140 },
  },
  phase: null,
  winner: null,
  winner_reason: null,
  decision: null,
  error: null,
  planned_at: ago(60 * 48 + 5),
  test_sent_at: ago(60 * 48 - 4),
  decide_at: ago(60 * 44),
  completed_at: null,
  cancelled_at: null,
  created_at: ago(60 * 48 + 10),
  ...o,
});
const RUNS = [
  run({
    id: "bcr_dec2",
    run: 2,
    status: "completed",
    at: ago(60 * 48),
    winner: "b",
    winner_reason: "auto",
    completed_at: ago(60 * 43),
    decision: {
      metric: "click_rate",
      threshold: 0.95,
      excluded: [],
      variants: {
        a: { rate: 0.031, recipients: 1_140, delivered: 1_120, prob_best: 0.021 },
        b: { rate: 0.0446, recipients: 1_140, delivered: 1_118, prob_best: 0.979 },
      },
    },
  }),
  run({
    id: "bcr_dec1",
    run: 1,
    version: 1,
    status: "cancelled",
    at: ago(60 * 24 * 9),
    mode: "off",
    counts: { recipients: 4_000 },
    test_sent_at: null,
    decide_at: null,
    cancelled_at: ago(60 * 24 * 9 - 3),
  }),
];
const WAITING = run({
  id: "bcr_l1",
  run: 1,
  status: "waiting_for_winner",
  at: ago(60 * 6),
  decide_at: ago(60 * 2),
  counts: {
    recipients: 23_800,
    phases: { test: 4_760, remainder: 19_040 },
    variants: { a: 2_380, b: 2_380 },
  },
  decision: {
    metric: "click_rate",
    threshold: 0.95,
    excluded: [],
    variants: {
      a: { rate: 0.0256, recipients: 2_380, delivered: 2_350, prob_best: 0.61 },
      b: { rate: 0.0238, recipients: 2_380, delivered: 2_344, prob_best: 0.39 },
    },
  },
});

const m = (o: Record<string, unknown>) => ({
  sent: 1_140,
  delivered: 1_120,
  failed: 0,
  opens: 412,
  opens_total: 530,
  machine_opens: 96,
  clicks: 35,
  clicks_total: 41,
  bounces_hard: 12,
  bounces_soft: 8,
  complaints: 1,
  unsubscribes: 4,
  open_rate: 0.3679,
  open_rate_ci: [0.3399, 0.3967],
  click_rate: 0.031,
  click_rate_ci: [0.0224, 0.0429],
  click_to_open_rate: 0.085,
  bounce_rate: 0.0175,
  complaint_rate: 0.0009,
  unsubscribe_rate: 0.0036,
  goals: 18,
  goal_rate: 0.0161,
  goal_rate_ci: [0.0102, 0.0253],
  revenue: 880,
  revenue_per_recipient: 0.77,
  ...o,
});
const SERIES = Array.from({ length: 30 }, (_, h) => {
  const decay = Math.exp(-h / 6);
  const second = h >= 5 ? Math.exp(-(h - 5) / 5) : 0;
  return {
    at: hourAt(h),
    interval: "hour",
    sent: [2_280, 0, 0, 0, 0, 5_100, 2_600, 1_400][h] ?? 0,
    delivered: [2_238, 0, 0, 0, 0, 5_010, 2_552, 1_380][h] ?? 0,
    opens: Math.round(260 * decay + 1_100 * second),
    clicks: Math.round(26 * decay + 120 * second),
    unsubscribes: Math.round(2 * decay + 6 * second),
    bounces: h === 0 ? 40 : h === 5 ? 158 : 0,
  };
});
const PROB = Array.from({ length: 5 }, (_, h) => {
  const pb = [0.55, 0.71, 0.86, 0.93, 0.979][h];
  return { at: hourAt(h), probs: { a: Math.round((1 - pb) * 1000) / 1000, b: pb } };
});
const LINKS = [
  ["https://acme.dev/year-in-review", 0.52, 233],
  ["https://acme.dev/pricing?plan=pro", 0.28, 125],
  ["https://acme.dev/blog/whats-new-in-december", 0.14, 63],
  ["https://acme.dev/preferences", 0.06, 27],
] as const;
const RUN_STATS = {
  run_id: "bcr_dec2",
  status: "completed",
  winner: "b",
  group_by: "variant",
  machine_opens_included: false,
  recipients: 12_000,
  holdout: 600,
  totals: m({
    recipients: 12_000,
    sent: 11_380,
    delivered: 11_180,
    opens: 4_300,
    clicks: 483,
    open_rate: 0.3846,
    open_rate_ci: [0.3756, 0.3937],
    click_rate: 0.0432,
    click_rate_ci: [0.0396, 0.0471],
    unsubscribes: 31,
    unsubscribe_rate: 0.0028,
    goals: 230,
    goal_rate: 0.0202,
    revenue: 11_500,
    revenue_per_recipient: 1.01,
  }),
  groups: [
    m({
      key: "a",
      name: "Short subject",
      recipients: 1_140,
      metric: "click_rate",
      prob_best: 0.021,
    }),
    m({
      key: "b",
      name: "Long subject with the year in review",
      recipients: 10_260,
      sent: 10_240,
      delivered: 10_060,
      opens: 3_888,
      clicks: 448,
      open_rate: 0.3865,
      open_rate_ci: [0.377, 0.396],
      click_rate: 0.0445,
      click_rate_ci: [0.0406, 0.0488],
      goals: 212,
      goal_rate: 0.0211,
      goal_rate_ci: [0.0184, 0.0241],
      metric: "click_rate",
      prob_best: 0.979,
    }),
  ],
  links: [
    ...LINKS.map(([url, share, n], i) => ({
      variant: "b",
      index: i + 1,
      url,
      clicks: Math.round(n * 1.1),
      unique_clicks: n,
      share,
    })),
    ...LINKS.slice(0, 3).map(([url, share, n], i) => ({
      variant: "a",
      index: i + 1,
      url,
      clicks: Math.round(n * 0.11),
      unique_clicks: Math.round(n * 0.1),
      share: [0.6, 0.3, 0.1][i] ?? share,
    })),
  ],
  suppressed: { consent: 41, topic: 12, cap: 7, no_address: 3 },
  unsubscribes_by: [
    { topic: "product_updates", source: "one_click", count: 22 },
    { topic: null, source: "preference_center", count: 9 },
  ],
  goal: {
    event: "subscription_started",
    within_ms: 604_800_000,
    revenue: "revenue_table",
    where: null,
    where_applied: true,
  },
  lift: {
    holdout_recipients: 600,
    holdout_goals: 6,
    holdout_goal_rate: 0.01,
    sent_recipients: 11_400,
    sent_goals: 230,
    sent_goal_rate: 0.0202,
    lift: 1.02,
    lift_ci: [0.18, 3.1],
    prob_positive: 0.981,
    incremental_conversions: 116,
    incremental_revenue: 5_790,
  },
  series: SERIES,
  prob_series: PROB,
};
const CHANNEL_STATS = {
  ...RUN_STATS,
  group_by: "channel",
  groups: [
    m({ key: "email", recipients: 11_020, delivered: 10_880, click_rate: 0.0431 }),
    m({ key: "in_app", recipients: 380, delivered: 300, click_rate: 0.07, open_rate: 0.62 }),
  ],
  prob_series: [],
};
const WAITING_STATS = {
  ...RUN_STATS,
  run_id: "bcr_l1",
  status: "waiting_for_winner",
  winner: null,
  recipients: 23_800,
  holdout: 0,
  lift: null,
  goal: null,
  totals: m({
    recipients: 4_760,
    sent: 4_760,
    delivered: 4_694,
    clicks: 116,
    click_rate: 0.0247,
    goals: undefined,
  }),
  groups: [
    m({
      key: "a",
      recipients: 2_380,
      delivered: 2_350,
      clicks: 60,
      click_rate: 0.0256,
      prob_best: 0.61,
    }),
    m({
      key: "b",
      recipients: 2_380,
      delivered: 2_344,
      clicks: 56,
      click_rate: 0.0238,
      prob_best: 0.39,
    }),
  ],
  links: [],
  series: SERIES.slice(0, 6).map((p, h) =>
    h === 5 ? { ...p, sent: 0, delivered: 0, bounces: 0 } : p,
  ),
  prob_series: PROB.slice(0, 4).map((p, i) => ({
    ...p,
    probs: { a: [0.5, 0.58, 0.64, 0.61][i], b: [0.5, 0.42, 0.36, 0.39][i] },
  })),
};

const RECIPIENTS = Array.from({ length: 14 }, (_, i) => ({
  user_id: `usr_01jf${(1000 + i * 37).toString(36)}q8w3n5d2k7m4x9p6r`,
  phase: i < 2 ? "holdout" : i < 7 ? "test" : "remainder",
  variant: i < 2 ? null : i < 7 ? (i % 2 ? "a" : "b") : "b",
  slot_at: ago(60 * 48 - (i < 7 ? 0 : 300)),
  deliveries:
    i < 2
      ? []
      : [
          {
            delivery_id: `dlv_${i}`,
            channel: i === 9 ? "in_app" : "email",
            status: ["clicked", "opened", "delivered", "bounced", "delivered", "opened"][i % 6],
            reason: null,
          },
        ],
}));

const PREVIEW_HTML = `<div style="max-width:560px;margin:0 auto;font-family:system-ui,sans-serif;color:#18181b">
<h1 style="font-size:22px;margin:0 0 12px">Your 2026 in review, Ada</h1>
<p>412 dashboards, 38 experiments and one very busy December. Here is what your team shipped this year.</p>
<p><a href="https://acme.dev/year-in-review" style="display:inline-block;background:#18181b;color:#fff;padding:10px 18px;border-radius:6px;text-decoration:none">See your year</a></p>
<p>Pro now includes unlimited projects. <a href="https://acme.dev/pricing?plan=pro">Compare plans</a></p>
<p>Also new: <a href="https://acme.dev/blog/whats-new-in-december">what's new in December</a></p>
<p style="font-size:12px;color:#71717a">Acme Inc, 1 Main St, Springfield · <a href="https://acme.dev/preferences">Preferences</a></p></div>`;
const rendered = (i: Record<string, unknown>) => ({
  variant: i.variant ?? "a",
  channel: "email",
  template: "weekly-digest",
  version: 12,
  locale: "en",
  subject:
    i.variant === "a" ? "December at Acme" : "Your 2026 in review: 412 dashboards and counting",
  preheader: "What your team shipped this year",
  html: PREVIEW_HTML,
  text: "Your 2026 in review, Ada",
  data: null,
  errors: [],
});

const ESTIMATE = {
  audience: 12_000,
  parts: { include: [11_240, 1_842], exclude: [6_204, 410] },
  sample: 1_000,
  delivery: "first_reachable",
  channels: [
    {
      channel: "email",
      connection: null,
      reachable: 11_020,
      interval: [10_930, 11_100],
      rate: 0.918,
      suppressed: [
        { reason: "consent", recipients: 610, rate: 0.051 },
        { reason: "topic", recipients: 230, rate: 0.019 },
        { reason: "no_address", recipients: 140, rate: 0.012 },
      ],
    },
    {
      channel: "in_app",
      connection: null,
      reachable: 7_440,
      interval: [7_290, 7_590],
      rate: 0.62,
      suppressed: [{ reason: "no_address", recipients: 4_560, rate: 0.38 }],
    },
  ],
  first_reachable: [
    { channel: "email", recipients: 11_020, rate: 0.918 },
    { channel: "in_app", recipients: 380, rate: 0.032 },
    { channel: "none", recipients: 600, rate: 0.05 },
  ],
  split: {
    mode: "test_then_winner",
    holdout: 600,
    test: 2_280,
    remainder: 9_120,
    variants: [
      { key: "a", recipients: 1_140 },
      { key: "b", recipients: 1_140 },
    ],
  },
  eta_seconds: 26 * 60,
};

const TEMPLATES = [
  { id: "tpl_digest", key: "weekly-digest", name: "Weekly product digest", channel: "email" },
  { id: "tpl_welcome", key: "welcome", name: "Welcome email", channel: "email" },
].map((x) => ({
  project_id: "prj_app",
  description: null,
  category: "marketing",
  topic: null,
  source: "stored",
  current_version: 3,
  created_at: ago(9_000),
  updated_at: ago(900),
  ...x,
}));

const OPS: Record<string, unknown> = {
  "broadcasts.list": { broadcasts: BROADCASTS, next: null },
  "broadcasts.get": (i: Record<string, unknown>) =>
    BROADCASTS.find((b) => b.key === i.id || b.id === i.id) ?? BROADCASTS[0],
  "broadcasts.estimate": ESTIMATE,
  "broadcasts.schedule": (i: Record<string, unknown>) => ({
    dry_run: !!i.dry_run,
    broadcast: BROADCASTS[0],
    version: null,
    estimate: ESTIMATE,
    eta_seconds: ESTIMATE.eta_seconds,
  }),
  "broadcasts.runs": (i: Record<string, unknown>) =>
    i.run
      ? { runs: [...RUNS, WAITING].filter((r) => r.id === i.run), next: null }
      : { runs: i.id === "launch-announcement" ? [WAITING] : RUNS, next: null },
  "broadcasts.stats": (i: Record<string, unknown>) =>
    i.group_by === "channel" ? CHANNEL_STATS : i.run === "bcr_l1" ? WAITING_STATS : RUN_STATS,
  "broadcasts.recipients": (i: Record<string, unknown>) => ({
    recipients: i.phase ? RECIPIENTS.filter((r) => r.phase === i.phase) : RECIPIENTS,
    next: null,
  }),
  "broadcasts.preview": rendered,
  "templates.render_preview": (i: Record<string, unknown>) => ({
    ...rendered(i),
    unknown_vars: 0,
    headers: {},
  }),
  "templates.list": { templates: TEMPLATES, next: null },
  "cohorts.list": COHORTS,
  "audience_lists.list": { audience_lists: LISTS, next: null },
  "audience_lists.get": (i: Record<string, unknown>) =>
    LISTS.find((l) => l.id === i.id) ?? LISTS[0],
  "audience_lists.preview": PREVIEW,
  "audience_lists.members": {
    members: ["Ada", "Grace", "Linus", "Margaret", "Tim", "Barbara"].map((n, i) => ({
      user_id: `usr_01jf${i}m8a2c4e6g8j0l2n4p6r8t0`,
      id_hash: `9f2c4e1b7a${i}`,
      attrs: {
        "First name": n,
        Company: ["Analytical Engines Ltd", "Navy Labs", "Kernel & Co", "Apollo", "CERN", "MIT"][i],
      },
    })),
    next: null,
  },
  "channels.list": {
    connections: [
      {
        id: "chc_ses",
        env_id: ENV,
        channel: "email",
        provider: "ses",
        name: "Amazon SES (eu-west-1)",
        is_default: true,
        status: "active",
        config: {},
        secret_keys: [],
        created_at: ago(9_000),
        updated_at: ago(900),
      },
    ],
    next: null,
  },
  "channels.providers": { providers: [] },
  "revenue_settings.get": { reporting_currency: "USD" },
  "topics.list": {
    topics: [
      {
        id: "sub_1",
        project_id: "prj_app",
        key: "product_updates",
        name: "Product updates",
        channels: ["email"],
        default_status: "opted_in",
        created_at: ago(9_000),
        updated_at: ago(9_000),
      },
    ],
    next: null,
  },
  "in_app.list": {
    messages: [{ id: "iam_up", key: "upgrade-modal", kind: "modal", status: "live" }],
    next: null,
  },
  "events.list_definitions": {
    definitions: [{ name: "subscription_started" }, { name: "signup_completed" }],
    next: null,
  },
  "events.list_properties": { properties: [{ name: "plan" }, { name: "country" }], next: null },
  "groups.list_types": { types: [] },
};

const s = (name: string, route: string, extra: Partial<Shot> = {}): Shot => ({
  area: "broadcasts",
  name,
  route: `${P}${route}`,
  ops: OPS,
  widths: W,
  ...extra,
});

export const BROADCAST_SHOTS: Shot[] = [
  s("list", "/messaging/broadcasts"),
  s("list-new", "/messaging/broadcasts", { click: "New broadcast" }),
  s("composer", "/messaging/broadcasts/december-newsletter", {
    waitFor: "Your 2026 in review: 412",
    idleCap: 5000,
    widths: [1280, 1024, 768],
  }),
  s("composer-simple", "/messaging/broadcasts/spring-sale", {
    waitFor: "Your 2026 in review: 412",
    idleCap: 5000,
  }),
  s("composer-review", "/messaging/broadcasts/december-newsletter", {
    waitFor: "Your 2026 in review: 412",
    idleCap: 5000,
    click: "Review and send",
  }),
  s("runs", "/messaging/broadcasts/december-newsletter/runs"),
  s("run", "/messaging/broadcasts/december-newsletter/runs/bcr_dec2", {
    waitFor: "Probability to be best over time",
    widths: [1280, 1024, 768],
  }),
  s("run-waiting", "/messaging/broadcasts/launch-announcement/runs/bcr_l1", {
    waitFor: "No clear winner: pick one",
  }),
  s("lists", "/messaging/lists"),
  s("lists-new", "/messaging/lists", {
    play: async (page) => {
      await page.getByRole("button", { name: "New list" }).first().click();
      await page
        .getByRole("dialog")
        .locator("input[type=file]")
        .setInputFiles({
          name: "webinar-attendees.csv",
          mimeType: "text/csv",
          buffer: Buffer.from(
            "Email;First name;Company;Signed up\nada@example.com;Ada;Analytical Engines Ltd;2026-11-02\n",
          ),
        });
      await page.getByRole("table", { name: "First rows" }).waitFor();
    },
  }),
  s("list-sheet", "/messaging/lists", {
    play: async (page) => {
      await page.getByText("Webinar attendees (December)").click();
      await page.getByRole("dialog").getByText("Last import").waitFor();
    },
  }),
];
