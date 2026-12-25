// Screenshot fixtures of the crash and feedback areas (issues, crashes, releases, debug artifacts, alerts, feedback,
// clusters, surveys): deterministic, realistic data keyed by Op name, spread into SHOTS by shots.manifest.ts.
import type { Page } from "@playwright/test";
import type { Fixture, Shot } from "./shots.manifest";

const NOW = Date.now();
/** Whether the shot's viewport is Tailwind's xl or wider. */
const wideShot = (page: Page) => (page.viewportSize()?.width ?? 0) >= 1280;
const ago = (min: number) => new Date(NOW - min * 60_000).toISOString();
const HOUR = 3_600_000;

const ISSUES = [
  [
    "TypeError: Cannot read properties of undefined (reading 'items')",
    "CartView.render (src/cart/CartView.tsx)",
    "escalating",
    "fatal",
    5,
    1932,
    12,
    "mem_2",
  ],
  [
    "NetworkError when attempting to fetch resource",
    "api.request (src/lib/api.ts)",
    "regressed",
    "error",
    4,
    812,
    47,
    "mem_1",
  ],
  [
    "ANR in MainActivity.onResume",
    "com.acme.app.MainActivity",
    "ongoing",
    "error",
    3,
    233,
    95,
    null,
  ],
  ["SIGSEGV in libgfx.so at 0x7f3a29c0", "gfx::Surface::flush", "new", "fatal", 4, 12, 180, null],
  [
    "ChunkLoadError: Loading chunk 412 failed. (timeout: https://cdn.acme.app/static/js/412.8f2c1e.chunk.js)",
    "webpack/runtime/load script",
    "ongoing",
    "error",
    2,
    408,
    260,
    "mem_3",
  ],
  [
    "RangeError: Maximum call stack size exceeded",
    "deepMerge (src/util/merge.ts)",
    "new",
    "warning",
    2,
    3,
    610,
    null,
  ],
  [
    "Unhandled promise rejection: AbortError",
    "useSearch (src/hooks/useSearch.ts)",
    "ongoing",
    "warning",
    1,
    77,
    1440,
    null,
  ],
] as const;

const issue = (i: number) => {
  const [title, culprit, substatus, level, priority, times_seen, last, assignee] = ISSUES[i];
  return {
    id: `iss_${i + 1}`,
    short_id: `APP-${142 - i * 3}`,
    env_id: "env_production",
    title,
    culprit,
    platform: i === 2 ? "java" : i === 3 ? "native" : "javascript",
    level,
    status: "unresolved",
    substatus,
    resolution: null,
    ignore_condition: null,
    priority,
    priority_auto: priority,
    priority_override: null,
    assignee_id: assignee,
    first_seen_at: ago(last * 9 + 4000),
    last_seen_at: ago(last),
    times_seen,
    first_release: i % 2 ? "web@1.4.2" : "web@1.4.3",
    last_release: "web@1.4.3",
    resolved_at: null,
    regressed_at: substatus === "regressed" ? ago(300) : null,
    merged_into_id: null,
    links: [],
    fingerprint: `4f9a1c2b3d4e5f6071829${i}a4b5c6d7e8`,
    grouping_version: 1,
    overflow: false,
  };
};

const wave = (i: number, base: number, amp: number) =>
  Math.max(0, Math.round(base + amp * Math.sin(i / 2.1) + (amp / 2) * Math.cos(i / 0.8)));

const members = {
  members: [
    { id: "mem_1", email: "ada@example.com", name: "Ada Lovelace" },
    { id: "mem_2", email: "grace@example.com", name: "Grace Hopper" },
    { id: "mem_3", email: "linus@example.com", name: "Linus Torvalds" },
  ],
  next: null,
};

const frames = [
  {
    function: "dispatch",
    filename: "node_modules/react-dom/cjs/react-dom.production.js",
    lineno: 3921,
    colno: 14,
    in_app: false,
  },
  {
    function: "commitRoot",
    filename: "node_modules/react-dom/cjs/react-dom.production.js",
    lineno: 2210,
    colno: 7,
    in_app: false,
  },
  {
    function: "CheckoutPage",
    filename: "src/checkout/CheckoutPage.tsx",
    lineno: 88,
    colno: 11,
    in_app: true,
    pre_context: [
      "  const { cart } = useCart();",
      "  const total = useMemo(() => sum(cart), [cart]);",
    ],
    context_line: "  return <CartView cart={cart} total={total} />;",
    post_context: ["}"],
  },
  {
    function: "CartView.render",
    filename: "src/cart/CartView.tsx",
    lineno: 42,
    colno: 23,
    in_app: true,
    symbolicated: true,
    raw: { abs_path: "https://cdn.acme.app/static/js/main.8f2c1e.js", lineno: 1, colno: 48211 },
    pre_context: [
      "export function CartView({ cart, total }: Props) {",
      "  const discount = useDiscount(cart.id);",
      "  // items is undefined while the cart is still loading",
    ],
    context_line: "  const rows = cart.items.map((item) => <Row key={item.id} item={item} />);",
    post_context: ["  return (", '    <section aria-label="Cart">'],
  },
];

const crashPayload = {
  event_id: "crs_1",
  dist: "412",
  fingerprint: ["{{ default }}"],
  exception: [
    {
      type: "TypeError",
      value: "Cannot read properties of undefined (reading 'items')",
      mechanism: { type: "onerror", handled: false },
      stacktrace: { frames },
    },
  ],
  breadcrumbs: [
    {
      ts: NOW - 41_000,
      type: "navigation",
      category: "navigation",
      level: "info",
      message: "/products → /cart",
    },
    {
      ts: NOW - 33_200,
      type: "http",
      category: "fetch",
      level: "info",
      message: "GET /api/cart 200",
      data: { duration_ms: 182 },
    },
    {
      ts: NOW - 21_400,
      type: "default",
      category: "ui.click",
      level: "info",
      message: "button#apply-coupon",
    },
    {
      ts: NOW - 20_900,
      type: "http",
      category: "fetch",
      level: "error",
      message: "POST /api/cart/coupon 500",
      data: { duration_ms: 1204 },
    },
    {
      ts: NOW - 4_300,
      type: "default",
      category: "console",
      level: "warning",
      message: "Cart refetch took 3.9 s",
    },
    {
      ts: NOW - 1_100,
      type: "navigation",
      category: "navigation",
      level: "info",
      message: "/cart → /checkout",
    },
  ],
  contexts: {
    browser: { name: "Chrome", version: "131.0.6778" },
    os: { name: "macOS", version: "15.1" },
    device: { family: "Mac", model: "MacBookPro18,3", arch: "arm64" },
  },
  tags: { route: "/checkout", plan: "pro", locale: "it-IT", "feature.checkout_v2": "on" },
  request: {
    method: "GET",
    url: "https://app.acme.com/checkout?step=2",
    headers: {
      "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
      Referer: "https://app.acme.com/cart",
    },
  },
  extra: { cart_size: 3, experiment: "checkout-v2" },
  session_id: "ses_8f2c1e9a",
  transaction: "/checkout",
  sdk: { name: "ket.javascript", version: "1.6.2" },
  attachments: [
    {
      id: "att_1",
      name: "console.log",
      content_type: "text/plain",
      attachment_type: "event.attachment",
      size: 18_432,
      stored: true,
    },
    {
      id: "att_2",
      name: "screenshot.png",
      content_type: "image/png",
      attachment_type: "event.attachment",
      size: 412_880,
      stored: true,
    },
    {
      id: "att_3",
      name: "redux-state.json",
      content_type: "application/json",
      attachment_type: "event.attachment",
      size: 96_300,
      stored: false,
    },
  ],
  issue_id: "iss_1",
};

const occurrence = (n: number) => ({
  id: n === 0 ? "crs_1" : `crs_${n + 1}`,
  ts: ago(12 + n * 37),
  received_at: ago(12 + n * 37),
  release: n % 3 ? "web@1.4.2" : "web@1.4.3",
  platform: n % 4 === 3 ? "cocoa" : "javascript",
  level: n % 5 === 4 ? "fatal" : "error",
  handled: n % 3 === 1,
  exception_type: ["TypeError", "NetworkError", "ChunkLoadError", "EXC_BAD_ACCESS"][n % 4],
  message: [
    "Cannot read properties of undefined (reading 'items')",
    "when attempting to fetch resource",
    "Loading chunk 412 failed.",
    "KERN_INVALID_ADDRESS at 0x0000000000000010",
  ][n % 4],
  os: n % 4 === 3 ? "iOS" : ["macOS", "Windows", "Android"][n % 3],
  os_version: n % 4 === 3 ? "18.1" : ["15.1", "11", "15"][n % 3],
  device_model: n % 4 === 3 ? "iPhone16,2" : "",
  app_version: "1.4.3",
  distinct_id: n % 5 === 2 ? null : `user_${4200 + n * 17}`,
  user_id: `usr_${n}`,
  session_id: `ses_${n}`,
  identity_verified: n % 2 === 0,
  issue_id: `iss_${(n % 4) + 1}`,
});

const crashDetail = { ...occurrence(0), payload: crashPayload };

const crashContext = {
  id: "crs_1",
  ts: ago(12),
  breadcrumbs: [],
  events_before: [
    ["$pageview", "/checkout", 0.4],
    ["checkout_started", "/checkout", 0.9],
    ["coupon_applied", "/cart", 1.6],
    ["$pageview", "/cart", 2.8],
    ["product_viewed", "/products/aurora-lamp", 4.1],
  ].map(([event, pathname, min], i) => ({
    uuid: `evt_${i}`,
    event,
    pathname,
    ts: new Date(NOW - 12 * 60_000 - Number(min) * 60_000).toISOString(),
  })),
  flags: [
    {
      key: "checkout-v2",
      variant: "on",
      source: "sdk+exposure",
      exposed_variant: "on",
      exposed_at: ago(14),
      flag_id: "flg_1",
      name: "Checkout v2",
      version: 7,
      current_version: 9,
    },
    {
      key: "new-pricing",
      variant: "control",
      source: "exposure",
      exposed_variant: "control",
      exposed_at: ago(20),
      flag_id: "flg_2",
      name: "Pricing page experiment",
      version: 3,
      current_version: 3,
    },
    {
      key: "cart-prefetch",
      variant: "false",
      source: "sdk",
      exposed_variant: null,
      exposed_at: null,
      flag_id: null,
      name: null,
      version: null,
      current_version: null,
    },
  ],
  ai: { conversation_id: null, message_id: null, preceding_request: null },
};

const hourly = Array.from({ length: 24 }, (_, i) => ({
  hour: new Date(Math.floor(NOW / HOUR) * HOUR - (23 - i) * HOUR).toISOString(),
  occurrences: wave(i, 34, 22) + (i > 18 ? 30 : 0),
}));

const issueDetail = {
  ...issue(0),
  assignee_id: "mem_2",
  links: [
    {
      url: "https://github.com/acme/app/issues/1287",
      provider: "github",
      title: "acme/app#1287 Cart crashes while loading",
    },
  ],
  merged_ids: ["iss_31", "iss_44"],
  stats: {
    occurrences: 1932,
    users: 611,
    occurrences_24h: hourly.reduce((a, h) => a + h.occurrences, 0),
    users_24h: 402,
    latest_id: "crs_1",
    hourly,
  },
};

const trends = (input: Record<string, unknown>) => ({
  period: input.period,
  buckets: [],
  issues: ((input.ids as string[]) ?? []).map((id, k) => ({
    id,
    counts: Array.from({ length: input.period === "14d" ? 14 : 24 }, (_, i) =>
      wave(i + k * 3, 20 - k * 2, 12 - k),
    ),
  })),
});

const activities = {
  activities: [
    {
      id: "act_1",
      issue_id: "iss_1",
      kind: "regression",
      actor_kind: "system",
      actor_id: null,
      data: { release: "web@1.4.3" },
      inserted_at: ago(300),
    },
    {
      id: "act_2",
      issue_id: "iss_1",
      kind: "assign",
      actor_kind: "member",
      actor_id: "mem_1",
      data: { to: "mem_2" },
      inserted_at: ago(240),
    },
    {
      id: "act_3",
      issue_id: "iss_1",
      kind: "comment",
      actor_kind: "member",
      actor_id: "mem_2",
      data: {
        text: "Reproduced on a slow 3G profile: the cart renders before /api/cart answers. Fix in #1290.",
      },
      inserted_at: ago(95),
    },
    {
      id: "act_4",
      issue_id: "iss_1",
      kind: "link",
      actor_kind: "member",
      actor_id: "mem_2",
      data: { url: "https://github.com/acme/app/issues/1287" },
      inserted_at: ago(90),
    },
  ],
  next: null,
};

const tags = {
  days: 30,
  total: 1932,
  tags: [
    {
      key: "browser",
      values: [
        { value: "Chrome", count: 1210 },
        { value: "Safari", count: 488 },
        { value: "Firefox", count: 201 },
        { value: "Edge", count: 33 },
      ],
    },
    {
      key: "os",
      values: [
        { value: "macOS", count: 902 },
        { value: "Windows", count: 744 },
        { value: "iOS", count: 286 },
      ],
    },
    {
      key: "route",
      values: [
        { value: "/checkout", count: 1650 },
        { value: "/cart", count: 282 },
      ],
    },
  ],
};

const alertRules = {
  rules: [
    {
      id: "alr_1",
      env_id: "env_production",
      name: "New fatal crashes",
      match: "any",
      conditions: [{ type: "new_issue" }, { type: "frequency", count: 50, window_s: 3600 }],
      filters: [{ type: "level", in: ["fatal"] }],
      actions: [{ type: "slack", channel: "#oncall" }, { type: "pagerduty" }],
      action_interval_s: 1800,
      digest: null,
      enabled: true,
    },
    {
      id: "alr_2",
      env_id: "env_production",
      name: "Regressions in checkout",
      match: "all",
      conditions: [{ type: "regression" }, { type: "priority_at_least", priority: 4 }],
      filters: [
        { type: "tag", key: "route", in: ["/checkout"] },
        { type: "release", in: ["web@1.4.3"] },
      ],
      actions: [{ type: "email", to: ["team@acme.com"] }],
      action_interval_s: 3600,
      digest: "day",
      enabled: true,
    },
    {
      id: "alr_3",
      env_id: "env_production",
      name: "Users hit by ANRs",
      match: "any",
      conditions: [{ type: "users", count: 100, window_s: 86400 }],
      filters: [],
      actions: [
        { type: "webhook", url_secret: "ketHook", secret: "ketHookSigning" },
        { type: "discord", url: "https://discord.example/hook", mention: "here" },
        { type: "script", script: "pager", job: "crash-alert" },
      ],
      action_interval_s: 1800,
      digest: null,
      enabled: false,
    },
  ],
  next: null,
};

const RELEASES = [
  "web@1.4.3",
  "web@1.4.2",
  "web@1.4.1",
  "web@1.4.0",
  "web@1.3.9",
  "nightly-2026-11-20",
];
const releases = {
  releases: RELEASES.map((version, i) => ({
    id: `rel_${i}`,
    project_id: "prj_app",
    version,
    semver: !version.startsWith("nightly"),
    first_seen_at: ago(60 * 24 * (i * 4 + 1)),
    deploys:
      i < 4
        ? [
            {
              id: `dep_${i}`,
              release_id: `rel_${i}`,
              version,
              env_id: "env_production",
              deployed_at: ago(60 * 24 * (i * 4 + 1) - 90),
              url: i === 0 ? "https://app.acme.com" : null,
            },
          ]
        : [],
  })),
  next: null,
};
const HEALTH = [
  [0.9912, 0.9874, 0.58, 48_210, 424, 1210, 38, 29_110, 367],
  [0.9861, 0.9802, 0.31, 25_880, 359, 902, 21, 16_024, 318],
  [0.9524, 0.9411, 0.08, 6_420, 305, 410, 9, 4_118, 242],
  [0.9933, 0.9902, 0.02, 1_510, 10, 33, 1, 960, 9],
  [0.9971, 0.9968, 0.01, 402, 1, 8, 0, 310, 1],
] as const;
const health = (input: Record<string, unknown>) => ({
  from: input.from,
  to: input.to,
  approximate: !input.exact,
  releases: HEALTH.map(
    ([cfs, cfu, adoption, sessions, crashed, errored, abnormal, users, crashed_users], i) => ({
      release: RELEASES[i],
      sessions,
      errored_sessions: errored,
      abnormal_sessions: abnormal,
      crashed_sessions: crashed,
      users,
      crashed_users,
      crash_free_sessions: cfs,
      crash_free_users: cfu,
      adoption,
    }),
  ).filter((r) => !input.release || r.release === input.release),
});

const uploads = {
  uploads: [
    ["aup_1", "bundle", "web-1.4.3-sourcemaps.zip", "web@1.4.3", "done", null, 18_400_000, 42],
    ["aup_2", "dsym", "Acme.app.dSYM.zip", "ios@4.2.0", "processing", null, 214_000_000, 0],
    ["aup_3", "proguard", "mapping.txt", "android@4.2.0", "done", null, 9_800_000, 1],
    [
      "aup_4",
      "bundle",
      "web-1.4.2-sourcemaps.zip",
      "web@1.4.2",
      "failed",
      "the bundle has no manifest.json (expected at the archive root)",
      17_900_000,
      0,
    ],
  ].map(([id, type, name, release, status, error, size_bytes, artifact_count], i) => ({
    id,
    project_id: "prj_app",
    type,
    name,
    release,
    dist: i === 0 ? "412" : null,
    status,
    error,
    size_bytes,
    max_bytes: 524_288_000,
    artifact_count,
    created_by: "mem_1",
    inserted_at: ago(30 + i * 400),
    updated_at: ago(29 + i * 400),
  })),
  next: null,
};
const artifacts = {
  artifacts: [
    [
      "sourcemap",
      "~/static/js/main.8f2c1e.js",
      "c941d872-b1a3-4e5f-9a1b-2c3d4e5f6a7b",
      "web@1.4.3",
      2_480_112,
      ["sourcemap", "sources"],
      14,
    ],
    [
      "sourcemap",
      "~/static/js/412.8f2c1e.chunk.js",
      "0e1f2a3b-4c5d-6e7f-8091-a2b3c4d5e6f7",
      "web@1.4.3",
      412_330,
      ["sourcemap", "sources"],
      90,
    ],
    [
      "proguard",
      "mapping.txt",
      "7a1c9e44-2d0b-5f13-b8e2-6c4f0d9a1e35",
      "android@4.2.0",
      9_800_000,
      ["mapping"],
      null,
    ],
    [
      "macho",
      "Acme",
      "b5e3a7c1-9f02-3d84-a6e1-0c7b2f4d8e19",
      "ios@4.2.0",
      48_200_100,
      ["debug", "symtab", "unwind"],
      1440,
    ],
  ].map(([kind, path, debug_id, release, size_bytes, features, used], i) => ({
    id: `art_${i}`,
    project_id: "prj_app",
    upload_id: "aup_1",
    kind,
    debug_id,
    code_id: null,
    arch: kind === "macho" ? "arm64" : null,
    release,
    dist: null,
    path,
    code_file: null,
    size_bytes,
    features,
    cache_format: 1,
    last_used_at: used == null ? null : ago(Number(used)),
    inserted_at: ago(30),
  })),
  next: null,
};

export const crashOps: Record<string, Fixture> = {
  "members.list": members,
  "issues.list": (input: Record<string, unknown>) => ({
    issues: ISSUES.map((_, i) => issue(i)).filter(
      (i) =>
        (!input.substatus || i.substatus === input.substatus) &&
        (!input.first_release || i.first_release === input.first_release),
    ),
    next: null,
  }),
  "issues.trends": trends,
  "issues.get": issueDetail,
  "issues.tags": tags,
  "issues.activities": activities,
  "crashes.get": crashDetail,
  "crashes.context": crashContext,
  "crashes.list": {
    occurrences: Array.from({ length: 12 }, (_, i) => occurrence(i)),
    next: "cur_2",
  },
  "crash_alert_rules.list": alertRules,
  "crash_alert_rules.deliveries": {
    deliveries: [
      ["sent", 0, null, "2026-11-21T09:58:00Z"],
      [
        "retrying",
        2,
        "script pager has no live jobs.run:crash-alert handler in this environment",
        "2026-11-21T09:58:00Z",
      ],
      ["sent", 1, null, "2026-11-21T09:58:00Z"],
      ["failed", 0, "alert delivery failed: http 410", "2026-11-20T17:12:00Z"],
      ["cancelled", 1, "the rule, its action or the environment is gone", "2026-11-19T08:40:00Z"],
    ].map(([state, action, error, at], i) => ({
      id: String(1042 - i),
      action,
      event: "trigger",
      issue_id: `iss_${i + 1}`,
      short_id: `APP-${120 - i}`,
      title:
        i === 1
          ? "ANR: main thread blocked for 5.2 s in CheckoutActivity.onResume"
          : "TypeError: Cannot read properties of undefined (reading 'total')",
      state,
      attempt: state === "failed" ? 5 : 1,
      max_attempts: 5,
      error,
      inserted_at: at,
      finished_at: state === "retrying" ? null : at,
    })),
    next: null,
  },
  "secrets.list": {
    secrets: ["ketHook", "ketHookSigning", "pagerdutyKey", "slackBotToken"].map((name) => ({
      name,
    })),
    next: null,
  },
  "scripts.hooks_catalog": {
    grammar: "<family>[.background][:<key>]",
    hooks: [],
    registered: [
      ["pager", "Pager", "crash-alert"],
      ["pager", "Pager", "escalate"],
      ["ops-bot", "Ops bot", "crash-alert"],
    ].map(([script, name, key]) => ({
      hook: `jobs.run:${key}`,
      family: "jobs.run",
      variant: "sync",
      key,
      env_id: "env_production",
      script,
      script_name: name,
      script_id: `scr_${script}`,
      version: 3,
      track: "stable",
    })),
  },
  "feedback.list": { feedback: [], next: null },
  "releases.list": (input: Record<string, unknown>) => ({
    ...releases,
    releases: releases.releases.filter((r) => !input.version || r.version === input.version),
  }),
  "release_health.get": health,
  "artifacts.list_uploads": uploads,
  "artifacts.list": artifacts,
  "crashes.symbolizer_status": {
    nodes: [
      {
        node: "ket@10.0.0.5",
        running: true,
        ready: true,
        version: "0.4.1",
        restarts: 0,
        threads: 8,
      },
      {
        node: "ket@10.0.0.6",
        running: true,
        ready: false,
        version: "0.4.1",
        restarts: 3,
        threads: 8,
        error: "warming the symcache (412 of 980 files)",
      },
    ],
  },
  "crash_settings.get": {
    env_id: "env_production",
    attachment_max_bytes: 20 * 1024 * 1024,
    minidump_max_bytes: 100 * 1024 * 1024,
    report_filter: {
      min_level: "error",
      new_or_regressed_only: true,
      clients: ["server"],
      max_per_issue_per_minute: 60,
    },
  },
  "grouping_rules.get": {
    env_id: "env_production",
    fingerprint_rules: [{ match: { type: "ChunkLoadError" }, fingerprint: ["chunk-load"] }],
    stack_rules: [{ match: { path_glob: "**/node_modules/**" }, action: "-app" }],
  },
  "ownership_rules.get": {
    env_id: "env_production",
    ownership_rules: [{ match: { path_glob: "src/checkout/**" }, assignee: "mem_2" }],
  },
  "crashes.spool_status": {
    nodes: [
      {
        node: "ket@10.0.0.5",
        used_bytes: 812 * 1024 * 1024,
        max_bytes: 5 * 1024 ** 3,
        files: 1432,
        oldest_file_at: ago(60 * 70),
        retention_s: 604_800,
      },
      { node: "ket@10.0.0.7", error: "timeout" },
    ],
  },
};

// --- feedback ---------------------------------------------------------------------------------------------------

const OPTIONS = [
  { value: "negative", label: "Negative", icon: "😞", score: 0 },
  { value: "neutral", label: "Neutral", icon: "😐", score: 0.5 },
  { value: "positive", label: "Positive", icon: "🙂", score: 1 },
];
const fbSettings = (input: Record<string, unknown>) => ({
  project_id: "prj_app",
  env_id: input.env_id ?? null,
  scope: input.env_id ? "env" : "project",
  stored: {},
  effective: {
    sentiment_options: OPTIONS,
    kinds: ["bug", "idea", "praise", "question", "other"],
    email_field: true,
    screenshots: true,
    consent_text: null,
    ai_triage: true,
    ai_triage_daily_cap: 2000,
    cluster_threshold: 0.82,
    survey_cooldown_days: 14,
    version: "v1",
  },
  source: "project",
});

const MESSAGES = [
  [
    "The coupon field does nothing when I press Apply, tried three codes from the newsletter.",
    "bug",
    "new",
    0,
    2,
    ["checkout", "coupons"],
    "Coupons ignored at checkout",
    true,
  ],
  [
    "Love the new dark mode, finally my eyes thank you.",
    "praise",
    "triaged",
    1,
    null,
    [],
    "Praise for dark mode",
    false,
  ],
  [
    "Could you add export to CSV for the order history? We reconcile monthly.",
    "idea",
    "triaged",
    0.5,
    3,
    ["export"],
    "Wants CSV export of orders",
    false,
  ],
  [
    "App crashed right after I uploaded a photo for my profile.",
    "bug",
    "in_progress",
    0,
    1,
    ["crash"],
    "Crash after profile photo upload",
    true,
  ],
  [
    "Where can I change the invoice address?",
    "question",
    "closed",
    0.5,
    null,
    ["billing"],
    null,
    false,
  ],
  [
    "Search results are slow on mobile, takes 5+ seconds on 4G.",
    "bug",
    "new",
    0,
    3,
    ["performance"],
    "Slow mobile search",
    false,
  ],
  ["支払いページでエラーが出ます", "bug", "new", 0, 2, [], "Payment page error (Japanese)", false],
] as const;

const feedbackItem = (i: number) => {
  const [message, kind, status, score, priority, tags, summary, screenshot] = MESSAGES[i];
  const opt = OPTIONS.find((o) => o.score === score);
  return {
    id: `fbk_${i + 1}`,
    env_id: "env_production",
    source: i % 3 === 1 ? "survey" : i === 3 ? "crash_dialog" : "widget",
    kind,
    status,
    priority,
    category: i === 4 ? "billing" : null,
    tags: [...tags],
    assignee_member_id: i % 3 === 0 ? "mem_2" : null,
    message,
    rating: null,
    rating_scale: null,
    sentiment: opt ?? null,
    estimated_score: null,
    email: i % 2 ? null : "customer@example.com",
    url: "https://app.acme.com/checkout",
    user_id: `usr_${i}`,
    app_user_id: `u_${1000 + i}`,
    anonymous_id: null,
    identity_verified: i % 2 === 0,
    session_id: "ses_8f2c1e9a",
    crash_id: i === 3 ? "crs_1" : null,
    issue_id: i === 3 ? "iss_1" : null,
    event_id: null,
    ai_conversation_id: null,
    ai_message_id: null,
    ai_request_id: null,
    has_screenshot: screenshot,
    screenshot_url: null,
    metadata: {
      plan: i % 2 ? "free" : "pro",
      app_version: "1.4.3",
      locale: i === 6 ? "ja-JP" : "en-GB",
    },
    ai: summary
      ? {
          category: kind === "bug" ? "defect" : kind,
          sentiment_value: opt?.value ?? null,
          sentiment_score: score,
          urgency: priority ?? 2,
          summary,
          language: i === 6 ? "ja" : "en",
        }
      : null,
    cluster_id: i === 0 ? "fcl_1" : null,
    survey_id: null,
    ai_triaged_at: summary ? ago(30 + i * 50) : null,
    inserted_at: ago(18 + i * 95),
    updated_at: ago(18 + i * 95),
  };
};

const survey = {
  id: "srv_1",
  project_id: "prj_app",
  key: "nps-q4",
  name: "NPS Q4 2026",
  description: "Quarterly recommendation survey, shown after the third order.",
  type: "nps",
  questions: [
    {
      id: "nps",
      type: "nps",
      prompt: "How likely are you to recommend Acme to a friend?",
      required: true,
      low_label: "Not likely",
      high_label: "Very likely",
      logic: [{ if: "gte", value: 9, goto: "csat" }],
    },
    {
      id: "why",
      type: "open_text",
      prompt: "What is the main reason for your score?",
      required: false,
    },
    { id: "csat", type: "csat", prompt: "How satisfied are you with checkout?", required: false },
    {
      id: "where",
      type: "multi_choice",
      prompt: "Where do you shop with us?",
      required: false,
      choices: [
        { value: "web", label: "Website" },
        { value: "ios", label: "iOS app" },
        { value: "android", label: "Android app" },
      ],
      other: true,
      none: true,
    },
  ],
  archived: false,
  states: [
    {
      env_id: "env_production",
      survey_id: "srv_1",
      status: "active",
      targeting: { when: "person.orders >= 3", percentage: 25 },
      starts_at: null,
      ends_at: null,
      updated_at: ago(3000),
    },
    {
      env_id: "env_staging",
      survey_id: "srv_1",
      status: "paused",
      targeting: null,
      starts_at: null,
      ends_at: null,
      updated_at: ago(5000),
    },
  ],
  inserted_at: ago(9000),
  updated_at: ago(3000),
};
const surveys = {
  surveys: [
    survey,
    {
      ...survey,
      id: "srv_2",
      key: "checkout-csat",
      name: "Checkout CSAT",
      description: "After a completed order.",
      type: "csat",
      questions: survey.questions.slice(2),
      states: [],
      updated_at: ago(800),
    },
    {
      ...survey,
      id: "srv_3",
      key: "onboarding-ces",
      name: "Onboarding effort",
      description: null,
      type: "ces",
      questions: [
        { id: "ces", type: "ces", prompt: "How easy was it to get started?", required: true },
      ],
      states: [{ ...survey.states[0], env_id: "env_production", status: "completed" }],
      updated_at: ago(20_000),
    },
  ],
  next: null,
};

// survey sources (14 §12): a Typeform form, its proposed mapping and the linked state
const formMapping = [
  {
    ref: "tf_nps",
    title: "How likely are you to recommend Acme to a friend?",
    kind: "opinion_scale",
    type: "nps",
    id: "nps",
    low: 0,
    high: 10,
  },
  {
    ref: "tf_why",
    title: "What is the main reason for your score?",
    kind: "long_text",
    type: "open_text",
    id: "why",
  },
  {
    ref: "tf_csat",
    title: "How satisfied are you with checkout?",
    kind: "rating",
    type: "csat",
    id: "csat",
    low: 1,
    high: 5,
  },
  {
    ref: "tf_where",
    title: "Where do you shop with us?",
    kind: "multiple_choice",
    type: "multi_choice",
    id: "where",
    choices: [
      { label: "Website", value: "website" },
      { label: "iOS app", value: "ios_app" },
      { label: "Android app", value: "android_app" },
    ],
  },
  { ref: "tf_rank", title: "Rank these features", kind: "ranking", type: "skip" },
  { ref: "ket_respondent", title: "ket_respondent", kind: "hidden", type: "respondent" },
];
const linkedSurvey = {
  ...survey,
  external: {
    integration: "int_typeform",
    kind: "typeform",
    form_id: "aBcD1234",
    title: "Acme NPS · Q4",
    url: "https://acme.typeform.com/to/aBcD1234",
    mapping: formMapping,
    respondent: { param: "ket_respondent", kind: "app_user_id", signed: true },
    store_respondent_email: false,
    pending: ["tf_rank"],
    changed: [],
    push: { status: "registered", at: "2026-12-01T09:12:00Z" },
    last_response_at: "2026-12-09T08:41:00Z",
    linked_at: "2026-12-01T09:12:00Z",
  },
};
const importRun = (
  id: string,
  kind: string,
  status: string,
  stats: object,
  at: string,
  error?: string,
) => ({
  id,
  integration_id: "int_typeform",
  env_id: "env_production",
  kind,
  status,
  stats,
  error: error ?? null,
  started_at: at,
  finished_at: status === "running" ? null : at.replace(/:00Z$/, ":03Z"),
});
const sourceOps: Record<string, Fixture> = {
  "integrations.list": {
    integrations: [
      {
        id: "int_typeform",
        kind: "typeform",
        name: "typeform",
        scope: "project",
        status: "ok",
        enabled: true,
      },
      {
        id: "int_tally",
        kind: "tally",
        name: "tally",
        scope: "project",
        status: "ok",
        enabled: true,
      },
    ],
    next: null,
  },
  "forms.list": {
    forms: [
      { id: "aBcD1234", title: "Acme NPS · Q4", url: "https://acme.typeform.com/to/aBcD1234" },
      {
        id: "eFgH5678",
        title: "Onboarding feedback",
        url: "https://acme.typeform.com/to/eFgH5678",
      },
    ],
  },
  "forms.preview_mapping": {
    form: { id: "aBcD1234", title: "Acme NPS · Q4", hidden: ["ket_respondent"] },
    mapping: formMapping,
    respondent: { param: "ket_respondent", kind: "app_user_id", signed: true },
  },
  "surveys.import_runs": {
    runs: [
      importRun(
        "isr_4",
        "sync",
        "ok",
        { imported: 12, duplicates: 2, updated: 0, skipped: 0, failed: 0 },
        "2026-12-09T08:45:00Z",
      ),
      importRun(
        "isr_3",
        "sync",
        "ok",
        { imported: 4, duplicates: 0, updated: 1, skipped: 0, failed: 0 },
        "2026-12-09T08:30:00Z",
      ),
      importRun(
        "isr_2",
        "sync",
        "error",
        {},
        "2026-12-08T22:00:00Z",
        "typeform answered 429: rate limited",
      ),
      importRun(
        "isr_1",
        "backfill",
        "ok",
        { imported: 318, duplicates: 0, updated: 0, skipped: 3, failed: 0 },
        "2026-12-01T09:12:00Z",
      ),
    ],
    next: null,
  },
  "surveys.link": {
    url: "https://acme.typeform.com/to/aBcD1234#ket_respondent=ket_rt_SFMyNTY.g2gDbQ",
  },
};

const feedbackOps: Record<string, Fixture> = {
  "members.list": members,
  "feedback_settings.get": fbSettings,
  "feedback.list": (input: Record<string, unknown>) => ({
    feedback: MESSAGES.map((_, i) => feedbackItem(i)).filter(
      (f) => !input.status || f.status === input.status,
    ),
    next: null,
  }),
  "feedback.get": { ...feedbackItem(0), screenshot_url: null, has_screenshot: false },
  "feedback.triage": { queued: true, ai_triage: true },
  "feedback_clusters.list": {
    clusters: [
      [
        "Coupons ignored at checkout",
        "Users report that valid coupon codes are not applied; most mention newsletter codes and the Apply button.",
        48,
        "iss_1",
      ],
      [
        "Slow search on mobile",
        "Search takes several seconds on mobile networks, mostly 4G in Italy and Spain.",
        21,
        null,
      ],
      [
        "Export order history",
        "Requests for CSV or PDF export of past orders for bookkeeping.",
        13,
        null,
      ],
      ["Dark mode praise", null, 6, null],
    ].map(([title, summary, size, issue_id], i) => ({
      id: `fcl_${i + 1}`,
      env_id: "env_production",
      title,
      summary,
      size,
      status: "open",
      title_edited: i === 2,
      issue_id,
      merged_into_id: null,
      inserted_at: ago(9000),
      updated_at: ago(40 + i * 300),
    })),
    next: null,
  },
  "surveys.list": surveys,
  "surveys.get": survey,
  "surveys.results": {
    survey_id: "srv_1",
    responses: 1284,
    test_responses: 3,
    questions: [
      {
        id: "nps",
        type: "nps",
        answered: 1284,
        distribution: {
          "0": 22,
          "2": 18,
          "4": 31,
          "5": 44,
          "6": 70,
          "7": 151,
          "8": 238,
          "9": 340,
          "10": 370,
        },
        promoters: 710,
        passives: 389,
        detractors: 185,
        nps: 41.3,
      },
      { id: "why", type: "open_text", answered: 802 },
      {
        id: "csat",
        type: "csat",
        answered: 640,
        distribution: { "1": 18, "2": 31, "3": 96, "4": 260, "5": 235 },
        csat: 77.3,
        average: 4.04,
      },
    ],
    sentiment: {
      average_score: 0.68,
      counts: { positive: 690, neutral: 402, negative: 170, meh: 22 },
    },
  },
  "flags.validate_expression": { valid: true, locality: "local", errors: [] },
};

const empty = (key: string) => ({ [key]: [], next: null });

export const CRASH_SHOTS: Shot[] = [
  { area: "crash", name: "issues", route: "/acme/app/production/issues", ops: crashOps },
  {
    area: "crash",
    name: "issues-empty",
    route: "/acme/web/dev/issues",
    ops: { ...crashOps, "issues.list": empty("issues") },
  },
  { area: "crash", name: "issue", route: "/acme/app/production/issues/iss_1", ops: crashOps },
  {
    area: "crash",
    name: "issue-occurrence",
    route: "/acme/app/production/issues/iss_1/occurrences/crs_1",
    ops: crashOps,
  },
  { area: "crash", name: "crashes", route: "/acme/app/production/crashes", ops: crashOps },
  { area: "crash", name: "crash", route: "/acme/app/production/crashes/crs_1", ops: crashOps },
  { area: "crash", name: "releases", route: "/acme/app/production/releases", ops: crashOps },
  {
    area: "crash",
    name: "release",
    route: "/acme/app/production/releases/web%401.4.3",
    ops: crashOps,
  },
  {
    area: "crash",
    name: "debug-artifacts",
    route: "/acme/app/production/debug-artifacts",
    ops: crashOps,
  },
  {
    area: "crash",
    name: "crash-alerts",
    route: "/acme/app/production/settings/crash-alerts",
    ops: crashOps,
  },
  {
    area: "crash",
    name: "crash-alert-new",
    route: "/acme/app/production/settings/crash-alerts",
    ops: crashOps,
    play: async (page) => {
      await page.getByRole("button", { name: "New alert rule" }).first().click();
      const dialog = page.getByRole("dialog");
      await dialog.waitFor();
      await dialog.getByRole("button", { name: "Add filter" }).click();
      await dialog.getByRole("button", { name: "Add action" }).click();
      const card = dialog.getByRole("group", { name: "Action 2" });
      await card.getByRole("combobox", { name: "Channel" }).click();
      await page.getByRole("option", { name: "Run a script" }).click();
    },
  },
  {
    area: "crash",
    name: "crash-alert-edit",
    route: "/acme/app/production/settings/crash-alerts",
    ops: crashOps,
    play: async (page) => {
      await page.getByRole("button", { name: /^More actions Users hit by ANRs/ }).click();
      await page.getByRole("menuitem", { name: "Edit" }).click();
      await page.getByRole("dialog").waitFor();
      await page.getByRole("group", { name: "Action 3" }).scrollIntoViewIfNeeded();
    },
  },
  {
    area: "crash",
    name: "crash-alert-deliveries",
    route: "/acme/app/production/settings/crash-alerts",
    ops: crashOps,
    play: async (page) => {
      await page.getByRole("button", { name: /^More actions Users hit by ANRs/ }).click();
      await page.getByRole("menuitem", { name: "Delivery history" }).click();
      await page.getByRole("table", { name: "Delivery history" }).waitFor();
    },
  },
  {
    area: "crash",
    name: "crash-settings",
    route: "/acme/app/production/settings/crashes",
    ops: crashOps,
  },
  { area: "feedback", name: "inbox", route: "/acme/app/production/feedback", ops: feedbackOps },
  {
    area: "feedback",
    name: "inbox-empty",
    route: "/acme/web/dev/feedback?cluster_id=fcl_9",
    ops: { ...feedbackOps, "feedback.list": empty("feedback") },
  },
  {
    area: "feedback",
    name: "detail",
    route: "/acme/app/production/feedback/fbk_1",
    ops: feedbackOps,
  },
  {
    area: "feedback",
    name: "detail-suggestion",
    route: "/acme/app/production/feedback/fbk_1",
    ops: {
      ...feedbackOps,
      "feedback.suggest_triage": {
        status: "triaged",
        assignee_member_id: null,
        priority: 2,
        sentiment: "negative",
        category: "checkout",
        tags: ["coupons", "mobile"],
        reason: "Coupons are ignored at checkout on mobile, which blocks paid orders.",
        cost_micros: 310,
      },
    },
    play: async (page) => {
      await page.getByRole("button", { name: "Suggest triage with AI" }).click();
      await page.getByRole("button", { name: "Generate" }).click();
      await page.getByRole("region", { name: "Suggested triage" }).waitFor();
    },
  },
  {
    area: "feedback",
    name: "clusters",
    route: "/acme/app/production/feedback/clusters",
    ops: feedbackOps,
  },
  { area: "feedback", name: "surveys", route: "/acme/app/production/surveys", ops: feedbackOps },
  {
    area: "feedback",
    name: "survey",
    route: "/acme/app/production/surveys/srv_1",
    ops: feedbackOps,
  },
  {
    area: "feedback",
    name: "survey-questions",
    route: "/acme/app/production/surveys/srv_1?tab=questions",
    ops: feedbackOps,
    play: async (page) => {
      // the preview is mounted beside the editor only from xl (1280px) up (survey-editor.tsx useWide)
      if (wideShot(page))
        await page.locator("[data-ket-survey]").first().waitFor({ state: "attached" });
    },
  },
  {
    area: "feedback",
    name: "survey-questions-choice",
    route: "/acme/app/production/surveys/srv_1?tab=questions",
    ops: feedbackOps,
    play: async (page) => {
      await page.getByRole("button", { name: /Where do you shop/ }).click();
      await page.getByRole("button", { name: "Add Logic" }).click();
      if (wideShot(page))
        await page.locator("[data-ket-survey]").first().waitFor({ state: "attached" });
    },
  },
  {
    area: "feedback",
    name: "survey-test",
    route: "/acme/app/production/surveys/srv_1",
    ops: feedbackOps,
    click: "Take test survey",
    play: async (page) => {
      await page.getByRole("dialog").locator("[data-ket-survey]").waitFor({ state: "attached" });
    },
  },
  {
    area: "feedback",
    name: "survey-targeting",
    route: "/acme/app/production/surveys/srv_1?tab=targeting",
    ops: feedbackOps,
  },
  {
    area: "feedback",
    name: "survey-source",
    route: "/acme/app/production/surveys/srv_1?tab=source",
    ops: { ...feedbackOps, ...sourceOps, "surveys.get": linkedSurvey },
    waitFor: "Acme NPS · Q4",
  },
  {
    area: "feedback",
    name: "survey-source-pick",
    route: "/acme/app/production/surveys/srv_1?tab=source",
    ops: { ...feedbackOps, ...sourceOps },
    waitFor: "Pick a form",
    play: async (page) => {
      await page.getByRole("combobox", { name: "Form", exact: true }).click();
      await page.getByRole("option", { name: "Acme NPS · Q4" }).click();
      await page.getByRole("table", { name: "Mapping" }).waitFor();
    },
  },
  {
    area: "feedback",
    name: "survey-targeting-kex",
    route: "/acme/app/production/surveys/srv_1?tab=targeting",
    ops: feedbackOps,
    play: async (page) => {
      await page.getByRole("button", { name: "Expand editor" }).first().click();
      await page.locator(".monaco-editor").first().waitFor();
    },
  },
  {
    area: "feedback",
    name: "settings",
    route: "/acme/app/production/settings/feedback",
    ops: feedbackOps,
  },
];
