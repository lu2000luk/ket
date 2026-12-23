// Screenshot fixtures of a project whose scripts, releases and debug files live on a git forge (14 §8, #270): the
// source on /settings/git and the move there and back, the repository page, the commit and pull request dialogs, a
// deploy request's pull request, Releases & symbols, a release and an issue with their commits, the GitHub App.
import { mockError } from "@ket/api/mock";
import type { Page } from "@playwright/test";
import { crashOps } from "./shots.crash";
import { gitRepoOps } from "./shots.git";
import { install, KINDS } from "./shots.integrations";
import type { Fixture, Shot } from "./shots.manifest";
import { scriptOps } from "./shots.scripts";

const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const sha = (c: string) => c.repeat(40);
const WIDTHS = [1280, 768];

const GITHUB = install({
  id: "int_01github",
  project_id: "prj_app",
  scope: "project",
  kind: "github",
  name: "github",
  provides: ["git_source", "release_source", "artifact_source"],
  config: { auth: "app", app_id: 1_204_551, app_slug: "ket-acme" },
  credential_keys: ["private_key", "webhook_secret"],
});
const GITLAB = install({
  id: "int_02gitlab",
  kind: "gitlab",
  name: "gitlab-self-hosted",
  provides: ["git_source", "release_source", "artifact_source"],
  config: { base_url: "https://gitlab.acme.dev/api/v4" },
  credential_keys: ["token"],
});

const forgeKind = (
  kind: string,
  title: string,
  description: string,
  properties: Record<string, unknown>,
) => ({
  kind,
  title,
  description,
  category: "forges",
  capabilities: ["git_source", "release_source", "artifact_source"],
  config_schema: { type: "object", properties },
  inbound: { scheme: kind },
  testable: true,
  syncs: false,
  queries: false,
  docs: "docs/guides/forges.md",
});
const secret = (title: string) => ({ type: "string", title, writeOnly: true });
const FORGE_KINDS = [
  forgeKind(
    "github",
    "GitHub",
    "Releases, deploy markers and debug files from GitHub repositories (GitHub App or token).",
    {
      base_url: {
        type: "string",
        format: "uri",
        title: "API URL",
        description: "GitHub Enterprise Server: https://<host>/api/v3",
      },
      auth: { type: "string", enum: ["app", "token"], default: "app", title: "Auth" },
      app_id: { type: "string", title: "App ID" },
      private_key: secret("App private key (PEM)"),
      token: secret("Personal access token"),
    },
  ),
  forgeKind("gitlab", "GitLab", "Releases, deploy markers and debug files from GitLab projects.", {
    base_url: { type: "string", format: "uri", title: "API URL" },
    token: secret("Access token"),
  }),
];

export const SOURCE = {
  id: "gsr_1",
  project_id: "prj_app",
  mode: "forge",
  kind: "github",
  integration_id: "int_01github",
  repository: "acme/app-scripts",
  web_url: "https://github.com/acme/app-scripts",
  clone_url: "https://github.com/acme/app-scripts.git",
  default_branch: "main",
  path_prefix: "",
  branch_map: [
    { forge: "production", env: "production", auto_deploy: "canary", canary_percent: 25 },
    { forge: "env/*", env: "$1" },
    { forge: "*", local: "$1" },
  ],
  write_via: "auto",
  protected: "pull_request",
  branch_prefix: "ket/",
  deploy_approval: "forge_or_ket",
  match_email: "verified",
  checks: true,
  delete_branches: true,
  poll_seconds: 60,
  pr_poll_seconds: 300,
  write_timeout_s: 60,
  fetch_timeout_s: 600,
  max_fetch_mib: 400,
  test_timeout_s: 120,
  alert_after: 3,
  write_log_days: 90,
  status: "ok",
  failures: 0,
  last_error: null,
  pulls_error: null,
  checks_error: null,
  last_trigger: "webhook",
  last_sync_at: ago(2),
  last_pulls_at: ago(4),
  branches: [
    ["main", "main", "b", null],
    ["production", "env/production", "a", null],
    ["env/staging", "env/staging", "b", null],
    [
      "feature/plan-aware-welcome",
      "feature/plan-aware-welcome",
      "c",
      'welcome-email does not build: Could not resolve "./lib/template" (index.ts:1). Fix it on the forge or in Ket.',
    ],
  ].map(([forge, local, c, error]) => ({
    forge,
    local,
    sha: sha(c ?? "a"),
    commit: sha(c ?? "a"),
    error,
    synced_at: ago(2),
  })),
  writes: [
    {
      id: "gfw_1",
      branch: "production",
      message: "Roll back nightly-digest to v6",
      status: "waiting",
      error: null,
      inserted_at: ago(1),
    },
  ],
  created_by: "mem_1",
  created_at: ago(60 * 24 * 20),
  updated_at: ago(60 * 24 * 2),
};

const step = (key: string, status: string, detail: string | null = null) => ({
  key,
  status,
  detail,
});
const RUNNING = {
  id: "gmg_1",
  direction: "to_forge",
  repository: "acme/app-scripts",
  status: "running",
  steps: [
    step("check", "done"),
    step("push", "running"),
    step("default_branch", "pending"),
    step("webhook", "pending"),
    step("switch", "pending"),
    step("protection", "pending"),
  ],
  refs_done: 50,
  refs_total: 86,
  error: null,
  created_by: "mem_1",
  created_at: ago(1),
  finished_at: null,
};
const FAILED = {
  ...RUNNING,
  status: "failed",
  steps: [step("check", "done"), step("push", "failed"), ...RUNNING.steps.slice(2)],
  error:
    "acme/app-scripts refused the push: GH013: Repository rule violations found for refs/heads/main. Let the App bypass the rule on GitHub, then start again: only what is missing is sent.",
  finished_at: ago(0),
};

const DONE = {
  ...RUNNING,
  status: "done",
  steps: [
    ...["check", "push", "default_branch", "webhook", "switch"].map((k) => step(k, "done")),
    step(
      "protection",
      "warning",
      "Set these by hand. production: it had a rule already, which was kept. Check on the forge that it forbids force pushes and deletion, and asks for an approved pull request",
    ),
  ],
  refs_done: 86,
  finished_at: ago(0),
};

const ref = (name: string, c: string, status = "create", forge: string | null = name) => ({
  ref: name,
  forge,
  sha: sha(c),
  status,
});
const PLAN = {
  repository: "acme/app-scripts",
  refs: [
    ref("main", "b"),
    ref("env/production", "a", "create", "production"),
    ref("env/staging", "b"),
    ref("feature/plan-aware-welcome", "c"),
    ref("release/2026-11", "c"),
    ref("refs/tags/v1.1.0", "e"),
    ref("refs/tags/v1.2.0", "c"),
  ],
  refs_total: 7,
  objects: 1412,
  branch_map: SOURCE.branch_map,
  aside: null,
  protection: [
    { env: "production", branch: "production", review: true },
    { env: "staging", branch: "env/staging", review: false },
  ],
  blockers: [] as { reason: string; message: string }[],
};
const BLOCKED = {
  ...PLAN,
  protection: [],
  blockers: [
    {
      reason: "pending_deploy_requests",
      message:
        "2 deploy requests wait for a decision. Approve or reject them first (deploy_requests.list).",
    },
    {
      reason: "first_commit",
      message:
        "acme/app-scripts holds commits Ket does not have (main). It is a single first commit: set force_into_empty_branches to move it to a branch of its own.",
    },
  ],
};

const pull = (over: Record<string, unknown> = {}) => ({
  id: "fpr_1",
  project_id: "prj_app",
  integration_id: "int_01github",
  repository: "acme/app-scripts",
  number: 42,
  title: "Send the welcome email with the plan the user picked",
  author: "ket-acme[bot]",
  state: "open",
  draft: false,
  fork: false,
  opened_by_ket: true,
  source_branch: "ket/grace/3b18e512db",
  target_branch: "production",
  head_sha: sha("c"),
  merge_sha: null,
  merged_by: null,
  url: "https://github.com/acme/app-scripts/pull/42",
  deploy_request_id: "dpr_1",
  reason: null,
  error: null,
  approvals: [
    { user: "ada-l", member_id: "mem_1", state: "approved", at: ago(12), counts: true, why: null },
    {
      user: "octo-contractor",
      member_id: null,
      state: "approved",
      at: ago(30),
      counts: false,
      why: "no Ket member has this account: link it on the member's account page",
    },
  ],
  checks: [
    { name: "build", state: "success", text: "3 scripts built", lines: [] },
    {
      name: "test",
      state: "failure",
      text: "1 of 4 failed",
      lines: ["welcome-email: sends the plan name", '  expected "Pro", got undefined'],
    },
  ],
  created_by: "mem_2",
  created_at: ago(42),
  updated_at: ago(12),
  synced_at: ago(3),
  ...over,
});

const repos = [
  ["acme/app-scripts", true],
  ["acme/web", true],
  ["acme/mobile-app-with-a-rather-long-repository-name", true],
  ["acme/handbook", false],
].map(([full_name, priv]) => ({
  full_name,
  private: priv,
  default_branch: "main",
  url: `https://github.com/${full_name}`,
}));
const base: Record<string, Fixture> = {
  ...gitRepoOps,
  "forge_pull_requests.list": { pull_requests: [], next: null },
  "git_remotes.list": { remotes: [], next: null },
  "integrations.list": { integrations: [GITHUB, GITLAB], next: null },
  "integrations.kinds": { kinds: [...FORGE_KINDS, ...KINDS] },
  "forges.repos": { repos, next: null },
  "forges.branches": {
    branches: [
      { name: "main", protected: true, sha: sha("b") },
      { name: "production", protected: true, sha: sha("a") },
    ],
    next: null,
  },
};
const forge: Record<string, Fixture> = {
  ...base,
  "git_source.get": { source: SOURCE },
  "forge_pull_requests.list": {
    pull_requests: [
      pull(),
      pull({ id: "fpr_2", number: 41, title: "Pin nanoid", target_branch: "main" }),
    ],
    next: null,
  },
};
const planned =
  (plan: unknown): Fixture =>
  (i: Record<string, unknown>) =>
    i.dry_run ? { migration: null, plan } : { migration: RUNNING, plan: null };

const shot = (
  name: string,
  route: string,
  ops: Record<string, Fixture>,
  rest: Partial<Shot> = {},
): Shot => ({ area: "forges", name, route, ops, widths: WIDTHS, ...rest });
const p = (path: string) => `/acme/app/production${path}`;
const FILE = "path=scripts%2Fwelcome-email%2Findex.ts";

const connect =
  (label = "Check") =>
  async (page: Page) => {
    await page.getByRole("button", { name: "Connect a repository" }).click();
    const dialog = page.getByRole("dialog");
    await dialog.getByRole("combobox", { name: "Integration" }).click();
    await page.getByRole("option", { name: /^github/ }).click();
    await dialog.getByRole("combobox", { name: "Repository", exact: true }).click();
    await page.getByRole("option", { name: /app-scripts/ }).click();
    await dialog.getByRole("button", { name: label, exact: true }).click();
    await dialog.getByRole("list", { name: "Branches and tags" }).waitFor();
  };

const stale: Fixture = () => {
  throw mockError("conflict", "env/production moved", {
    details: {
      reason: "stale_base",
      head: sha("c"),
      conflicts: ["scripts/welcome-email/index.ts"],
    },
  });
};

const CHANGES = [
  {
    script: "scr_1",
    slug: "welcome-email",
    op: "deploy",
    track: "stable",
    base: "scv_41",
    version: "scv_42",
  },
];

const release = (
  type: string,
  config: Record<string, unknown>,
  stats: Record<string, unknown>,
) => ({
  source: {
    id: `fsr_${type}`,
    project_id: "prj_app",
    type,
    integration_id: "int_01github",
    repository: "acme/web",
    enabled: true,
    status: "ok",
    last_error: null,
    last_sync_at: ago(4),
    next_sync_at: ago(-1),
    config,
    stats,
    inserted_at: ago(60 * 24 * 9),
    updated_at: ago(4),
  },
});
const sources: Record<string, Fixture> = {
  ...base,
  "release_sources.get": release(
    "release",
    {
      from: "releases",
      version_template: "web@{tag_without_v}",
      environment_map: { production: "production" },
      path_map: { "webpack://./src/": "src/" },
    },
    { imported: 3, updated: 1, skipped: 12 },
  ),
  "artifact_sources.get": release(
    "artifact",
    {
      rules: [
        { source: "release_asset", match: { name_glob: "*.dSYM.zip" }, type: "dsym", unzip: true },
        {
          source: "ci_artifact",
          match: { name_glob: "sourcemaps", workflow: "build.yml", branch: "main" },
          type: "bundle",
        },
      ],
    },
    { queued: 2, skipped: 5 },
  ),
  "forges.preview_rules": {
    files: [
      ["Acme.app.dSYM.zip", "ios@4.2.0", 214_000_000, "fetch", "dsym", 0],
      ["sourcemaps", "web@1.4.3", 18_400_000, "fetch", "bundle", 1],
      ["sourcemaps", "web@1.4.2", 18_100_000, "expired", "bundle", 1],
    ].map(([name, rel, size, status, type, rule], i) => ({
      key: `k${i}`,
      name,
      release: rel,
      size,
      status,
      type,
      rule,
      source: rule ? "ci_artifact" : "release_asset",
      dist: null,
      unzip: rule === 0,
    })),
  },
};

const COMMITS = [
  ["6", "Fix the total of a cart whose last line was removed", "Ada Lovelace", 180, 2],
  ["7", "Checkout: read items from the server's answer", "Grace Hopper", 460, 1],
  ["8", "Bump react to 19.2.1", "renovate[bot]", 900, 2],
  [
    "9",
    "Translate the payment errors (it, de, fr) and give each of them a way out",
    "Lin",
    1500,
    9,
  ],
].map(([c, message, author_name, at, n]) => ({
  sha: sha(String(c)),
  parent_sha: null,
  message,
  author_name,
  author_email: "dev@example.com",
  authored_at: ago(Number(at)),
  files: ["src/checkout/CheckoutPage.tsx", "src/cart/CartView.tsx"].slice(0, Number(n)),
  url: `https://github.com/acme/web/commit/${sha(String(c))}`,
}));
const NOTES = `## Fixes

- The cart total no longer counts removed lines (#481)
- Payment errors say what to do next

**Full changelog**: [v1.4.2...v1.4.3](https://github.com/acme/web/compare/v1.4.2...v1.4.3)
`;
const crash: Record<string, Fixture> = {
  ...crashOps,
  "releases.list": (i: Record<string, unknown>) => {
    const list = crashOps["releases.list"] as (i: unknown) => { releases: { version: string }[] };
    const r = list(i);
    return {
      ...r,
      releases: r.releases.map((x) =>
        x.version === "web@1.4.3"
          ? {
              ...x,
              source: "forge",
              external_url: "https://github.com/acme/web/releases/tag/v1.4.3",
              notes: NOTES,
              prerelease: false,
              commit_sha: sha("6"),
            }
          : x,
      ),
    };
  },
  "releases.commits": { commits: COMMITS, next: "4", truncated: false },
  "issues.get": (i: unknown) => {
    const get = crashOps["issues.get"];
    const issue = typeof get === "function" ? (get as (i: unknown) => object)(i) : (get as object);
    return {
      ...issue,
      suspect_commits: { release: "web@1.4.3", commits: COMMITS.slice(0, 2) },
    };
  },
};

const app = (over: Record<string, unknown>): Record<string, Fixture> => {
  const i = { ...GITHUB, ...over };
  return {
    ...base,
    "integrations.list": { integrations: [i], next: null },
    "integrations.get": i,
    "integration_runs.list": { runs: [], next: null },
    "integrations.check_now": { queued: true },
  };
};

export const FORGE_SHOTS: Shot[] = [
  shot("source-ket", p("/settings/git"), base, { waitFor: "Scripts live in Ket" }),
  shot("source-forge", p("/settings/git"), forge, { waitFor: "acme/app-scripts" }),
  shot("source-settings", p("/settings/git"), forge, {
    waitFor: "acme/app-scripts",
    play: async (page) => {
      await page.getByRole("main").getByRole("button", { name: "Settings", exact: true }).click();
      await page.getByRole("dialog").waitFor();
    },
  }),
  shot(
    "connect-plan",
    p("/settings/git"),
    { ...base, "git_source.migrate_to_forge": planned(PLAN) },
    { waitFor: "Scripts live in Ket", play: connect() },
  ),
  shot(
    "connect-blocked",
    p("/settings/git"),
    { ...base, "git_source.migrate_to_forge": planned(BLOCKED) },
    { waitFor: "Scripts live in Ket", play: connect() },
  ),
  shot(
    "moving",
    p("/settings/git"),
    { ...base, "git_source.migration_status": { migration: RUNNING, plan: null } },
    { waitFor: "Push the history" },
  ),
  shot(
    "move-failed",
    p("/settings/git"),
    { ...base, "git_source.migration_status": { migration: FAILED, plan: null } },
    { waitFor: "Push the history" },
  ),
  shot(
    "move-left",
    p("/settings/git"),
    { ...forge, "git_source.migration_status": { migration: DONE, plan: null } },
    { waitFor: "Protect branches" },
  ),
  shot(
    "move-back",
    p("/settings/git"),
    {
      ...forge,
      "git_source.migrate_to_ket": planned({
        ...PLAN,
        objects: null,
        protection: [],
        refs: PLAN.refs.slice(0, 4).map((r, i) => ({ ...r, status: i ? "same" : "update" })),
        refs_total: 4,
      }),
    },
    {
      waitFor: "acme/app-scripts",
      play: async (page) => {
        await page.getByRole("button", { name: "More source actions" }).click();
        await page.getByRole("menuitem", { name: "Move back to Ket…" }).click();
        const dialog = page.getByRole("dialog");
        await dialog.getByRole("switch").click();
        await dialog.getByRole("button", { name: "Check", exact: true }).click();
        await dialog.getByRole("list", { name: "Branches and tags" }).waitFor();
      },
    },
  ),
  shot("repo", p("/git"), forge, { waitFor: "README.md" }),
  shot("repo-pulls", p("/git"), forge, {
    waitFor: "README.md",
    play: async (page) => {
      await page.getByRole("button", { name: "2 open pull requests" }).click();
      await page.getByRole("menu").waitFor();
    },
  }),
  shot("repo-file", p(`/git?${FILE}&view=blob`), forge, { waitFor: "Raw" }),
  shot("commit-protected", p(`/git?ref=main&${FILE}&view=edit`), forge, {
    waitFor: "Commit changes",
    play: async (page) => {
      await page.locator(".monaco-editor").first().click();
      await page.keyboard.type("// ");
      await page.getByRole("button", { name: "Commit changes" }).first().click();
      const dialog = page.getByRole("dialog");
      await dialog.getByRole("radio").first().click();
      await dialog.getByText("Open pull request").waitFor();
    },
  }),
  shot(
    "script-stale",
    p("/scripts/scr_1"),
    { ...scriptOps, ...forge, ...scriptOps, "git_commits.create": stale },
    {
      waitFor: "Welcome email",
      play: async (page) => {
        await page.locator(".monaco-editor").first().click();
        await page.keyboard.type("// ");
        await page.keyboard.press("Control+s");
        await page.getByRole("dialog").waitFor();
      },
    },
  ),
  shot(
    "deploy-request",
    p("/deploy-requests/dpr_1"),
    {
      ...forge,
      "members.list": crashOps["members.list"],
      "forge_pull_requests.list": { pull_requests: [pull()], next: null },
      "deploy_requests.get": {
        id: "dpr_1",
        env_id: "env_production",
        status: "pending",
        source: "forge_pr",
        branch: "env/production",
        commit: sha("c"),
        created_by: "mem_2",
        changes: CHANGES,
        cap_diff: {},
        message: "Send the welcome email with the plan the user picked",
        reason: null,
        created_at: ago(42),
      },
    },
    { waitFor: "Reviews" },
  ),
  shot(
    "deploy-request-merge",
    p("/deploy-requests/dpr_1"),
    {
      ...forge,
      "members.list": crashOps["members.list"],
      "forge_pull_requests.list": { pull_requests: [pull()], next: null },
      "deploy_requests.get": {
        id: "dpr_1",
        env_id: "env_production",
        status: "pending",
        source: "forge_pr",
        branch: "env/production",
        commit: sha("c"),
        created_by: "mem_2",
        changes: CHANGES,
        cap_diff: {},
        message: "Send the welcome email with the plan the user picked",
        created_at: ago(42),
      },
    },
    {
      waitFor: "Reviews",
      play: async (page) => {
        await page.getByRole("button", { name: "Merge", exact: true }).click();
        await page.getByRole("alertdialog").waitFor();
      },
    },
  ),
  shot(
    "releases-none",
    p("/settings/crashes/releases"),
    { ...base, "release_sources.get": { source: null }, "artifact_sources.get": { source: null } },
    { waitFor: "Debug files" },
  ),
  shot("releases", p("/settings/crashes/releases"), sources, { waitFor: "Debug files" }),
  shot("releases-edit", p("/settings/crashes/releases"), sources, {
    waitFor: "Debug files",
    play: async (page) => {
      await page.getByRole("button", { name: "Edit" }).first().click();
      await page.getByRole("dialog").waitFor();
    },
  }),
  shot("releases-rules", p("/settings/crashes/releases"), sources, {
    waitFor: "Debug files",
    play: async (page) => {
      await page.getByRole("button", { name: "Edit" }).nth(1).click();
      await page.getByRole("button", { name: "Preview" }).click();
      await page.getByRole("table", { name: "Files the rules would fetch" }).waitFor();
    },
  }),
  shot("release", p("/releases/web%401.4.3"), crash, { waitFor: "Full changelog" }),
  shot("release-list", p("/releases"), crash),
  shot("issue-suspects", p("/issues/iss_1"), crash, { waitFor: "Suspect commits" }),
  shot("github-new", p("/settings/integrations"), base, {
    play: async (page) => {
      await page.getByRole("button", { name: "Add integration" }).first().click();
      const dialog = page.getByRole("dialog");
      await dialog.getByRole("button", { name: /^GitHub/ }).click();
      await dialog.getByRole("button", { name: "Continue on GitHub" }).waitFor();
    },
  }),
  shot(
    "github-create",
    p("/settings/integrations/int_01github"),
    app({ config: { auth: "app" }, credential_keys: [], status: "unknown", last_check_at: null }),
    { waitFor: "Create a GitHub App" },
  ),
  shot(
    "github-install",
    p("/settings/integrations/int_01github"),
    {
      ...app({ status: "unknown", last_check_at: null }),
      "forges.repos": () => {
        throw mockError("conflict", "the App is not installed on a repository");
      },
    },
    { waitFor: "Install it on your repositories" },
  ),
  shot(
    "github-test",
    p("/settings/integrations/int_01github"),
    {
      ...app({}),
      "integrations.test": {
        ok: true,
        latency_ms: 214,
        error: null,
        run_id: "isr_1",
        details: {
          auth: "app",
          can: ["read_tags", "read_releases", "read_ci_artifacts", "push", "open_pull_requests"],
          cannot: ["post_statuses"],
          sample: ["acme/app-scripts", "acme/web"],
        },
      },
    },
    {
      play: async (page) => {
        await page.getByRole("button", { name: "Test connection" }).first().click();
        await page.getByText("Push commits").waitFor();
      },
    },
  ),
];
