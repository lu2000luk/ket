// Screenshot fixtures of the flags and experiments area (DESIGN.md "Screenshot harness"): one realistic project with
// a checkout flag under a guarded rollout, a scheduled launch, an experiment with results and a pending approval.
import type { Fixture, Shot } from "./shots.manifest";

type In = Record<string, unknown>;

const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const ahead = (mins: number) => new Date(Date.now() + mins * 60_000).toISOString();
const day = (d: number) => new Date(Date.now() - d * 86_400_000).toISOString().slice(0, 10);

const bool = [
  { key: "off", value: false, name: "Off" },
  { key: "on", value: true, name: "On" },
];

function flag(over: Record<string, unknown> = {}) {
  return {
    id: "flg_checkout",
    project_id: "prj_app",
    key: "checkout-v2",
    name: "Checkout v2",
    description: "One-page checkout with saved cards and Apple Pay.",
    value_type: "boolean",
    variants: bool,
    value_schema: null,
    enum_values: null,
    lifecycle: "temporary",
    owner_member_id: "mem_1",
    tags: ["checkout", "web", "q4"],
    expires_on: "2027-01-31",
    client_visible: true,
    archived_at: null,
    updated_at: ago(42),
    env_id: "env_production",
    version: 14,
    enabled: true,
    off_variant: "off",
    default_serve: { variant: "off" },
    rules: [
      {
        id: "r_staff",
        name: "Staff",
        expr: 'user.email.endsWith("@acme.com")',
        serve: "on",
        locality: "local",
      },
      {
        id: "r_rollout",
        name: "Gradual rollout",
        expr: 'user.props.country in ["IT", "DE", "FR"]',
        rollout: 25_000,
        split: [
          ["off", 50_000],
          ["on", 50_000],
        ],
        locality: "local",
      },
    ],
    targets: { on: ["u_ada", "u_grace", "u_linus"] },
    prerequisites: [],
    bucket_by: "user",
    track_exposures: true,
    hook_enabled: false,
    allow_user_overrides: true,
    allow_script_control: false,
    locality: "local",
    updated_by: "mem_1",
    ...over,
  };
}

const FLAGS = [
  flag(),
  flag({
    id: "flg_onb",
    key: "new-onboarding",
    name: "New onboarding",
    description: null,
    enabled: false,
    tags: ["growth"],
    rules: [],
    updated_at: ago(60 * 26),
  }),
  flag({
    id: "flg_price",
    key: "pricing-page-experiment",
    name: "Pricing page layout",
    value_type: "string",
    variants: [
      { key: "control", value: "grid" },
      { key: "table", value: "table" },
      { key: "slider", value: "slider" },
    ],
    off_variant: "control",
    default_serve: { variant: "control" },
    tags: ["pricing", "experiment"],
    updated_at: ago(60 * 5),
  }),
  flag({
    id: "flg_cfg",
    key: "search-ranking-weights",
    name: "Search ranking weights",
    value_type: "json",
    variants: [{ key: "default", value: { title: 3, body: 1 } }],
    lifecycle: "permanent",
    track_exposures: false,
    tags: ["search"],
    off_variant: "default",
    default_serve: { variant: "default" },
    rules: [],
    updated_at: ago(60 * 24 * 12),
  }),
  flag({
    id: "flg_long",
    key: "legacy-payments-provider-fallback-for-enterprise-customers-in-eu",
    name: "Legacy payments provider fallback for enterprise customers in the EU region",
    enabled: false,
    lifecycle: "temporary",
    tags: ["payments", "enterprise", "eu", "legacy"],
    rules: [],
    updated_at: ago(60 * 24 * 95),
  }),
];

const PLAN = {
  id: "rpl_1",
  key: "checkout-v2",
  rule_id: "r_rollout",
  plan: {
    mode: "steps",
    steps: [
      { after_ms: 0, rollout: 5_000 },
      { after_ms: 86_400_000, rollout: 25_000 },
      { after_ms: 2 * 86_400_000, rollout: 50_000 },
      { after_ms: 4 * 86_400_000, rollout: 100_000 },
    ],
  },
  guards: [
    { metric: "crash_rate", action: "rollback", max_relative_increase: 0.1, min_units: 500 },
    { metric: "purchase", action: "pause", max_relative_decrease: 0.05, min_units: 1000 },
  ],
  status: "active",
  current_step: 1,
  next_at: ahead(60 * 19),
  stepped_at: ago(60 * 5),
  applied_rollout: 25_000,
  halt_reason: null,
  guards_checked_at: ago(12),
  guard_results: [
    { metric: "crash_rate", breached: false },
    { metric: "purchase", breached: false },
  ],
  schedule: [
    { step: 0, rollout: 5_000, applied: true, due_at: ago(60 * 29) },
    { step: 1, rollout: 25_000, applied: true, due_at: ago(60 * 5) },
    { step: 2, rollout: 50_000, applied: false, due_at: ahead(60 * 19) },
    { step: 3, rollout: 100_000, applied: false, due_at: ahead(60 * 67) },
  ],
  created_at: ago(60 * 29),
};

const HALTED = {
  ...PLAN,
  id: "rpl_2",
  key: "new-onboarding",
  rule_id: "r0",
  status: "halted",
  current_step: 2,
  next_at: null,
  applied_rollout: 10_000,
  halt_reason: {
    reason: "guard",
    action: "rollback",
    at: ago(80),
    message: "crash_rate rose 14.2% over control (limit 10%)",
  },
  guard_results: [
    { metric: "crash_rate", breached: true, reason: "+14.2% over control (limit +10%)" },
    { metric: "purchase", breached: false },
  ],
};

const SCHEDULED = [
  {
    id: "sch_1",
    key: "checkout-v2",
    run_at: ahead(60 * 40),
    patch: { default_serve: { variant: "on" } },
    status: "pending",
    comment: "General availability after the EU rollout",
    created_by: "mem_1",
    applied_at: null,
    error: null,
  },
  {
    id: "sch_2",
    key: "new-onboarding",
    run_at: ahead(60 * 24 * 3),
    patch: { enabled: true },
    status: "pending",
    comment: null,
    created_by: "mem_1",
    applied_at: null,
    error: null,
  },
];

const METRICS = [
  ["met_purchase", "purchase", "Purchase rate", "conversion", "increase"],
  ["met_aov", "order_value", "Average order value", "mean", "increase"],
  ["met_crash", "crash_rate", "Crash rate", "ratio", "decrease"],
  ["met_latency", "checkout_p95", "Checkout p95 latency", "quantile", "decrease"],
].map(([id, key, name, kind, direction]) => ({
  id,
  key,
  name,
  description: null,
  kind,
  definition: {
    conversion: { kind, event: "purchase", filters: [], window_hours: 168 },
    mean: { kind, event: "purchase", agg: "avg", property: "amount" },
    ratio: {
      kind,
      numerator: { event: "$exception", agg: "count" },
      denominator: { event: "$session_start", agg: "count" },
    },
    quantile: { kind, event: "checkout_completed", property: "duration_ms", quantile: 0.95 },
  }[kind as string],
  direction,
  created_at: ago(60 * 24 * 40),
}));

function experiment(over: Record<string, unknown> = {}) {
  return {
    id: "exp_checkout",
    key: "one-page-checkout",
    name: "One-page checkout",
    hypothesis: "A one-page checkout with saved cards raises purchases by at least 3%.",
    flag_key: "checkout-v2",
    rule_id: "r_rollout",
    layer_id: null,
    unit: "user",
    control_variant: "off",
    primary_metric_id: "met_purchase",
    secondary_metric_ids: ["met_aov"],
    guardrail_metric_ids: ["met_crash", "met_latency"],
    analysis: {
      engine: "frequentist",
      alpha: 0.05,
      sequential: true,
      cuped: true,
      correction: "holm",
      difference_type: "relative",
    },
    stop_on_guardrail: true,
    status: "running",
    frozen: {
      rollout: 25_000,
      split: [
        ["off", 50_000],
        ["on", 50_000],
      ],
    },
    started_at: ago(60 * 24 * 12),
    stopped_at: null,
    stop_reason: null,
    analyzed_at: ago(35),
    decision: null,
    created_at: ago(60 * 24 * 13),
    updated_at: ago(35),
    ...over,
  };
}

const EXPERIMENTS = [
  experiment(),
  experiment({
    id: "exp_price",
    key: "pricing-layout",
    name: "Pricing page layout",
    flag_key: "pricing-page-experiment",
    rule_id: "r0",
    control_variant: "control",
    status: "concluded",
    started_at: ago(60 * 24 * 40),
    stopped_at: ago(60 * 24 * 19),
    decision: { variant: "table", by: "mem_1", at: ago(60 * 24 * 19) },
  }),
  experiment({
    id: "exp_onb",
    key: "onboarding-checklist",
    name: "Onboarding checklist",
    flag_key: "new-onboarding",
    rule_id: "r0",
    status: "stopped",
    started_at: ago(60 * 24 * 9),
    stopped_at: ago(80),
    stop_reason: "guardrail",
  }),
  experiment({
    id: "exp_search",
    key: "search-ranking-v3",
    name: "Search ranking v3 with semantic boosts for long-tail queries",
    flag_key: "search-ranking-weights",
    rule_id: "r0",
    status: "draft",
    frozen: null,
    started_at: null,
    analyzed_at: null,
  }),
];

const stat = (variant: string, n: number, mean: number, extra: Record<string, unknown> = {}) => ({
  variant,
  n,
  mean,
  stddev: 0.3,
  ...extra,
});

const RESULT = {
  control: "off",
  srm: { p: 0.62, ok: true, units: { off: 18_412, on: 18_377 } },
  multi_exposed: 41,
  trustworthy: true,
  banners: [
    {
      level: "info",
      code: "low_sample",
      message: "Checkout p95 latency has fewer than 1000 units per variant; its interval is wide.",
    },
  ],
  metrics: [
    {
      metric: "met_purchase",
      key: "purchase",
      role: "primary",
      type: "binomial",
      direction: "increase",
      variants: [
        stat("off", 18_412, 0.0412),
        stat("on", 18_377, 0.0437, {
          effect: 0.0607,
          lift: 0.0607,
          ci: [0.021, 0.101],
          cs: [0.012, 0.11],
          p: 0.003,
          p_adjusted: 0.006,
          significant: true,
          outcome: "win",
        }),
      ],
    },
    {
      metric: "met_aov",
      key: "order_value",
      role: "secondary",
      type: "mean",
      direction: "increase",
      variants: [
        stat("off", 758, 64.21),
        stat("on", 803, 63.88, {
          effect: -0.0051,
          ci: [-0.041, 0.031],
          p: 0.71,
          p_adjusted: 0.71,
          significant: false,
          outcome: "inconclusive",
        }),
      ],
    },
    {
      metric: "met_crash",
      key: "crash_rate",
      role: "guardrail",
      type: "ratio",
      direction: "decrease",
      variants: [
        stat("off", 18_412, 0.0021),
        stat("on", 18_377, 0.0022, {
          effect: 0.031,
          ci: [-0.06, 0.12],
          p: 0.48,
          significant: false,
          outcome: "inconclusive",
          harm: { breached: false },
        }),
      ],
    },
    {
      metric: "met_latency",
      key: "checkout_p95",
      role: "guardrail",
      type: "quantile",
      direction: "decrease",
      variants: [
        stat("off", 640, 812),
        stat("on", 655, 790, {
          effect: -0.027,
          ci: [-0.09, 0.04],
          p: 0.4,
          significant: false,
          outcome: "inconclusive",
          harm: { breached: false },
        }),
      ],
    },
  ],
};

const READOUT = {
  verdict: "ship",
  recommended_variant: "on",
  shipped_variant: null,
  summary:
    "On raises Purchase rate by 6.07% (95% CS +1.2% to +11.0%) with no guardrail harm after 12 days. Ship On.",
  computed_at: ago(35),
  banners: [],
};

const APPROVALS = [
  {
    id: "apr_1",
    op: "flags.update",
    subject: "checkout-v2",
    params: {
      env_id: "env_production",
      key: "checkout-v2",
      default_serve: { variant: "on" },
      comment: "Ship to everyone",
    },
    status: "pending",
    comment: "Results are in: +6% purchases, guardrails clean.",
    requested_by: "mem_2",
    requested_kind: "member",
    decided_by: null,
    decided_at: null,
    reason: null,
    error: null,
    expires_at: ahead(60 * 24 * 6),
    created_at: ago(18),
  },
  {
    id: "apr_2",
    op: "flags.toggle",
    subject: "checkout-v2",
    params: { env_id: "env_production", key: "checkout-v2", enabled: false },
    status: "rejected",
    comment: "Kill switch during the payment incident",
    requested_by: "mem_3",
    requested_kind: "member",
    decided_by: "mem_1",
    decided_at: ago(60 * 24 * 2),
    reason: "Incident resolved upstream; no need to turn it off.",
    error: null,
    expires_at: ago(60 * 24),
    created_at: ago(60 * 24 * 2 + 30),
  },
];

const OVERRIDES = {
  id: "flg_checkout",
  flag_key: "checkout-v2",
  allow_user_overrides: true,
  overrides: [
    ["usr_01", "on", "member:mem_1", 25, null],
    ["usr_02", "on", "member:mem_2", 60 * 6, 60 * 24 * 7],
    ["usr_03", "off", "script:support-tools", 60 * 30, null],
    ["usr_04_with_a_very_long_identifier_from_the_legacy_crm_import", "on", "api", 60 * 24 * 3, 60],
  ].map(([user_id, variant, source, mins, expires]) => ({
    flag_key: "checkout-v2",
    user_id,
    variant,
    source,
    set_at: Date.now() - (mins as number) * 60_000,
    expires_at: expires ? Date.now() + (expires as number) * 60_000 : null,
  })),
  next: null,
};

const REVISIONS = {
  revisions: [14, 13, 12, 11, 10, 9].map((version, i) => ({
    version,
    env_id: "env_production",
    actor_kind: i === 2 ? "agent" : "member",
    actor_id: i === 2 ? "agt_1" : "mem_1",
    comment: ["Rollout step 2 (25%)", null, "Agent: add staff rule", "Start rollout", null, null][
      i
    ],
    created_at: ago(42 + i * 60 * 19),
    state: flag({ version }),
  })),
};

const EXPOSURES = (input: Record<string, unknown>) => {
  const days = Number(input.days ?? 30);
  return {
    days,
    series: Array.from({ length: days }, (_, i) => days - 1 - i).flatMap((d) => [
      {
        day: day(d),
        variant: "off",
        units: 3800 + Math.round(400 * Math.sin(d / 2)),
        exposures: 6100 + Math.round(700 * Math.sin(d / 2)),
      },
      {
        day: day(d),
        variant: "on",
        units: 1200 + Math.round(300 * Math.cos(d / 3)) + (30 - d) * 40,
        exposures: 1900 + (30 - d) * 70,
      },
    ]),
  };
};

const CODE_REFS = {
  refs: [
    ["src/checkout/CheckoutPage.tsx", 42],
    ["src/checkout/useCheckout.ts", 118],
    ["ios/App/Checkout/CheckoutViewController.swift", 77],
  ].map(([path, line]) => ({
    repo: "github.com/acme/app",
    branch: "main",
    path,
    line,
    commit_sha: "4f2a9c1",
    uploaded_at: ago(60 * 3),
  })),
  next: null,
};

export const flagOps: Record<string, Fixture> = {
  "flags.list": (input: In) => ({
    flags: FLAGS.map((f) => ({
      ...f,
      env_id: input.env_id,
      enabled: input.env_id === "env_production" ? f.enabled : true,
    })),
    next: null,
  }),
  "flags.get": (input: In) => ({
    ...(FLAGS.find((f) => f.key === input.key) ?? FLAGS[0]),
    env_id: input.env_id,
  }),
  "flags.stale_report": {
    flags: [
      {
        key: "legacy-payments-provider-fallback-for-enterprise-customers-in-eu",
        status: "stale",
        lifecycle: "temporary",
        exposures_30d: 0,
        dominant_variant: null,
        last_change_at: ago(60 * 24 * 95),
        code_refs: 0,
        safe_to_archive: true,
        no_data: false,
      },
      {
        key: "new-onboarding",
        status: "expiring",
        lifecycle: "temporary",
        exposures_30d: 1200,
        dominant_variant: "off",
        last_change_at: ago(60 * 24 * 26),
        code_refs: 4,
        safe_to_archive: false,
        no_data: false,
      },
    ],
  },
  "flags.list_rollout_plans": (input: In) => ({
    plans: input.key ? [PLAN].filter((p) => p.key === input.key) : [PLAN, HALTED],
    next: null,
  }),
  "flags.list_scheduled_changes": (input: In) => ({
    scheduled_changes: input.key ? SCHEDULED.filter((s) => s.key === input.key) : SCHEDULED,
    next: null,
  }),
  "experiments.list": (input: In) => ({
    experiments: input.status ? EXPERIMENTS.filter((e) => e.status === input.status) : EXPERIMENTS,
    next: null,
  }),
  "experiments.get": (input: In) =>
    EXPERIMENTS.find((e) => e.key === input.id || e.id === input.id) ?? EXPERIMENTS[0],
  "experiments.results": (input: In) =>
    input.id === "search-ranking-v3"
      ? { results: [], next: null }
      : {
          results: [{ computed_at: ago(35), window_end: ago(35), result: RESULT }],
          next: null,
        },
  "experiments.readout": READOUT,
  "experiments.power": { n_per_arm: 15_480, n_total: 30_960, baseline_units: 93_000 },
  "metrics.list": { metrics: METRICS, next: null },
  "approval_requests.list": (input: In) => ({
    approval_requests:
      input.status === "pending" ? APPROVALS.filter((a) => a.status === "pending") : APPROVALS,
    next: null,
  }),
  "flags.list_flag_overrides": OVERRIDES,
  "flags.validate_expression": (input: In) => ({
    valid: true,
    locality: "local",
    errors: [],
    cohorts: [],
    kir: ["v", String(input.expression)],
  }),
  "flags.list_revisions": REVISIONS,
  "flags.exposures": EXPOSURES,
  "flags.code_refs": CODE_REFS,
  "flags.explain": {
    key: "checkout-v2",
    value: true,
    variant: "on",
    reason: "SPLIT",
    reason_detail: null,
    rule_id: "r_rollout",
    unit: "u_ada",
    flag_version: 14,
    track: true,
    steps: [
      { step: "enabled", outcome: "pass" },
      { step: "override", outcome: "skip", detail: "no per-user override" },
      { step: "targets", outcome: "skip", detail: "not in a target list" },
      { step: "rule", rule_id: "r_staff", outcome: "no_match" },
      { step: "rule", rule_id: "r_rollout", outcome: "match", bucket: 12.4, rollout: 25 },
    ],
  },
};

const root = "/acme/app/production";
const flagShot = (name: string, path = "") => ({
  area: "flags",
  name,
  route: `${root}/flags/checkout-v2${path}`,
  ops: flagOps,
  waitFor: "Checkout v2",
});

export const FLAG_SHOTS: Shot[] = [
  { area: "flags", name: "list", route: `${root}/flags`, ops: flagOps },
  { area: "flags", name: "list-stale", route: `${root}/flags?view=stale`, ops: flagOps },
  { area: "flags", name: "list-rollouts", route: `${root}/flags?view=rollouts`, ops: flagOps },
  { area: "flags", name: "list-scheduled", route: `${root}/flags?view=scheduled`, ops: flagOps },
  {
    area: "flags",
    name: "list-empty",
    route: "/acme/web/dev/flags",
    ops: {
      ...flagOps,
      "flags.list": { flags: [], next: null },
      "flags.stale_report": { flags: [] },
      "flags.list_rollout_plans": { plans: [], next: null },
      "flags.list_scheduled_changes": { scheduled_changes: [], next: null },
    },
  },
  flagShot("flag-targeting"),
  flagShot("flag-variants", "/variants"),
  flagShot("flag-overrides", "/overrides"),
  flagShot("flag-approvals", "/approvals"),
  flagShot("flag-history", "/history"),
  flagShot("flag-environments", "/environments"),
  flagShot("flag-explain", "/explain"),
  flagShot("flag-usage", "/usage"),
  flagShot("flag-settings", "/settings"),
  { area: "flags", name: "experiments", route: `${root}/experiments`, ops: flagOps },
  {
    area: "flags",
    name: "experiments-empty",
    route: "/acme/web/dev/experiments",
    ops: { ...flagOps, "experiments.list": { experiments: [], next: null } },
  },
  {
    area: "flags",
    name: "experiment-results",
    route: `${root}/experiments/one-page-checkout`,
    ops: flagOps,
    waitFor: "One-page checkout",
  },
  {
    area: "flags",
    name: "experiment-setup",
    route: `${root}/experiments/one-page-checkout/setup`,
    ops: flagOps,
    waitFor: "One-page checkout",
  },
  {
    area: "flags",
    name: "experiment-draft",
    route: `${root}/experiments/search-ranking-v3`,
    ops: flagOps,
    waitFor: "Search ranking v3",
  },
  { area: "flags", name: "experiment-new", route: `${root}/experiments/new`, ops: flagOps },
  { area: "flags", name: "experiment-metrics", route: `${root}/experiments/metrics`, ops: flagOps },
];

// --- behavior policies (05 §8.6) -----------------------------------------------------------------------------------

const DEF = {
  space: "engagement",
  candidates: [
    {
      flag: "pricing-page-experiment",
      variants: ["control", "table", "slider"],
      control: "control",
    },
  ],
  targets: [
    { key: "buyer", weight: 1, kind: "conditioned", event: "purchase", lookback_days: 7 },
    { key: "retained", weight: 0.5, kind: "cohort", cohort: "weekly-active" },
  ],
  distance: "sq_euclidean",
  delta_source: "observational",
  explore_bp: 1000,
  holdout_bp: 500,
  min_margin_z: 1,
  min_dwell_days: 7,
  max_model_age_days: 14,
  refit: "daily",
};

function policy(over: Record<string, unknown> = {}) {
  return {
    id: "pol_pricing",
    env_id: "env_production",
    key: "pricing-personalization",
    name: "Pricing page personalization",
    status: "active",
    definition: DEF,
    preset: "balanced",
    experiment_id: "exp_pol",
    current_model: 6,
    fitted_at: ago(60 * 7),
    assigned_model: 6,
    assigned_at: ago(60 * 6),
    halt_reason: null,
    created_at: ago(60 * 24 * 30),
    updated_at: ago(60 * 7),
    ...over,
  };
}

const POLICIES = [
  policy(),
  policy({
    id: "pol_onb",
    key: "onboarding-path",
    name: "Onboarding path",
    status: "halted",
    preset: "conservative",
    definition: {
      ...DEF,
      candidates: [{ flag: "new-onboarding", variants: ["off", "on"] }],
      delta_source: "randomized",
      explore_bp: 500,
      holdout_bp: 1000,
    },
    current_model: 2,
    halt_reason: { reason: "guardrail", note: "Crash rate +14% in the policy arm", at: ago(90) },
    updated_at: ago(90),
  }),
  policy({
    id: "pol_search",
    key: "search-layout",
    name: "Search results layout",
    status: "learning",
    preset: "aggressive",
    definition: { ...DEF, delta_source: "randomized", explore_bp: 2000, holdout_bp: 200 },
    current_model: 1,
    fitted_at: ago(60 * 20),
  }),
  policy({
    id: "pol_draft",
    key: "checkout-upsell",
    name: "Checkout upsell",
    status: "draft",
    preset: null,
    current_model: null,
    fitted_at: null,
    updated_at: ago(60 * 24 * 2),
  }),
];

const MODELS = [6, 5, 4, 3].map((version, i) => ({
  id: `plm_${version}`,
  version,
  space_model_version: 2,
  delta_source: "observational",
  biased: true,
  badge: "possibly biased (observational)",
  state: i === 3 ? "blocked" : "ready",
  current: i === 0,
  fitted_at: ago(60 * 7 + i * 60 * 24),
}));

const policyOps: Record<string, Fixture> = {
  ...flagOps,
  "policies.list": { policies: POLICIES, next: null },
  "policies.get": (input: In) => POLICIES.find((p) => p.key === input.id) ?? POLICIES[0],
  "policies.results": {
    policy_id: "pol_pricing",
    key: "pricing-personalization",
    status: "active",
    halt_reason: null,
    halted: false,
    experiment_id: "exp_pol",
    experiment_status: "running",
    started_at: ago(60 * 24 * 9),
    control: "holdout",
    arms: [
      { arm: "policy", share: 0.85 },
      { arm: "explore", share: 0.1 },
      { arm: "holdout", share: 0.05 },
    ],
    biased: true,
    badge: "possibly biased (observational)",
    readout: {
      verdict: "ship",
      recommended_variant: "policy",
      shipped_variant: null,
      summary:
        "The policy arm moves users 8.1% closer to the buyer target than the holdout (95% CI +3.0% to +13.2%); purchases +4.4%.",
      computed_at: ago(40),
      banners: [],
    },
    result: {
      computed_at: ago(40),
      window_end: ago(40),
      result: {
        ...RESULT,
        control: "holdout",
        banners: [],
        metrics: RESULT.metrics.slice(0, 3).map((m) => ({
          ...m,
          variants: [
            { ...m.variants[0], variant: "holdout", n: 2_310 },
            {
              ...m.variants[1],
              variant: "explore",
              n: 4_630,
              outcome: "inconclusive",
              significant: false,
            },
            { ...m.variants[1], variant: "policy", n: 39_120 },
          ],
        })),
      },
    },
  },
  "policies.models": { models: MODELS, next: null },
  "policies.model": {
    ...MODELS[0],
    deltas: {
      "pricing-page-experiment": {
        table: { n: 4_210, exploitable: true, delta: [0.081, -0.004, 0.032, -0.051, 0.012] },
        slider: { n: 3_980, exploitable: false, delta: [-0.022, 0.041, -0.007, 0.018, -0.064] },
      },
    },
  },
  "behavior_spaces.get": {
    id: "bsp_1",
    key: "engagement",
    name: "Engagement",
    dims: ["sessions_7d", "pricing_views", "searches", "support_tickets", "days_since_signup"],
  },
  "behavior_spaces.list": {
    behavior_spaces: [{ id: "bsp_1", key: "engagement", name: "Engagement" }],
    next: null,
  },
};

FLAG_SHOTS.push(
  { area: "flags", name: "policies", route: `${root}/policies`, ops: policyOps },
  {
    area: "flags",
    name: "policy-active",
    route: `${root}/policies/pricing-personalization`,
    ops: policyOps,
    waitFor: "Pricing page personalization",
  },
  {
    area: "flags",
    name: "policy-halted",
    route: `${root}/policies/onboarding-path`,
    ops: policyOps,
    waitFor: "Onboarding path",
  },
  {
    area: "flags",
    name: "policy-draft",
    route: `${root}/policies/checkout-upsell`,
    ops: { ...policyOps, "policies.models": { models: [], next: null } },
    waitFor: "Checkout upsell",
  },
);
