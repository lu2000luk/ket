// Screenshot fixtures of the automation area (OXU-329): scripts list, editor (real Monaco on the token theme),
// versions and a side-by-side diff, deployments with a canary, invocations, scratchpad and the git browser.
// Deterministic data, relative to "now" only through `ago`.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { Fixture, Shot } from "./shots.manifest";

// a scratch run's stream as KetWeb.ScratchStream sends it: each `data` is the whole event `{id, event, ts, t_us, data}`
const scratchEvent = (id: number, event: string, t_us: number, data: unknown) =>
  `id: ${id}
event: ${event}
data: ${JSON.stringify({ id, event, ts: 1_796_060_215_455 + Math.round(t_us / 1000), t_us, data })}

`;
const SCRATCH_STREAM = [
  scratchEvent(1, "log", 2_400, { level: "info", message: "hello", at: 1_796_060_215_455 }),
  scratchEvent(2, "log", 2_400, {
    level: "info",
    message: `user ${JSON.stringify({ id: "usr_8f2k", plan: "pro", seats: 12, tags: ["beta", "eu"], trial: false, owner: null })}`,
  }),
  scratchEvent(3, "call", 4_900, { op: "users.get", status: "ok", us: 1840 }),
  scratchEvent(4, "log", 5_300, { level: "warn", message: "3 users without an email" }),
  scratchEvent(5, "result", 186_000, {
    value: {
      ok: true,
      count: 3,
      users: [
        { id: "usr_8f2k", email: "ada@example.com", plan: "pro" },
        { id: "usr_91ma", email: null, plan: "free" },
        { id: "usr_0x7q", email: "lin@example.com", plan: "team" },
      ],
    },
  }),
  scratchEvent(6, "done", 197_000, {
    status: "ok",
    wall_ms: 197,
    cpu_ms: 12,
    build_ms: 41,
    bridge_calls: 1,
  }),
].join("");

const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const sha = (c: string) => c.repeat(40);
const HEAD = sha("a");

const SCRIPTS = [
  ["scr_1", "welcome-email", "Welcome email", "js", "dashboard", 18],
  ["scr_2", "crash-triage", "Crash triage and paging", "js", "git", 95],
  ["scr_3", "churn-score", "Churn score", "elixir", "cli", 300],
  ["scr_4", "stripe-sync", "Stripe revenue sync", "js", "agent", 1440],
  [
    "scr_5",
    "legacy-import-of-every-historical-event-from-the-old-tracker",
    "Legacy import of every historical event from the old tracker (one-off)",
    "js",
    "template",
    43_200,
  ],
  ["scr_6", "feedback-router", "Feedback router", "js", "dashboard", 2880],
  ["scr_7", "order-sync", "Order sync in n8n", "external", "dashboard", 4300],
] as const;

const deployments = (input: Record<string, unknown>) => {
  const all = [
    {
      script_id: "scr_1",
      track: "stable",
      status: "active",
      version_id: "scv_01hw3k9x7d2",
      rollout_bp: 10_000,
    },
    {
      script_id: "scr_1",
      track: "canary",
      status: "active",
      version_id: "scv_01hw3m2p4q8",
      rollout_bp: 2500,
    },
    {
      script_id: "scr_2",
      track: "stable",
      status: "active",
      version_id: "scv_01hv8r1z0c5",
      rollout_bp: 10_000,
    },
    {
      script_id: "scr_3",
      track: "stable",
      status: "paused",
      version_id: "scv_01hs2a7b9e1",
      rollout_bp: 10_000,
    },
    {
      script_id: "scr_4",
      track: "stable",
      status: "active",
      version_id: "scv_01hq0n5w3t6",
      rollout_bp: 10_000,
    },
  ].map((d, i) => ({
    id: `dpl_${i}`,
    env_id: "env_production",
    created_at: ago(60 * (i + 1)),
    ...d,
  }));
  return {
    deployments: all.filter(
      (d) =>
        (!input.status || d.status === input.status) && (!input.track || d.track === input.track),
    ),
    next: null,
  };
};

export const listOps: Record<string, Fixture> = {
  "scripts.list": {
    scripts: SCRIPTS.map(([id, slug, name, runtime, origin, mins]) => ({
      id,
      slug,
      name,
      runtime,
      origin,
      updated_at: ago(mins),
      created_at: ago(mins + 600),
    })),
    next: null,
  },
  "script_deployments.list": deployments,
  "script_handlers.list": {
    version: 42,
    hooks: [
      {
        hook: "events.trigger:signup",
        handlers: [{ script: "welcome-email", priority: 100, stable: {}, canary: {} }],
      },
      {
        hook: "crash.report",
        handlers: [
          { script: "crash-triage", priority: 10, stable: {} },
          { script: "feedback-router", priority: 50, stable: {} },
        ],
      },
      { hook: "revenue.event", handlers: [{ script: "stripe-sync", priority: 100, stable: {} }] },
      {
        hook: "feedback.submitted",
        handlers: [{ script: "feedback-router", priority: 100, stable: {} }],
      },
    ],
  },
};

const SCRIPT = {
  id: "scr_1",
  slug: "welcome-email",
  name: "Welcome email",
  description: "Sends the onboarding email when a user finishes signup, with the plan they picked.",
  runtime: "js",
  origin: "dashboard",
  updated_at: ago(18),
  live: [
    {
      env_id: "env_production",
      track: "stable",
      status: "active",
      version_id: "scv_01hw3k9x7d2",
      rollout_bp: 10_000,
    },
    {
      env_id: "env_production",
      track: "canary",
      status: "active",
      version_id: "scv_01hw3m2p4q8",
      rollout_bp: 2500,
    },
  ],
};

const INDEX_TS = `import { nanoid } from "nanoid";
import { render } from "./lib/template";

// onboarding mail for every completed signup (hook id events.trigger:signup)
events.event("signup").trigger = async (ctx) => {
  const userId = ctx.user?.id;
  if (!userId) return;
  const html = render("welcome", { name: String(userId), plan: "free" });
  ctx.log.info("sending welcome mail", { user: userId, id: nanoid(), bytes: html.length });
};
`;
const TEMPLATE_TS = `export function render(name: string, vars: Record<string, string>): string {
  return \`<h1>Hi \${vars.name}</h1><p>You are on the \${vars.plan} plan.</p>\`;
}
`;
export const FILES: Record<string, string> = {
  "index.ts": INDEX_TS,
  "lib/template.ts": TEMPLATE_TS,
  "script.json": '{\n  "name": "Welcome email",\n  "runtime": "js",\n  "entry": "index.ts"\n}\n',
};

export const scriptOps: Record<string, Fixture> = {
  "scripts.get": SCRIPT,
  "git_refs.list": {
    refs: [
      { name: "refs/heads/env/production", sha: HEAD },
      { name: "refs/heads/env/staging", sha: sha("b") },
      { name: "refs/heads/main", sha: sha("c") },
      { name: "refs/heads/feature/plan-aware-welcome", sha: sha("d") },
    ],
    next: null,
  },
  "git_trees.get": {
    commit: HEAD,
    path: "scripts/welcome-email",
    entries: Object.keys(FILES).map((p) => ({
      type: "blob",
      path: `scripts/welcome-email/${p}`,
      name: p.split("/").at(-1),
      sha: `blob_${p}`,
    })),
  },
  "git_blobs.get": (i: Record<string, unknown>) => ({
    encoding: "utf-8",
    content: FILES[String(i.sha).replace(/^blob_/, "")] ?? "",
  }),
  "script_types.generate": { api_version: "2026-11", env_d_ts: "", counts: {} },
  "script_versions.list": {
    versions: [{ id: "scv_01hw3m2p4q8", number: 4, status: "ready" }],
    next: null,
  },
  "script_versions.npm_types": {
    id: "scv_01hw3m2p4q8",
    files: {
      "node_modules/nanoid/index.d.ts": "export declare function nanoid(size?: number): string;\n",
      "node_modules/nanoid/package.json": '{"name":"nanoid","types":"index.d.ts"}',
    },
    packages: [{ name: "nanoid", version: "5.1.6", typed: true }],
    truncated: false,
  },
  "flags.list": {
    flags: [
      {
        key: "welcome-v2",
        name: "Welcome v2",
        value_type: "branch",
        enabled: true,
        branch_scope: ["welcome-*"],
        variants: [
          { key: "off", value: null },
          { key: "beta", value: "feature/plan-aware-welcome" },
        ],
      },
    ],
    next: null,
  },
};

const VERSIONS = [
  [4, "scv_01hw3m2p4q8", "ready", "Use the plan from kv in the subject", sha("4"), 25],
  [3, "scv_01hw3k9x7d2", "ready", "Render the template with the user's name", sha("3"), 190],
  [2, "scv_01hw1q0r5s7", "failed", "Try the new mailer connector", sha("2"), 1500],
  [1, "scv_01hv9z8y7x6", "ready", "First version", sha("1"), 4400],
] as const;
const version = ([number, id, status, message, git, mins]: (typeof VERSIONS)[number]) => ({
  id,
  number,
  status,
  message,
  git_sha: git,
  created_at: ago(mins),
  api_version: "2026-11",
  bundle_bytes: 18_432 + number * 512,
  build_ms: 380 + number * 40,
  bundle_sha256: sha("e").slice(0, 64),
  manifest: {
    hooks: [{ id: "events.trigger:signup" }],
    capabilities: { kv: "read", connectors: ["mailer"], events: ["signup"] },
    schedules: number >= 3 ? [{ name: "digest", cron: "0 9 * * 1", tz: "Europe/Rome" }] : [],
  },
  deps: { nanoid: { version: "5.1.6" }, "date-fns": { version: "4.1.0" } },
  diagnostics: [],
});

const OLD_INDEX = INDEX_TS.replace(', plan: "free"', "").replace(", bytes: html.length", "");

const versionOps: Record<string, Fixture> = {
  ...scriptOps,
  "script_versions.list": { versions: VERSIONS.map(version), next: null },
  "script_versions.get": (i: Record<string, unknown>) => ({
    ...version(VERSIONS.find((v) => v[1] === i.id) ?? VERSIONS[0]),
    hooks: [
      { hook_id: "events.trigger:signup", durable: false, timeout_ms: 50, priority: 100 },
      { hook_id: "schedule:digest", durable: true, timeout_ms: 30_000, priority: 100 },
    ],
  }),
  "script_versions.diff": {
    from: VERSIONS[1][1],
    to: VERSIONS[0][1],
    files: [
      {
        path: "index.ts",
        status: "changed",
        patch: ` events.event("signup").trigger = async (ctx) => {\n   const userId = ctx.user?.id;\n   if (!userId) return;\n-  const html = render("welcome", { name: String(userId) });\n-  ctx.log.info("sending welcome mail", { user: userId });\n+  const html = render("welcome", { name: String(userId), plan: "free" });\n+  ctx.log.info("sending welcome mail", { user: userId, bytes: html.length });\n };`,
      },
    ],
    package_json_changed: false,
    hooks: { added: [], removed: [] },
    capabilities: { escalation: ["kv: read"], removed: [] },
    deps: [{ package: "date-fns", from: "4.0.0", to: "4.1.0" }],
  },
  "script_versions.files": (i: Record<string, unknown>) => ({
    id: i.id,
    files: { ...FILES, "index.ts": i.id === VERSIONS[0][1] ? INDEX_TS : OLD_INDEX },
    package_json: null,
  }),
};

const deployOps: Record<string, Fixture> = {
  ...scriptOps,
  "script_deployments.list": (i: Record<string, unknown>) => ({
    deployments: (
      [
        ["canary", "active", "scv_01hw3m2p4q8", 2500, "Plan-aware subject", 25],
        ["stable", "active", "scv_01hw3k9x7d2", 10_000, "Render with the user's name", 190],
        ["canary", "rolled_back", "scv_01hw1q0r5s7", 1000, "Error rate above stable", 1500],
        ["stable", "superseded", "scv_01hv9z8y7x6", 10_000, null, 4400],
      ] as const
    )
      .filter(([track]) => !i.track || track === i.track)
      .map(([track, status, version_id, rollout_bp, reason, mins], n) => ({
        id: `dpl_${track}_${n}`,
        track,
        status,
        version_id,
        rollout_bp,
        reason,
        created_by: "ada@example.com",
        approved_by: n === 1 ? "grace@example.com" : null,
        created_at: ago(mins),
      })),
    next: null,
  }),
  "scripts.canary_status": {
    deployment: { rollout_bp: 2500 },
    action: "step",
    reason: "Error rate and p99 within the policy for 10 minutes.",
    next_step_at: new Date(Date.now() + 7 * 60_000).toISOString(),
    next_rollout_bp: 5000,
    stable: { version_id: "scv_01hw3k9x7d2", n: 18_240, errors: 31, err: 0.0017, p99_us: 42_100 },
    canary: { version_id: "scv_01hw3m2p4q8", n: 6_012, errors: 9, err: 0.0015, p99_us: 51_800 },
    policy: { max_err_ratio: 1.5, max_p99_ratio: 1.3, min_n: 500, steps: [25, 50, 100] },
  },
};

const HOOKS = ["events.trigger:signup", "events.trigger:signup", "schedule:digest"];
const invocationOps: Record<string, Fixture> = {
  ...scriptOps,
  "script_invocations.list": {
    invocations: Array.from({ length: 14 }, (_, i) => {
      const status = i === 2 ? "error" : i === 6 ? "timeout" : i === 9 ? "rejected" : "ok";
      return {
        inv_id: `inv_01hw4${String(i).padStart(2, "0")}k3m`,
        ts: ago(i * 7 + 1),
        hook: HOOKS[i % 3],
        status,
        wall_us: 1200 + ((i * 7919) % 48_000),
        cpu_us: 800 + ((i * 3571) % 9000),
        ctx_ref: i % 4 === 0 ? `cap/inv_${i}.json` : null,
        error:
          status === "error"
            ? { message: "TypeError: Cannot read properties of undefined (reading 'email')" }
            : status === "timeout"
              ? { message: "exceeded the 50 ms hook deadline" }
              : status === "rejected"
                ? { message: "connectors.mailer: 429 Too Many Requests" }
                : null,
      };
    }),
    next: "cur_2",
  },
};

const LOG_LINES = [
  ["info", "sending welcome mail"],
  ["debug", "template welcome rendered in 3 ms"],
  ["warn", "connectors.mailer: retrying after 429"],
  ["error", "TypeError: Cannot read properties of undefined (reading 'email')"],
  ["info", "queued digest for 1,204 users"],
];
const invocationDetailOps: Record<string, Fixture> = {
  ...invocationOps,
  "script_logs.query": {
    logs: Array.from({ length: 12 }, (_, i) => ({
      inv_id: `inv_01hw4${String(i).padStart(2, "0")}k3m`,
      seq: i,
      ts: ago(i * 7 + 1),
      level: LOG_LINES[i % 5][0],
      message: LOG_LINES[i % 5][1],
    })),
    next: null,
  },
  "script_invocations.get": {
    invocation: {
      inv_id: "inv_01hw400k3m",
      ts: ago(1),
      hook: "events.trigger:signup",
      status: "error",
      wall_us: 17_020,
      cpu_us: 7_900,
      bridge_calls: 2,
      bridge_us: 9_100,
      version_id: "scv_01hw3k9x7d2",
      node: "ket@app-1",
      cold: true,
      ctx_ref: "cap/inv_0.json",
      error: {
        name: "TypeError",
        message: "Cannot read properties of undefined (reading 'email')",
        frame: "at handler (index.ts:4:21)",
      },
    },
    logs: [
      { seq: 1, ts: ago(1), level: "info", message: "sending welcome mail" },
      { seq: 2, ts: ago(1), level: "error", message: "user has no email" },
    ],
    spans: [
      { op: "kv.get", start_offset_us: 200, dur_us: 1_100, status: "ok" },
      { op: "connectors.mailer", start_offset_us: 1_500, dur_us: 8_000, status: "error" },
    ],
    capture: {
      ctx: {
        event: { name: "signup", user_id: "usr_42" },
        user: { id: "usr_42", props: { plan: "pro" } },
      },
      output: { status: "error", result: null },
    },
  },
};

const gitOps: Record<string, Fixture> = {
  "git_source.get": { source: null },
  "git_source.migration_status": { migration: null, plan: null },
  "git_repos.get": {
    default_branch: "main",
    envs: [{ slug: "production", branch: "env/production", head: HEAD, deployed: HEAD, ahead: 0 }],
  },
  "git_refs.list": scriptOps["git_refs.list"],
  "git_trees.get": {
    commit: HEAD,
    path: "",
    entries: [
      { name: ".ket", path: ".ket", type: "tree", mode: "40000" },
      { name: "scripts", path: "scripts", type: "tree", mode: "40000" },
      { name: "README.md", path: "README.md", type: "blob", mode: "100644" },
      { name: "ket.json", path: "ket.json", type: "blob", mode: "100644" },
      { name: "package.json", path: "package.json", type: "blob", mode: "100644" },
    ],
  },
  "git_trees.last_commits": {
    commit: HEAD,
    path: "",
    latest: HEAD,
    entries: [
      { name: ".ket", commit: sha("c") },
      { name: "scripts", commit: HEAD },
      { name: "README.md", commit: sha("c") },
      { name: "ket.json", commit: sha("c") },
      { name: "package.json", commit: HEAD },
    ],
    commits: [
      {
        sha: HEAD,
        tree: sha("f"),
        parents: [sha("c")],
        author: { name: "Ada Lovelace", email: "ada@example.com", time: ago(25) },
        committer: { name: "Ada Lovelace", email: "ada@example.com", time: ago(25) },
        message: "Deploy welcome-email v4 to production (canary 25 %)\n",
      },
      {
        sha: sha("c"),
        tree: sha("f"),
        parents: [],
        author: { name: "Grace Hopper", email: "grace@example.com", time: ago(4400) },
        committer: { name: "Grace Hopper", email: "grace@example.com", time: ago(4400) },
        message: "Initial project layout\n",
      },
    ],
    truncated: false,
  },
  "git_blobs.get": {
    encoding: "utf-8",
    size: 220,
    content:
      "# Acme app scripts\n\nHooks and jobs of the **Mobile app** project. Each script lives in `scripts/<slug>/`; a commit to `env/<env>` deploys it.\n",
  },
};

// the hooks page: the real catalog (packages/script-types/hooks.json) in the scripts.hooks_catalog shape
type CatalogFamily = {
  id: string;
  api: string;
  fires: string;
  call_site: string;
  keyed: boolean;
  request_path: boolean;
  always_durable: boolean;
  no_background: boolean;
  max_handlers: number;
  ctx_schema: string;
  sync: {
    default_timeout_ms: number;
    max_timeout_ms: number;
    fail_mode: string;
    fanout: string;
    result_schema: string | null;
    effects_allowed: string[];
  };
  background: { effects_allowed: string[] } | null;
  external: { sync: string | null; background: string | null };
};
const HOOKS_JSON = JSON.parse(
  readFileSync(join(import.meta.dirname, "../../../packages/script-types/hooks.json"), "utf8"),
) as { families: CatalogFamily[] };
export const catalog = HOOKS_JSON.families.map((f) => ({
  id: f.id,
  background_id: f.no_background ? null : `${f.id}.background`,
  external_id: f.external.sync ? f.id : f.external.background ? `${f.id}.background` : null,
  external_mode: f.external.sync ?? f.external.background,
  keyed: f.keyed,
  api: f.api,
  fires: f.fires,
  ctx_type: f.ctx_schema,
  result_type: f.sync.result_schema,
  default_timeout_ms: f.sync.default_timeout_ms,
  max_timeout_ms: f.sync.max_timeout_ms,
  request_path: f.request_path,
  effects: f.sync.effects_allowed,
  area: f.call_site,
  fail_mode: f.sync.fail_mode,
  fanout: f.sync.fanout,
  always_durable: f.always_durable,
  cacheable: f.id === "computed.compute",
  max_handlers: f.max_handlers,
  background: f.no_background
    ? null
    : f.always_durable
      ? {
          default_timeout_ms: f.sync.default_timeout_ms,
          max_timeout_ms: f.sync.max_timeout_ms,
          durable_default_timeout_ms: null,
          durable_max_timeout_ms: null,
          fail_mode: f.sync.fail_mode,
          effects: f.sync.effects_allowed,
        }
      : {
          default_timeout_ms: 5000,
          max_timeout_ms: 30_000,
          durable_default_timeout_ms: 30_000,
          durable_max_timeout_ms: 900_000,
          fail_mode: "log",
          effects: f.background?.effects_allowed ?? [],
        },
}));
const reg = (hook: string, env: string, script: string, name: string, version: number) => {
  const [base = "", key = null] = hook.split(/:(.*)/s);
  const background = base.endsWith(".background");
  return {
    hook,
    family: background ? base.slice(0, -11) : base,
    variant: background ? "background" : "sync",
    key,
    env_id: `env_${env}`,
    script,
    script_name: name,
    script_id: `scr_${script}`,
    version,
    track: "stable",
  };
};
const hooksOps: Record<string, Fixture> = {
  "scripts.hooks_catalog": {
    grammar: "<family>[.background][:<key>]",
    hooks: catalog,
    registered: [
      reg("events.trigger:signup", "production", "welcome-email", "Welcome email", 18),
      reg("events.trigger:signup", "staging", "welcome-email", "Welcome email", 19),
      reg("crash.report.background", "production", "crash-triage", "Crash triage and paging", 7),
      reg("jobs.run:nightly-churn", "production", "churn-score", "Churn score", 3),
      reg("http.route:GET /v1/plans/:id", "staging", "stripe-sync", "Stripe revenue sync", 2),
      reg(
        "webhooks.receive:legacy-tracker-import-with-a-very-long-name",
        "dev",
        "legacy-import-of-every-historical-event-from-the-old-tracker",
        "Legacy import of every historical event from the old tracker (one-off)",
        112,
      ),
    ],
  },
  "script_handlers.list": {
    version: 13,
    hooks: [
      { hook: "events.trigger:signup", handlers: [{ script: "welcome-email", priority: 100 }] },
    ],
  },
  "script_handlers.stats": { hooks: {} },
  // custom journey nodes (journeys.node(slug, def)) next to a few built-in types the tab filters out
  "journeys.node_types": {
    node_types: [
      { type: "wait", name: "Wait", fields: ["duration"], outputs: ["next"] },
      {
        type: "custom",
        custom: true,
        node: "lead_score",
        name: "Lead score",
        icon: "gauge",
        description: "Scores a lead from its company size and plan.",
        fields: ["threshold", "plan", "notify", "weights"],
        outputs: ["hot", "cold", "error"],
        input: {
          type: "object",
          properties: {
            threshold: {
              type: "integer",
              title: "Threshold",
              default: 50,
              minimum: 0,
              maximum: 100,
            },
            plan: { type: "string", title: "Plan", description: "The plan to score against." },
            notify: { type: "boolean", title: "Notify sales", default: false },
            weights: { type: "object", title: "Weights" },
            region: { enum: ["eu", "us", "apac"], title: "Region" },
          },
          required: ["plan"],
        },
        output: { type: "object", properties: { score: { type: "number" } } },
        execution: "sync",
        timeout_ms: 5000,
        max_attempts: 1,
        script: "lead-scoring",
        schema_hash: "9f2c4a1e7b3d5c60a8e1f4b2d6c9e0a3b5f7d1c2e4a6b8d0f1e3c5a7b9d2f4e6",
        conflict: false,
        used_by: [
          {
            journey_id: "jrn_01h455vb4pex5vsknk084sn02q",
            journey_key: "onboarding",
            journey_name: "Onboarding",
            version: 4,
            node: "n3",
            status: "current",
          },
          {
            journey_id: "jrn_01h455vb4pex5vsknk084sn02r",
            journey_key: "trial-ending",
            journey_name: "Trial ending",
            version: 2,
            node: "n7",
            status: "mismatch",
          },
        ],
      },
      {
        type: "custom",
        custom: true,
        node: "crm_sync",
        name: "Sync to CRM",
        icon: "refresh-cw",
        description: null,
        fields: ["pipeline"],
        outputs: ["next", "error"],
        input: { type: "object", properties: { pipeline: { type: "string" } } },
        output: null,
        execution: "durable",
        timeout_ms: 30000,
        max_attempts: 5,
        script: "crm-sync",
        schema_hash: "1c3e5a7b9d2f4e6a8c0e2b4d6f8a1c3e5b7d9f2a4c6e8b0d2f4a6c8e1b3d5f7a",
        conflict: false,
        used_by: [],
      },
      {
        type: "custom",
        custom: true,
        node: "enrich-with-a-very-long-custom-node-slug-from-the-legacy-pipeline",
        name: "Enrich the user from every legacy data provider we still pay for",
        icon: "sparkles",
        description: null,
        fields: [],
        outputs: ["found", "not_found", "rate_limited", "error"],
        input: { type: "object", properties: {} },
        output: null,
        execution: "durable",
        timeout_ms: 900000,
        max_attempts: 20,
        script: "legacy-enrichment-of-every-provider",
        schema_hash: "aa",
        conflict: true,
        used_by: [],
      },
    ],
  },
};

const route = (p: string) => `/acme/app/production${p}`;

export const SCRIPT_SHOTS: Shot[] = [
  { area: "scripts", name: "list", route: route("/scripts"), ops: listOps },
  {
    area: "scripts",
    name: "list-empty",
    route: "/acme/web/dev/scripts",
    ops: {
      "scripts.list": { scripts: [], next: null },
      "script_deployments.list": { deployments: [], next: null },
      "script_handlers.list": { hooks: [] },
    },
  },
  {
    area: "scripts",
    name: "editor",
    route: route("/scripts/welcome-email"),
    ops: scriptOps,
    waitFor: "index.ts",
  },
  {
    area: "scripts",
    name: "editor-branch",
    route: route("/scripts/welcome-email?branch=feature/plan-aware-welcome"),
    ops: scriptOps,
    waitFor: "index.ts",
  },
  {
    area: "scripts",
    name: "editor-wand",
    route: route("/scripts/welcome-email"),
    ops: scriptOps,
    waitFor: "index.ts",
    play: async (page) => {
      await page.getByRole("button", { name: "Generate ctx and mocks with AI" }).click();
      await page
        .getByRole("textbox", { name: "Instruction" })
        .fill("a returning user on the pro plan");
    },
  },
  {
    area: "scripts",
    name: "editor-wand-proposal",
    route: route("/scripts/welcome-email"),
    ops: {
      ...scriptOps,
      "scripts.generate_test_input": {
        target: "both",
        hook: "events.trigger:signup",
        ctx_type: "EventContext",
        ctx: {
          event: { name: "signup", props: { plan: "pro", source: "pricing_page" } },
          user: { id: "usr_01jdc5m2v0ewsr4r3ph1yt8q9k", props: { country: "DE" } },
          userTriggerCount: 2,
        },
        mocks: {
          kv: { welcome_sent: false },
          fetch: [{ url: "https://mail.example.com/", status: 202 }],
        },
        cost_micros: 410,
      },
    },
    waitFor: "index.ts",
    play: async (page) => {
      await page.getByRole("button", { name: "Generate ctx and mocks with AI" }).click();
      await page.getByRole("button", { name: "Generate", exact: true }).click();
      await page.getByRole("region", { name: "Proposal" }).first().waitFor();
    },
  },
  {
    area: "scripts",
    name: "versions",
    route: route("/scripts/welcome-email/versions"),
    ops: versionOps,
  },
  {
    area: "scripts",
    name: "version-diff",
    route: route(`/scripts/welcome-email/versions/${VERSIONS[0][1]}`),
    ops: versionOps,
  },
  {
    area: "scripts",
    name: "version-unified",
    route: route(`/scripts/welcome-email/versions/${VERSIONS[0][1]}?view=unified`),
    ops: versionOps,
  },
  {
    area: "scripts",
    name: "deployments",
    route: route("/scripts/welcome-email/deployments"),
    ops: deployOps,
  },
  {
    area: "scripts",
    name: "invocations",
    route: route("/scripts/welcome-email/invocations"),
    ops: invocationOps,
  },
  {
    area: "scripts",
    name: "invocations-copy-id",
    route: route("/scripts/welcome-email/invocations"),
    ops: invocationOps,
    play: async (page) => {
      await page.getByRole("button", { name: "Copy ID" }).click();
      await page.getByRole("menu").waitFor();
    },
  },
  {
    area: "scripts",
    name: "invocations-filtered",
    route: route("/scripts/welcome-email/invocations?slow=1s&status=error&replayable=1"),
    ops: invocationOps,
  },
  {
    area: "scripts",
    name: "invocations-logs",
    route: route("/scripts/welcome-email/invocations?show=logs&level=info"),
    ops: invocationDetailOps,
  },
  {
    area: "scripts",
    name: "invocations-detail",
    route: route("/scripts/welcome-email/invocations"),
    ops: invocationDetailOps,
    play: async (page) => {
      await page.getByRole("button", { name: /^(?!More).*Open invocation inv_01hw400k3m/ }).click();
      await page.getByText("user has no email").waitFor();
    },
  },
  {
    area: "scripts",
    name: "invocations-empty",
    route: route("/scripts/welcome-email/invocations"),
    ops: { ...invocationOps, "script_invocations.list": { invocations: [], next: null } },
  },
  {
    area: "scripts",
    name: "invocations-not-deployed",
    route: "/acme/app/staging/scripts/welcome-email/invocations",
    ops: { ...invocationOps, "script_invocations.list": { invocations: [], next: null } },
  },
  { area: "scripts", name: "scratchpad", route: "/acme/app/staging/scratchpad" },
  {
    area: "scripts",
    name: "scratchpad-console",
    route: "/acme/app/staging/scratchpad",
    ops: { "scripts.scratch_run": { run_id: "scr_run_1" } },
    sse: { "/scratch_runs/scr_run_1/stream": SCRATCH_STREAM },
    play: async (page) => {
      await page.getByRole("button", { name: "Run" }).click();
      const log = page.getByRole("log", { name: "Console" });
      await log.getByText("hello").waitFor();
      await log.getByRole("treeitem").first().focus();
      await page.keyboard.press("Enter");
    },
  },
  {
    area: "scripts",
    name: "scratchpad-writes",
    route: "/acme/app/staging/scratchpad",
    play: async (page) => {
      await page.getByRole("button", { name: "Writes" }).click();
      await page.getByRole("button", { name: "More" }).click();
      await page.getByRole("menu").waitFor();
    },
  },
  { area: "scripts", name: "git", route: route("/git"), ops: gitOps },
  { area: "scripts", name: "hooks-registry", route: route("/hooks"), ops: hooksOps },
  { area: "scripts", name: "hooks-list", route: route("/hooks?tab=list"), ops: hooksOps },
  {
    area: "scripts",
    name: "hooks-list-detail",
    route: route("/hooks?tab=list"),
    ops: hooksOps,
    play: async (page) => {
      // the id cell also holds its copy button: click the id text, not the button
      await page.getByRole("cell").getByText("events.trigger:signup", { exact: true }).click();
      await page.getByText("(ctx: EventContext) => Promise<void>").waitFor();
    },
  },
  { area: "scripts", name: "hooks-journey-nodes", route: route("/hooks?tab=nodes"), ops: hooksOps },
  {
    area: "scripts",
    name: "hooks-journey-node-detail",
    route: route("/hooks?tab=nodes"),
    ops: hooksOps,
    play: async (page) => {
      await page.getByRole("cell").getByText("Lead score", { exact: true }).click();
      await page.getByRole("dialog").getByText("Notify sales").waitFor();
    },
  },
];
