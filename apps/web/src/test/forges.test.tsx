// #270 the dashboard of a git forge (14 §8): where links point, what a branch map does, connecting a repository with
// its dry run and confirmation, a move's steps, the way back, the pull request of a deploy request, a commit to a
// protected or moved branch, the release source and the GitHub App wizard. Everything against the mocked API client.
import { waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanMap } from "@/components/forges/branch-map";
import { cleanRules } from "@/components/forges/release-source";
import { installUrl } from "@/components/settings/github-app";
import { ApiError, type OpInput } from "@/lib/api";
import {
  forgeCommitUrl,
  forgeFileUrl,
  type GitSource,
  type Move,
  type MovePlan,
  mapTarget,
} from "@/lib/forges";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMISSIONS = [
  "scripts:read",
  "scripts:write",
  "scripts:deploy",
  "scripts:admin",
  "integrations:read",
  "integrations:write",
  "releases:read",
  "releases:write",
  "artifacts:read",
  "artifacts:write",
  "projects:read",
  "secrets:reveal",
];
const member = (permissions = PERMISSIONS) =>
  me({
    orgs: [
      org("acme", [project("app", [env("production", "production"), env("staging")], permissions)]),
    ],
  });

const source: GitSource = {
  id: "gsr_1",
  project_id: "prj_app",
  mode: "forge",
  kind: "github",
  integration_id: "int_1",
  repository: "acme/scripts",
  web_url: "https://github.com/acme/scripts",
  path_prefix: "",
  branch_map: [{ forge: "*", local: "$1" }],
  branches: [{ forge: "main", local: "main", sha: "a".repeat(40), error: null }],
  writes: [],
  status: "ok",
  protected: "pull_request",
  checks: true,
} as unknown as GitSource;

const plan = (over: Partial<MovePlan> = {}): MovePlan => ({
  repository: "acme/scripts",
  refs: [{ ref: "main", forge: "main", sha: "a".repeat(40), status: "create" }],
  refs_total: 1,
  objects: 12,
  branch_map: [],
  aside: null,
  protection: [{ env: "production", branch: "env/production", review: true }],
  blockers: [],
  ...over,
});
const move = (over: Partial<Move> = {}): Move => ({
  id: "gmg_1",
  direction: "to_forge",
  repository: "acme/scripts",
  status: "running",
  steps: [
    { key: "check", status: "done", detail: null },
    { key: "push", status: "running", detail: null },
    { key: "switch", status: "pending", detail: null },
  ],
  refs_done: 1,
  refs_total: 4,
  error: null,
  created_by: "mem_1",
  created_at: "2026-12-20T10:00:00Z",
  finished_at: null,
  ...over,
});

type Ops = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["ops"]>;

const api = (ops: Ops = {}, permissions?: string[]) =>
  mockApi({
    requests: signedIn(member(permissions)),
    ops: {
      "git_repos.get": () => ({ default_branch: "main", envs: [], clone_path: "/acme/app.git" }),
      "git_refs.list": () => ({ refs: [], next: null }),
      "git_remotes.list": () => ({ remotes: [], next: null }),
      "git_source.get": () => ({ source: null }),
      "git_source.migration_status": () => ({ migration: null, plan: null }),
      "forge_pull_requests.list": () => ({ pull_requests: [], next: null }),
      "integrations.list": () => ({
        integrations: [
          {
            id: "int_1",
            kind: "github",
            name: "gh",
            enabled: true,
            provides: ["git_source", "release_source", "artifact_source"],
          },
        ],
        next: null,
      }),
      "forges.repos": () => ({
        repos: [{ full_name: "acme/scripts", default_branch: "main", private: true, url: "" }],
        next: null,
      }),
      "forges.branches": () => ({ branches: [], next: null }),
      ...ops,
    },
  });
const inputs = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input as Record<string, unknown>);

const GIT = "/acme/app/production/settings/git";

describe("links and maps", () => {
  it("knows each forge's pages, branch names with slashes included", () => {
    const at = (kind: string, web_url: string, path_prefix = "") =>
      ({ kind, web_url, path_prefix }) as Pick<GitSource, "kind" | "web_url" | "path_prefix">;
    const gh = at("github", "https://github.com/a/b");
    expect(forgeFileUrl(gh, "env/prod", "scripts/a b.ts")).toBe(
      "https://github.com/a/b/blob/env/prod/scripts/a%20b.ts",
    );
    expect(forgeFileUrl(gh, "main", "", true)).toBe("https://github.com/a/b/tree/main");
    expect(forgeFileUrl(at("gitlab", "https://gl/a/b", "ket"), "main", "x.ts")).toBe(
      "https://gl/a/b/-/blob/main/ket/x.ts",
    );
    expect(forgeFileUrl(at("forgejo", "https://fj/a/b"), "main", "x.ts")).toBe(
      "https://fj/a/b/src/branch/main/x.ts",
    );
    const dc = at("bitbucket_dc", "https://bb/projects/A/repos/b/browse");
    expect(forgeFileUrl(dc, "env/prod", "x.ts")).toBe(
      "https://bb/projects/A/repos/b/browse/x.ts?at=refs%2Fheads%2Fenv%2Fprod",
    );
    expect(forgeCommitUrl(dc, "abc")).toBe("https://bb/projects/A/repos/b/commits/abc");
    expect(forgeCommitUrl(at("gitlab", "https://gl/a/b"), "abc")).toBe(
      "https://gl/a/b/-/commit/abc",
    );
    expect(forgeCommitUrl({ ...gh, web_url: null } as never, "abc")).toBeNull();
  });

  it("previews a branch map as the server applies it", () => {
    const map = [
      { forge: "release/*/*", env: "$2" },
      { forge: "a.b", local: "dot" },
      { forge: "*", local: "$1" },
    ];
    expect(mapTarget(map, "release/v1/staging")).toEqual({ env: "staging" });
    expect(mapTarget(map, "a.b")).toEqual({ local: "dot" });
    expect(mapTarget(map, "axb")).toEqual({ local: "axb" });
    // a plain row never reaches an environment
    expect(mapTarget(map, "env/production")).toBeNull();
    expect(mapTarget([{ forge: "x*", local: "$1" }], "x")).toBeNull();
  });

  it("saves only whole rows", () => {
    expect(
      cleanMap([
        { forge: " " },
        { forge: "main", env: "production", auto_deploy: "canary", canary_percent: 10 },
        { forge: "dev", env: "staging", auto_deploy: "off", canary_percent: 10 },
        { forge: "topic/*" },
        { forge: "docs" },
      ]),
    ).toEqual([
      { forge: "main", env: "production", auto_deploy: "canary", canary_percent: 10 },
      { forge: "dev", env: "staging", auto_deploy: "off" },
      { forge: "topic/*", local: "$1" },
      { forge: "docs", local: "docs" },
    ]);
    expect(
      cleanRules([
        { source: "ci_artifact", type: "dsym", match: { name_glob: " *.zip", workflow: "" } },
      ]),
    ).toEqual([{ source: "ci_artifact", type: "dsym", match: { name_glob: "*.zip" } }]);
  });

  it("finds GitHub's install page, also on an Enterprise Server", () => {
    expect(installUrl({ app_slug: "ket" })).toBe("https://github.com/apps/ket/installations/new");
    expect(installUrl({ app_slug: "ket", base_url: "https://ghe.acme.dev/api/v3" })).toBe(
      "https://ghe.acme.dev/github-apps/ket/installations/new",
    );
    expect(installUrl({})).toBeNull();
  });
});

async function choose(r: ReturnType<typeof renderRoute>) {
  await r.user.click(await r.findByRole("button", { name: "Connect a repository" }));
  const dialog = await r.findByRole("dialog");
  await r.user.click(await within(dialog).findByRole("combobox", { name: "Integration" }));
  await r.user.click(await r.findByRole("option", { name: /^gh/ }));
  await r.user.click(await within(dialog).findByRole("combobox", { name: "Repository" }));
  await r.user.click(await r.findByRole("option", { name: /acme\/scripts/ }));
  return dialog;
}

describe("moving a repository", () => {
  it("checks first, asks, then moves what was checked", async () => {
    const a = api({
      "git_source.migrate_to_forge": (i: OpInput) =>
        i.dry_run ? { migration: null, plan: plan() } : { migration: move(), plan: null },
    });
    const r = renderRoute(GIT, { api: a });
    const dialog = await choose(r);
    expect(within(dialog).queryByRole("button", { name: "Move" })).toBeNull();
    await r.user.click(within(dialog).getByRole("button", { name: "Check" }));
    expect(await within(dialog).findByText(/Branches: 1 · Tags: 0 · Git objects: 12/)).toBeTruthy();
    await r.user.click(
      within(dialog).getByRole("switch", { name: "Protect env/production on the forge" }),
    );
    await r.user.click(within(dialog).getByRole("button", { name: "Move" }));
    const sure = await r.findByRole("alertdialog");
    expect(sure.textContent).toContain("Move this repository to acme/scripts?");
    expect(inputs(a, "git_source.migrate_to_forge")).toHaveLength(1);
    await r.user.click(within(sure).getByRole("button", { name: "Move" }));
    await waitFor(() => expect(inputs(a, "git_source.migrate_to_forge")).toHaveLength(2));
    expect(inputs(a, "git_source.migrate_to_forge")[1]).toEqual({
      project_id: "prj_app",
      integration: "int_1",
      repository: "acme/scripts",
      apply_protection: true,
    });
    await waitFor(() => expect(r.queryByRole("dialog")).toBeNull());
  });

  it("says what is in the way, offers the way out, and never moves unchecked", async () => {
    const blocked = plan({
      protection: [],
      blockers: [{ reason: "first_commit", message: "set force_into_empty_branches" }],
    });
    const a = api({
      "git_source.migrate_to_forge": (i: OpInput) => ({
        migration: null,
        plan: i.force_into_empty_branches
          ? plan({ aside: { from: "main", to: "before-ket" } })
          : blocked,
      }),
    });
    const r = renderRoute(GIT, { api: a });
    const dialog = await choose(r);
    await r.user.click(within(dialog).getByRole("button", { name: "Check" }));
    expect(await within(dialog).findByText(/is not empty: it holds a first commit/)).toBeTruthy();
    expect(within(dialog).queryByRole("button", { name: "Move" })).toBeNull();
    await r.user.click(within(dialog).getByRole("switch", { name: "Move the first commit aside" }));
    // the answer changed: the old check is gone
    expect(within(dialog).queryByRole("region", { name: "What moves" })).toBeNull();
    await r.user.click(within(dialog).getByRole("button", { name: "Check" }));
    expect(await within(dialog).findByText(/moves to the branch before-ket/)).toBeTruthy();
    expect(within(dialog).getByRole("button", { name: "Move" })).toBeTruthy();
  });

  it("follows a repository that holds the scripts already", async () => {
    const a = api({ "git_source.update": () => ({ source }) });
    const r = renderRoute(GIT, { api: a });
    const dialog = await choose(r);
    await r.user.click(within(dialog).getByRole("combobox", { name: "What the repository gets" }));
    await r.user.click(
      await r.findByRole("option", { name: "Nothing: it already holds the scripts" }),
    );
    await r.user.click(within(dialog).getByRole("button", { name: "Connect" }));
    await r.user.click(
      within(await r.findByRole("alertdialog")).getByRole("button", { name: "Connect" }),
    );
    await waitFor(() =>
      expect(inputs(a, "git_source.update")).toEqual([
        {
          project_id: "prj_app",
          integration: "int_1",
          repository: "acme/scripts",
          mode: "forge",
        },
      ]),
    );
  });

  it("shows the steps while it runs, and why it stopped", async () => {
    const running = renderRoute(GIT, {
      api: api({ "git_source.migration_status": () => ({ migration: move(), plan: null }) }),
    });
    const steps = await running.findByRole("list", { name: "Steps" });
    expect(
      within(steps)
        .getAllByRole("listitem")
        .map((s) => s.dataset.status),
    ).toEqual(["done", "running", "pending"]);
    expect(running.getByText("1 of 4 branches and tags")).toBeTruthy();
    expect(running.queryByRole("button", { name: "Connect a repository" })).toBeNull();
    running.unmount();

    const failed = renderRoute(GIT, {
      api: api({
        "git_source.migration_status": () => ({
          migration: move({ status: "failed", error: "acme/scripts refused the push: GH013" }),
          plan: null,
        }),
      }),
    });
    expect(await failed.findByText(/refused the push: GH013/)).toBeTruthy();
    expect(failed.getByText("The move stopped, the project works as before")).toBeTruthy();
    expect(failed.getByRole("button", { name: "Try again" })).toBeTruthy();
  });

  it("keeps what a finished move left to do, until it is dismissed", async () => {
    let done = false;
    const left = move({
      id: "gmg_left",
      status: "done",
      steps: [
        { key: "switch", status: "done", detail: null },
        { key: "protection", status: "warning", detail: "set these by hand. env/production: no" },
      ],
    });
    const a = api({
      "git_source.get": () => ({ source: done ? source : null }),
      "git_source.migration_status": () => ({ migration: done ? left : move(), plan: null }),
    });
    const r = renderRoute(GIT, { api: a });
    await r.findByText("1 of 4 branches and tags");
    done = true;
    expect(await r.findByText(/set these by hand/, {}, { timeout: 5000 })).toBeTruthy();
    // the toast, and the source it left behind
    expect(await r.findByText(/Left to do by hand: Protect branches/)).toBeTruthy();
    expect(await r.findByRole("list", { name: "Followed branches" })).toBeTruthy();
    await r.user.click(r.getByRole("button", { name: "Dismiss" }));
    expect(r.queryByText(/set these by hand/)).toBeNull();
  });

  it("forgets a failed move once the project got there another way, or on request", async () => {
    const failed = { migration: move({ status: "failed", error: "GH013" }), plan: null };
    const there = renderRoute(GIT, {
      api: api({
        "git_source.get": () => ({ source }),
        "git_source.migration_status": () => failed,
      }),
    });
    expect(await there.findByRole("list", { name: "Followed branches" })).toBeTruthy();
    expect(there.queryByText("GH013")).toBeNull();
    there.unmount();

    const r = renderRoute(GIT, { api: api({ "git_source.migration_status": () => failed }) });
    await r.user.click(await r.findByRole("button", { name: "Dismiss" }));
    expect(r.queryByText("GH013")).toBeNull();
    expect(r.getByRole("button", { name: "Connect a repository" })).toBeTruthy();
  });

  it("stops saying that deploys wait when the move is over", async () => {
    let status: Move["status"] = "running";
    const r = renderRoute("/acme/app/production/git", {
      api: api({
        "git_source.migration_status": () => ({ migration: move({ status }), plan: null }),
      }),
    });
    expect(await r.findByText(/Deploys and commits wait until this is done/)).toBeTruthy();
    status = "done";
    await waitFor(
      () => expect(r.queryByText(/Deploys and commits wait until this is done/)).toBeNull(),
      { timeout: 5000 },
    );
  });

  it("moves back, keeping a mirror", async () => {
    const a = api({
      "git_source.get": () => ({ source }),
      "git_source.migrate_to_ket": (i: OpInput) =>
        i.dry_run
          ? { migration: null, plan: plan({ objects: null, protection: [] }) }
          : { migration: move({ direction: "to_ket" }), plan: null },
    });
    const r = renderRoute(GIT, { api: a });
    await r.user.click(await r.findByRole("button", { name: "More source actions" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Move back to Ket…" }));
    const dialog = await r.findByRole("dialog");
    await r.user.click(within(dialog).getByRole("switch"));
    await r.user.type(within(dialog).getByLabelText("Secret with a token"), "GIT_TOKEN");
    await r.user.click(within(dialog).getByRole("button", { name: "Check" }));
    await r.user.click(await within(dialog).findByRole("button", { name: "Move" }));
    await r.user.click(
      within(await r.findByRole("alertdialog")).getByRole("button", { name: "Move" }),
    );
    await waitFor(() =>
      expect(inputs(a, "git_source.migrate_to_ket").at(-1)).toEqual({
        project_id: "prj_app",
        keep_as_mirror: true,
        mirror_secret: "GIT_TOKEN",
      }),
    );
  });

  it("only shows what a reader may see", async () => {
    const r = renderRoute(GIT, {
      api: api({ "git_source.get": () => ({ source }) }, ["scripts:read", "projects:read"]),
    });
    expect((await r.findAllByText("acme/scripts")).length).toBeGreaterThan(0);
    expect(r.queryByRole("button", { name: "More source actions" })).toBeNull();
    expect(r.queryByRole("button", { name: "Sync now" })).toBeNull();
  });
});

describe("pull requests", () => {
  const pull = {
    id: "fpr_1",
    number: 42,
    title: "Add the plan",
    state: "open",
    draft: false,
    url: "https://github.com/acme/scripts/pull/42",
    source_branch: "topic",
    target_branch: "production",
    approvals: [
      { user: "octo", member_id: null, state: "approved", counts: false, why: "no Ket member" },
    ],
    checks: [
      { name: "build", state: "success", text: "3 scripts built", lines: [] },
      { name: "test", state: "failure", text: "1 of 4 failed", lines: [] },
    ],
  };
  const ops: Ops = {
    "deploy_requests.get": () => ({
      id: "dpr_1",
      env_id: "env_production",
      status: "pending",
      changes: [],
      cap_diff: {},
      commit: "a".repeat(40),
      branch: "env/production",
    }),
    "forge_pull_requests.list": () => ({ pull_requests: [pull], next: null }),
  };

  it("shows which reviews count and merges after a question", async () => {
    let refuse = true;
    const a = api({
      ...ops,
      "forge_pull_requests.merge": () => {
        if (refuse) throw new ApiError(409, "conflict", "a required check has not run");
        return { pull_request: { ...pull, state: "merged" } };
      },
    });
    const r = renderRoute("/acme/app/production/deploy-requests/dpr_1", { api: a });
    expect(await r.findByText("Does not count: no Ket member")).toBeTruthy();
    expect(inputs(a, "forge_pull_requests.list")[0]).toMatchObject({ deploy_request_id: "dpr_1" });
    await r.user.click(r.getByRole("button", { name: "Merge" }));
    const sure = await r.findByRole("alertdialog");
    expect(within(sure).getByText("Checks that did not pass: Tests (1 of 4 failed).")).toBeTruthy();
    expect(within(sure).getByText("No review that counts approves it.")).toBeTruthy();
    await r.user.click(within(sure).getByRole("button", { name: "Squash" }));
    await r.user.click(within(sure).getByRole("button", { name: "Merge" }));
    // what the forge says stays in the question
    expect(await within(sure).findByText(/a required check has not run/)).toBeTruthy();
    refuse = false;
    await r.user.click(within(sure).getByRole("button", { name: "Merge" }));
    await waitFor(() => expect(r.queryByRole("alertdialog")).toBeNull());
    expect(inputs(a, "forge_pull_requests.merge").at(-1)).toEqual({
      project_id: "prj_app",
      id: "fpr_1",
      method: "squash",
    });
  });
});

describe("releases and debug files", () => {
  it("imports releases from a repository", async () => {
    const a = api({
      "release_sources.get": () => ({ source: null }),
      "artifact_sources.get": () => ({ source: null }),
      "release_sources.update": () => ({ source: null }),
    });
    const r = renderRoute("/acme/app/production/settings/crashes/releases", { api: a });
    await r.user.click((await r.findAllByRole("button", { name: "Import from a repository" }))[0]);
    const dialog = await r.findByRole("dialog");
    await r.user.click(await within(dialog).findByRole("combobox", { name: "Integration" }));
    await r.user.click(await r.findByRole("option", { name: /^gh/ }));
    await r.user.click(await within(dialog).findByRole("combobox", { name: "Repository" }));
    await r.user.click(await r.findByRole("option", { name: /acme\/scripts/ }));
    await r.user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(inputs(a, "release_sources.update")).toHaveLength(1));
    expect(inputs(a, "release_sources.update")[0]).toMatchObject({
      project_id: "prj_app",
      integration: "int_1",
      repository: "acme/scripts",
      config: { from: "releases" },
    });
  });
});

describe("the GitHub App", () => {
  const install = (over: Record<string, unknown>) => ({
    id: "int_9",
    org_id: "org_acme",
    project_id: "prj_app",
    scope: "project",
    kind: "github",
    name: "github",
    enabled: true,
    provides: ["git_source"],
    config: { auth: "app" },
    credential_keys: [],
    status: "unknown",
    ...over,
  });
  const PAGE = "/acme/app/production/settings/integrations/int_9";
  const kinds = {
    kinds: [
      {
        kind: "github",
        title: "GitHub",
        category: "forges",
        capabilities: ["git_source"],
        scopes: ["org", "project", "env"],
      },
    ],
  };
  afterEach(() => {
    vi.restoreAllMocks();
    window.history.replaceState(null, "", "/");
  });

  it("makes the install and posts the manifest to GitHub", async () => {
    const submit = vi.spyOn(HTMLFormElement.prototype, "submit").mockImplementation(() => {});
    const a = api({
      "integrations.kinds": () => kinds,
      "integrations.create": () => install({}),
      "integrations.github_app_manifest": () => ({
        url: "https://github.com/organizations/acme/settings/apps/new?state=s",
        manifest: { name: "Ket" },
        state: "s",
      }),
    });
    const r = renderRoute("/acme/app/production/settings/integrations", { api: a });
    await r.user.click((await r.findAllByRole("button", { name: "Add integration" }))[0]);
    const dialog = await r.findByRole("dialog");
    await r.user.click(await within(dialog).findByRole("button", { name: /^GitHub/ }));
    await r.user.type(await within(dialog).findByLabelText("GitHub organization"), "acme");
    await r.user.click(within(dialog).getByRole("button", { name: "Continue on GitHub" }));
    await waitFor(() => expect(submit).toHaveBeenCalledTimes(1));
    const form = submit.mock.contexts[0] as HTMLFormElement;
    expect(form.action).toBe("https://github.com/organizations/acme/settings/apps/new?state=s");
    expect(JSON.parse((form.elements.namedItem("manifest") as HTMLInputElement).value)).toEqual({
      name: "Ket",
    });
    expect(inputs(a, "integrations.create")[0]).toMatchObject({
      kind: "github",
      config: { auth: "app" },
    });
    expect(inputs(a, "integrations.github_app_manifest")[0]).toMatchObject({
      id: "int_9",
      owner: "acme",
      redirect_url: `${window.location.origin}${PAGE}`,
    });
    form.remove();
  });

  it("finishes with GitHub's code once, then waits for the installation", async () => {
    window.history.replaceState(null, "", `${PAGE}?code=c1&state=s1`);
    let done = false;
    let there = false;
    const a = api({
      "integrations.kinds": () => kinds,
      "integration_runs.list": () => ({ runs: [], next: null }),
      "integrations.get": () =>
        done
          ? install({
              config: { app_id: 7, app_slug: "ket-acme" },
              credential_keys: ["private_key"],
            })
          : install({}),
      "integrations.github_app_complete": () => {
        done = true;
        return { install_url: "https://github.com/apps/ket-acme/installations/new" };
      },
      "forges.repos": () => {
        if (!there) throw new ApiError(409, "conflict", "not installed");
        return { repos: [{ full_name: "acme/scripts" }], next: null };
      },
      "integrations.check_now": () => ({ queued: true }),
    });
    const r = renderRoute(PAGE, { api: a });
    const link = await r.findByRole("link", { name: "Choose repositories on GitHub" });
    expect(link.getAttribute("href")).toBe("https://github.com/apps/ket-acme/installations/new");
    expect(inputs(a, "integrations.github_app_complete")).toEqual([
      { org_id: "org_acme", project_id: "prj_app", code: "c1", state: "s1" },
    ]);
    there = true;
    expect(await r.findByText("Installed", {}, { timeout: 8000 })).toBeTruthy();
    expect(inputs(a, "integrations.check_now")).toHaveLength(1);
  }, 15_000);
});
