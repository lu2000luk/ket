// #101 automation pages against the mocked API client: script list, editor (git files, save, branch picker, test
// runner, deploy), invocations with replay, deploy requests, configs, secrets, jobs. Monaco is replaced by a
// textarea (the real editor needs a browser; its loading is covered by the e2e harness, not run here).
import { waitFor, within } from "@testing-library/react";
import type { ChangeEvent } from "react";
import { describe, expect, it, vi } from "vitest";
import { ketTheme } from "@/components/editor/theme";
import type { CodeEditorProps, DiffEditorProps } from "@/components/scripts/editor-loader";
import { ApiError, type OpInput } from "@/lib/api";
import { hookPath, parseHookId } from "@/lib/scripts";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/scripts/code-editor", () => ({
  default: (p: CodeEditorProps) => (
    <textarea
      aria-label={p.label}
      value={p.value}
      readOnly={p.readOnly}
      onChange={(e: ChangeEvent<HTMLTextAreaElement>) => p.onChange?.(e.target.value)}
    />
  ),
  DiffEditor: (p: DiffEditorProps) => (
    <section aria-label={p.label}>
      <pre data-side="original">{p.original}</pre>
      <pre data-side="modified">{p.modified}</pre>
    </section>
  ),
}));

const PERMS = [
  "scripts:read",
  "scripts:write",
  "scripts:deploy",
  "config:read",
  "config:write",
  "secrets:read",
  "secrets:write",
  "secrets:reveal",
  "connectors:read",
  "connectors:write",
  "jobs:read",
  "flags:read",
];
const ME = me({
  orgs: [
    org("acme", [
      project("app", [env("production", "production"), env("staging", "staging")], PERMS),
    ]),
  ],
});

const SCRIPT = {
  id: "scr_1",
  slug: "hello",
  name: "Hello",
  runtime: "js",
  origin: "dashboard",
  live: [{ env_id: "env_production", track: "stable", status: "active", version_id: "scv_1" }],
};
const HEAD = "a".repeat(40);
const SHA = "0123456789abcdef".repeat(4);

type Ops = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["ops"]>;

function api(ops: Ops = {}) {
  return mockApi({
    requests: signedIn(ME),
    ops: {
      "scripts.get": () => SCRIPT,
      "git_refs.list": () => ({
        refs: [
          { name: "refs/heads/env/production", sha: HEAD },
          { name: "refs/heads/main", sha: "b".repeat(40) },
        ],
        next: null,
      }),
      "git_trees.get": (i: OpInput) => {
        if (i.ref !== "env/production") throw notFound();
        return {
          commit: HEAD,
          path: "scripts/hello",
          entries: [
            { type: "blob", path: "scripts/hello/index.ts", sha: "s1", name: "index.ts" },
            { type: "blob", path: "scripts/hello/script.json", sha: "s2", name: "script.json" },
          ],
        };
      },
      "git_blobs.get": (i: OpInput) => ({
        encoding: "utf-8",
        content: i.sha === "s1" ? "hooks.on('x', () => 1);\n" : '{"name":"Hello"}\n',
      }),
      "script_types.generate": () => ({ api_version: "2026-11", env_d_ts: "", counts: {} }),
      "script_versions.create": () => ({
        id: "scv_2",
        number: 2,
        status: "ready",
        bundle_sha256: SHA,
      }),
      ...ops,
    },
  });
}

const notFound = () => new ApiError(404, "not_found", "no such path");

describe("/scripts list", () => {
  it("lists scripts with the live deployment and creates one", async () => {
    let created: OpInput | null = null;
    const a = api({
      "scripts.list": () => ({ scripts: [SCRIPT], next: null }),
      "script_deployments.list": (i) => ({
        deployments:
          i.track === "canary"
            ? []
            : [{ script_id: "scr_1", status: "active", version_id: "scv_1", track: "stable" }],
        next: null,
      }),
      "script_handlers.list": () => ({
        version: 3,
        hooks: [{ hook: "crash.report", handlers: [{ script: "hello" }] }],
      }),
      "script_settings.get": () => ({ env_id: "env_production", capture_ok_rate: 0 }),
      "script_egress.get": () => ({
        allow_hosts: [],
        deny_hosts: [],
        block_private_network: false,
      }),
      "scripts.create": (i) => {
        created = i;
        return { ...SCRIPT, id: "scr_2", slug: "new-one", name: "New one" };
      },
    });
    const { findByRole, getByRole, getByLabelText, user, router } = renderRoute(
      "/acme/app/production/scripts",
      { api: a },
    );
    const table = await findByRole("table", { name: "Scripts" });
    expect(await within(table).findByText("scv_1")).toBeTruthy();
    expect(await findByRole("link", { name: "Hello" })).toBeTruthy();
    await user.click(getByRole("button", { name: "New script" }));
    await user.type(getByLabelText("Name"), "New one");
    await user.click(getByRole("button", { name: "Create script" }));
    await waitFor(() =>
      expect(created).toMatchObject({ project_id: "prj_app", name: "New one", slug: "new-one" }),
    );
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/production/scripts/new-one"),
    );
  });
});

describe("script editor", () => {
  it("loads the files of the env branch and saves a commit with the changed file", async () => {
    let commit: OpInput | null = null;
    const a = api({
      "git_commits.create": (i) => {
        commit = i;
        return {
          branch: "env/production",
          commit: { sha: "c".repeat(40) },
          messages: ["deployed hello"],
        };
      },
    });
    const { findByLabelText, getByRole, findByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: a },
    );
    const code = await findByLabelText("Editor: index.ts");
    expect((code as HTMLTextAreaElement).value).toContain("hooks.on");
    expect(await findByRole("button", { name: "script.json" })).toBeTruthy();
    expect(getByRole("button", { name: "Save (0)" })).toHaveProperty("disabled", true);
    await user.clear(code);
    await user.type(code, "export const a = 1;");
    await user.click(getByRole("button", { name: "Save (1)" }));
    await waitFor(() =>
      expect(commit).toEqual({
        project_id: "prj_app",
        branch: "env/production",
        message: "Update hello",
        parent: HEAD,
        files: [{ path: "scripts/hello/index.ts", content: "export const a = 1;" }],
      }),
    );
  });

  it("keeps the saved text in the editor after Save while the new head loads", async () => {
    let head = HEAD;
    let saved = false;
    const a = api({
      "git_refs.list": () => ({
        refs: [{ name: "refs/heads/env/production", sha: head }],
        next: null,
      }),
      "git_commits.create": () => {
        saved = true;
        head = "c".repeat(40);
        return { branch: "env/production", commit: { sha: head }, messages: [] };
      },
      // the new head's files never arrive: the editor must not fall back to the old head's text
      "git_blobs.get": (i) =>
        saved
          ? new Promise(() => {})
          : {
              encoding: "utf-8",
              content: i.sha === "s1" ? "hooks.on('x', () => 1);\n" : '{"name":"Hello"}\n',
            },
    });
    const { findByLabelText, getByRole, findByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: a },
    );
    const code = await findByLabelText("Editor: index.ts", {}, { timeout: 5000 });
    await user.clear(code);
    await user.type(code, "export const a = 1;");
    await user.click(getByRole("button", { name: "Save (1)" }));
    expect(await findByRole("button", { name: "Save (0)" })).toBeTruthy();
    await waitFor(() => expect(saved).toBe(true));
    expect(((await findByLabelText("Editor: index.ts")) as HTMLTextAreaElement).value).toBe(
      "export const a = 1;",
    );
  });

  it("a save the forge took as a pull request keeps the edits and their base", async () => {
    const commits: OpInput[] = [];
    const a = api({
      "git_commits.create": (i) => {
        commits.push(i);
        return {
          branch: "env/production",
          commit: { sha: "c".repeat(40) },
          messages: [],
          forge: {
            pull_request: {
              id: "fpr_1",
              number: 42,
              url: "https://github.com/acme/app/pull/42",
              target_branch: "production",
            },
          },
        };
      },
    });
    const { findByLabelText, findByText, getByRole, queryByText, user } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: a },
    );
    const code = (await findByLabelText(
      "Editor: index.ts",
      {},
      { timeout: 5000 },
    )) as HTMLTextAreaElement;
    await user.clear(code);
    await user.type(code, "mine");
    await user.click(getByRole("button", { name: "Save (1)" }));
    expect(await findByText(/production is unchanged: pull request #42/)).toBeTruthy();
    expect(getByRole("button", { name: "Open pull request" })).toBeTruthy();
    expect(queryByText(/^Committed/)).toBeNull();
    expect(code.value).toBe("mine");
    await user.click(getByRole("button", { name: "Save (1)" }));
    await waitFor(() => expect(commits).toHaveLength(2));
    expect(commits[1]).toMatchObject({ parent: HEAD });
  });

  it("a branch without the script starts from the template", async () => {
    const { findByLabelText, findByRole } = renderRoute(
      "/acme/app/production/scripts/hello?branch=main",
      { api: api() },
    );
    expect(await findByRole("button", { name: /^Save \(2\)/ })).toBeTruthy();
    expect(((await findByLabelText("Editor: index.ts")) as HTMLTextAreaElement).value).toContain(
      "events.trigger:signup",
    );
  });

  it("previews which branch flags route a free branch", async () => {
    const flag = (key: string, scope: string[], value: unknown, enabled = true) => ({
      key,
      name: key,
      value_type: "branch",
      enabled,
      branch_scope: scope,
      variants: [
        { key: "off", value: null },
        { key: "beta", value },
      ],
    });
    const flags = [
      flag("checkout-v2", ["hel*"], "main"),
      flag("other-script", ["billing"], "main"),
      flag(
        "per-script",
        ["*#events.*"],
        { base: "env/production", scripts: { hello: "main" } },
        false,
      ),
      flag("elsewhere", ["*"], "feature/x"),
    ];
    const { findByTestId } = renderRoute("/acme/app/production/scripts/hello?branch=main", {
      api: api({ "flags.list": () => ({ flags, next: null }) }),
    });
    const note = await findByTestId("branch-routing");
    await waitFor(() => expect(note.textContent).toContain("checkout-v2"));
    expect(note.textContent).toContain("per-script (beta, off)");
    expect(note.textContent).not.toContain("other-script");
    expect(note.textContent).not.toContain("elsewhere");
  });

  it("says when no branch flag routes a free branch", async () => {
    const { findByTestId } = renderRoute("/acme/app/production/scripts/hello?branch=main", {
      api: api({ "flags.list": () => ({ flags: [], next: null }) }),
    });
    expect((await findByTestId("branch-routing")).textContent).toContain(
      "No branch flag routes this branch in Production.",
    );
  });

  it("tests the editor code by its version key and shows logs", async () => {
    let test: OpInput | null = null;
    const a = api({
      "scripts.test": (i) => {
        test = i;
        return {
          inv_id: "inv_t",
          status: "ok",
          hook: "events.trigger:signup",
          result: { ok: 1 },
          effects: [],
          would_do: [{ op: "kv.set", key: "seen" }],
          logs: [{ level: "info", message: "hello from test" }],
          wall_us: 1500,
        };
      },
    });
    const { findByRole, findByText, user } = renderRoute("/acme/app/production/scripts/hello", {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Run test" }));
    expect(await findByText("hello from test")).toBeTruthy();
    expect(test).toMatchObject({
      env_id: "env_production",
      version_key: `scv_2:${SHA.slice(0, 12)}:env_production`,
      bridge: "mock",
      fixture: { event: { name: "signup", props: {} } },
    });
    expect(a.calls.some((c) => c.name === "script_versions.create")).toBe(true);
  });

  it("deploys to production only after confirming; a protected env opens the deploy request", async () => {
    let deploy: OpInput | null = null;
    const a = api({
      "scripts.deploy": (i) => {
        deploy = i;
        return {
          deployment: null,
          ready: false,
          deploy_request: { id: "dpr_1", status: "pending" },
        };
      },
      "deploy_requests.get": () => ({
        id: "dpr_1",
        env_id: "env_production",
        status: "pending",
        source: "dashboard",
        branch: "env/production",
        commit: HEAD,
        created_by: "mem_1",
        changes: [],
        message: "ship it",
      }),
    });
    const { findByRole, getByRole, user, router } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: a },
    );
    await user.click(await findByRole("button", { name: "Deploy" }));
    const submit = await findByRole("button", { name: "Deploy to Production" });
    expect(submit).toHaveProperty("disabled", true);
    await user.click(getByRole("checkbox", { name: "I understand this deploys to production" }));
    await user.click(submit);
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/production/deploy-requests/dpr_1"),
    );
    expect(deploy).toMatchObject({
      env_id: "env_production",
      script_id: "scr_1",
      version_id: "scv_2",
      track: "stable",
    });
    expect(await findByRole("heading", { name: "ship it" })).toBeTruthy();
    // the requester withdraws, never approves their own request
    expect(getByRole("button", { name: "Withdraw" })).toBeTruthy();
    expect(() => getByRole("button", { name: "Approve and deploy" })).toThrow();
  });
});

describe("invocations", () => {
  it("lists invocations and replays a captured one", async () => {
    let replay: OpInput | null = null;
    const inv = {
      inv_id: "inv_1",
      ts: "2026-11-22T10:00:00Z",
      hook: "crash.report",
      status: "error",
      wall_us: 1840,
      ctx_ref: "x/inv_1.json",
      error: { message: "x is undefined" },
    };
    const a = api({
      "script_invocations.list": () => ({ invocations: [inv], next: null }),
      "script_invocations.get": () => ({
        invocation: inv,
        logs: [{ seq: 1, level: "error", message: "boom line" }],
        spans: [{ op: "kv.get", start_offset_us: 10, dur_us: 50, status: "ok" }],
        capture: { ctx: {} },
      }),
      "scripts.test": (i) => {
        replay = i;
        return {
          inv_id: "inv_r",
          status: "ok",
          effects: [],
          would_do: [],
          logs: [],
          matches: { status: false },
        };
      },
    });
    const { findByRole, findByText, user } = renderRoute(
      "/acme/app/production/scripts/hello/invocations",
      { api: a },
    );
    expect(await findByText("x is undefined")).toBeTruthy();
    await user.click(await findByRole("button", { name: /^(?!More).*Open invocation inv_1/ }));
    expect(await findByText("boom line")).toBeTruthy();
    expect(await findByText("kv.get")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Replay" }));
    await waitFor(() =>
      expect(replay).toEqual({ env_id: "env_production", from: { inv_id: "inv_1" } }),
    );
    expect(await findByText(/Matches the original/)).toBeTruthy();
  });
});

describe("invocations: one view", () => {
  const inv = (i: number) => ({
    inv_id: `inv_${i}`,
    ts: "2026-11-22T10:00:00Z",
    hook: "crash.report",
    status: "ok",
    wall_us: 1500,
  });

  it("search, hook and duration chips filter the runs; All logs shows lines that open their run", async () => {
    const calls: OpInput[] = [];
    const logCalls: OpInput[] = [];
    const a = api({
      "script_handlers.list": () => ({
        hooks: [
          { hook: "crash.report", handlers: [{ script: "hello" }] },
          { hook: "jobs.run:nightly", handlers: [{ script: "other" }] },
        ],
      }),
      "script_invocations.list": (i) => {
        calls.push(i);
        return { invocations: [inv(1)], next: null };
      },
      "script_logs.query": (i) => {
        logCalls.push(i);
        return {
          logs: [
            { inv_id: "inv_1", seq: 1, level: "info", message: "sent", ts: "2026-11-22T10:00:00Z" },
          ],
          next: null,
        };
      },
      "script_invocations.get": () => ({
        invocation: inv(1),
        logs: [{ seq: 1, level: "info", message: "sent" }],
        spans: [],
        capture: { ctx: { user: "u_ctx" }, output: { result: { delivered: "yes_result" } } },
      }),
    });
    const { findAllByText, findByRole, findByText, getByRole, queryByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello/invocations?slow=1s&hook=crash.report",
      { api: a },
    );
    await waitFor(() =>
      expect(calls.at(-1)).toMatchObject({ min_wall_us: 1_000_000, hook: "crash.report" }),
    );
    expect(await findByText("Duration:")).toBeTruthy();
    expect(await findByText("Over 1 s")).toBeTruthy();
    await user.type(getByRole("searchbox", { name: "Search" }), "TypeErr");
    await waitFor(() => expect(calls.at(-1)).toMatchObject({ q: "TypeErr" }));
    expect(await findByRole("button", { name: /^(?!More).*Open invocation inv_1/ })).toBeTruthy();

    // All logs is a toggle in the same bar: run-only chips go, log lines come with their run
    await user.click(getByRole("button", { name: "All logs" }));
    await waitFor(() =>
      expect(logCalls.at(-1)).toMatchObject({ script_id: "scr_1", q: "TypeErr" }),
    );
    expect(queryByRole("button", { name: "Replayable" })).toBeNull();
    expect(await findByText("sent")).toBeTruthy();
    // a line opens its run's drawer: ctx and result of the capture
    await user.click(getByRole("button", { name: "inv_1" }));
    expect((await findAllByText(/u_ctx/)).length).toBeGreaterThan(0);
    expect((await findAllByText(/yes_result/)).length).toBeGreaterThan(0);
  });

  it("Live is a pressed streaming button", async () => {
    const a = api({
      "script_handlers.list": () => ({ hooks: [] }),
      "script_invocations.list": () => ({ invocations: [inv(1)], next: null }),
    });
    const { findByRole, user } = renderRoute("/acme/app/production/scripts/hello/invocations", {
      api: a,
    });
    const live = await findByRole("button", { name: "Live" });
    expect(live.getAttribute("aria-pressed")).toBe("false");
    await user.click(live);
    expect(live.getAttribute("aria-pressed")).toBe("true");
  });

  it("the empty list offers what fits: a test run when live, a deploy when not", async () => {
    const ops = {
      "script_handlers.list": () => ({ hooks: [] }),
      "script_invocations.list": () => ({ invocations: [], next: null }),
    };
    const live = renderRoute("/acme/app/production/scripts/hello/invocations", { api: api(ops) });
    expect(await live.findByText("No runs yet")).toBeTruthy();
    expect(live.getByRole("link", { name: "Run a test" }).getAttribute("href")).toBe(
      "/acme/app/production/scripts/hello",
    );
    expect(live.getByRole("link", { name: "Open scratchpad" })).toBeTruthy();
    live.unmount();

    const idle = renderRoute("/acme/app/staging/scripts/hello/invocations", { api: api(ops) });
    expect(await idle.findByText("Not deployed in Staging")).toBeTruthy();
    expect((await idle.findByRole("link", { name: "Deploy" })).getAttribute("href")).toContain(
      "deploy=true",
    );
    expect(idle.queryByText("No runs yet")).toBeNull();
  });

  it("the header shows the slug only when it differs from the name, ids behind Copy ID", async () => {
    const a = api({
      "script_handlers.list": () => ({ hooks: [] }),
      "script_invocations.list": () => ({ invocations: [], next: null }),
    });
    const { findByRole, findByText, queryByText, user } = renderRoute(
      "/acme/app/production/scripts/hello/invocations",
      { api: a },
    );
    expect(await findByText("No runs yet")).toBeTruthy();
    // name "Hello", slug "hello": nothing new to say; the version id is not in the header either
    expect(queryByText("hello")).toBeNull();
    expect(queryByText("scv_1")).toBeNull();
    await user.click(await findByRole("button", { name: "Copy ID" }));
    expect(await findByRole("menuitem", { name: /Live version ID\s*scv_1/ })).toBeTruthy();
    expect(await findByRole("menuitem", { name: /Script ID\s*scr_1/ })).toBeTruthy();
  });
});

describe('capabilities("all") (R-26)', () => {
  const ALL = { all: true };
  const LABEL = "all capabilities (current and future)";

  it("the script list marks a deployment granted all capabilities", async () => {
    const a = api({
      "scripts.list": () => ({ scripts: [SCRIPT], next: null }),
      "script_deployments.list": (i) => ({
        deployments:
          i.track === "canary"
            ? []
            : [
                {
                  script_id: "scr_1",
                  status: "active",
                  version_id: "scv_1",
                  track: "stable",
                  granted_caps: ALL,
                },
              ],
        next: null,
      }),
      "script_handlers.list": () => ({ version: 1, hooks: [] }),
      "script_settings.get": () => ({ env_id: "env_production", capture_ok_rate: 0 }),
      "script_egress.get": () => ({
        allow_hosts: [],
        deny_hosts: [],
        block_private_network: false,
      }),
    });
    const { findByRole } = renderRoute("/acme/app/production/scripts", { api: a });
    const table = await findByRole("table", { name: "Scripts" });
    expect(await within(table).findByText("all capabilities")).toBeTruthy();
  });

  it("the script page shows the badge and a refused deploy lists + all capabilities", async () => {
    const a = api({
      "scripts.get": () => ({
        ...SCRIPT,
        live: [{ ...SCRIPT.live[0], granted_caps: ALL }],
      }),
      "scripts.deploy": () => {
        throw new ApiError(409, "confirmation_required", `the deploy adds capabilities: ${LABEL}`, {
          capabilities: [LABEL],
          permission: "scripts:grant",
        });
      },
    });
    const { findByRole, findByText, getByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: a },
    );
    expect(await findByText("all capabilities")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Deploy" }));
    await user.click(getByRole("checkbox", { name: "I understand this deploys to production" }));
    await user.click(await findByRole("button", { name: "Deploy to Production" }));
    expect(await findByText(`+ ${LABEL}`)).toBeTruthy();
  });

  it("a deploy request's capability diff reads + all capabilities", async () => {
    const a = api({
      "deploy_requests.get": () => ({
        id: "dpr_7",
        env_id: "env_production",
        status: "pending",
        source: "push",
        branch: "env/production",
        commit: HEAD,
        created_by: "mem_2",
        cap_diff: { hello: [LABEL] },
        changes: [],
      }),
    });
    const { findByText } = renderRoute("/acme/app/production/deploy-requests/dpr_7", { api: a });
    expect(await findByText(/: \+ all capabilities \(current and future\)$/)).toBeTruthy();
  });
});

describe("deploy requests", () => {
  it("a second member approves with a reason", async () => {
    let approved: OpInput | null = null;
    const a = api({
      "deploy_requests.get": () => ({
        id: "dpr_9",
        env_id: "env_production",
        status: "pending",
        source: "push",
        branch: "env/production",
        commit: HEAD,
        created_by: "mem_2",
        cap_diff: { hello: ["connectors.main: write"] },
        changes: [
          {
            script: "scr_1",
            slug: "hello",
            op: "deploy",
            track: "stable",
            base: "scv_1",
            version: "scv_2",
          },
        ],
      }),
      "deploy_requests.approve": (i) => {
        approved = i;
        return { id: "dpr_9", status: "applied" };
      },
    });
    const { findByRole, findByText, getByLabelText, user } = renderRoute(
      "/acme/app/production/deploy-requests/dpr_9",
      { api: a },
    );
    expect(await findByText(/connectors.main: write/)).toBeTruthy();
    await user.type(getByLabelText("Reason (kept on the request)"), "looks good");
    await user.click(await findByRole("button", { name: "Approve and deploy" }));
    await waitFor(() =>
      expect(approved).toEqual({ env_id: "env_production", id: "dpr_9", reason: "looks good" }),
    );
  });
});

describe("configs, secrets, jobs", () => {
  it("sets a typed config value in this env", async () => {
    let set: OpInput | null = null;
    const a = api({
      "config_vars.list": () => ({
        config_vars: [{ id: "cfg_1", key: "limit", type: "number", default: 5, values: [] }],
        next: null,
      }),
      "config_vars.resolve": () => ({ vars: { limit: 5 }, v: 1 }),
      "config_vars.set_value": (i) => {
        set = i;
        return {};
      },
    });
    const { findByLabelText, findByRole, user } = renderRoute("/acme/app/production/configs", {
      api: a,
    });
    const input = await findByLabelText("Value of limit");
    await user.type(input, "12");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() => expect(set).toEqual({ env_id: "env_production", key: "limit", value: 12 }));
  });

  it("rotates a secret's value in this env", async () => {
    let rotated: OpInput | null = null;
    const a = api({
      "secrets.list": () => ({
        secrets: [
          {
            id: "sec_1",
            name: "STRIPE_KEY",
            values: [{ env_id: "env_production", fingerprint: "ab12cd34", version: 1 }],
          },
        ],
        next: null,
      }),
      "secrets.rotate": (i) => {
        rotated = i;
        return {};
      },
    });
    const { findByRole, findByLabelText, user } = renderRoute("/acme/app/production/secrets", {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Rotate" }));
    await user.type(await findByLabelText("Value in Production"), "sk_new");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(rotated).toEqual({
        project_id: "prj_app",
        env_id: "env_production",
        name: "STRIPE_KEY",
        value: "sk_new",
      }),
    );
  });

  it("a secret's row menu holds its buttons, and deleting from it asks for the name", async () => {
    const deleted: OpInput[] = [];
    const a = api({
      "secrets.list": () => ({
        secrets: [{ id: "sec_1", name: "STRIPE_KEY", values: [] }],
        next: null,
      }),
      "secrets.delete": (i) => {
        deleted.push(i);
        return {};
      },
    });
    const { findByRole, findByText, user } = renderRoute("/acme/app/production/secrets", {
      api: a,
    });
    await user.pointer({ target: await findByText("STRIPE_KEY"), keys: "[MouseRight]" });
    const menu = within(await findByRole("menu"));
    menu.getByRole("menuitem", { name: "Copy name" });
    await user.click(menu.getByRole("menuitem", { name: "Delete" }));
    const dialog = within(await findByRole("alertdialog"));
    const go = dialog.getByRole<HTMLButtonElement>("button", { name: /^Delete/ });
    expect(go.disabled).toBe(true);
    expect(deleted).toEqual([]);
    await user.type(dialog.getByRole("textbox"), "STRIPE_KEY");
    await user.click(go);
    await waitFor(() => expect(deleted).toEqual([{ project_id: "prj_app", name: "STRIPE_KEY" }]));
  });

  it("runs a schedule now and retries a dead letter", async () => {
    const ran: OpInput[] = [];
    const a = api({
      "script_schedules.list": () => ({
        schedules: [
          {
            script: "hello",
            script_id: "scr_1",
            name: "nightly",
            cron: "0 3 * * *",
            enabled: true,
          },
        ],
        next: null,
      }),
      "script_schedules.run": (i) => {
        ran.push(i);
        return { job_id: 7 };
      },
      "script_dead_letters.list": () => ({
        dead_letters: [{ id: 42, hook: "crash.report", attempts: 5, max_attempts: 5, errors: [] }],
        next: null,
      }),
      "script_dead_letters.retry": (i) => {
        ran.push(i);
        return { id: 42, state: "available" };
      },
    });
    const { findByRole, user } = renderRoute("/acme/app/production/jobs", { api: a });
    await user.click(await findByRole("button", { name: "Run hello/nightly now" }));
    await user.click(await findByRole("button", { name: "Retry dead letter 42" }));
    await waitFor(() =>
      expect(ran).toEqual([
        { env_id: "env_production", script_id: "scr_1", name: "nightly" },
        { env_id: "env_production", id: 42 },
      ]),
    );
  });
});

describe("review fixes (#101)", () => {
  it("keeps unsaved edits when the branch head moves, and saves against the head they started from", async () => {
    let head = HEAD;
    let commit: OpInput | null = null;
    const a = api({
      "git_refs.list": () => ({
        refs: [{ name: "refs/heads/env/production", sha: head }],
        next: null,
      }),
      "git_commits.create": (i) => {
        commit = i;
        throw new ApiError(409, "conflict", "the branch moved");
      },
    });
    const { findByLabelText, findByText, getByRole, user, queryClient } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: a },
    );
    // the lazy editor chunk can take a moment when this test runs alone
    const code = await findByLabelText("Editor: index.ts", {}, { timeout: 5000 });
    await user.clear(code);
    await user.type(code, "mine");
    head = "d".repeat(40);
    await queryClient.invalidateQueries({ queryKey: ["git_refs.list"] });
    expect(await findByText(/moved since you started editing/)).toBeTruthy();
    expect(((await findByLabelText("Editor: index.ts")) as HTMLTextAreaElement).value).toBe("mine");
    await user.click(getByRole("button", { name: "Save (1)" }));
    await waitFor(() => expect(commit).toMatchObject({ parent: HEAD }));
    await user.click(getByRole("button", { name: "Apply my edits on the new head" }));
    await user.click(getByRole("button", { name: "Save (1)" }));
    await waitFor(() => expect(commit).toMatchObject({ parent: "d".repeat(40) }));
  });

  it("deletes a file with an undo and rejects a path that already exists", async () => {
    const { findByRole, getByRole, getByLabelText, findByText, queryByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: api() },
    );
    // a deletion only changes the working copy: no confirmation, an Undo toast instead
    await user.click(await findByRole("button", { name: "Delete script.json" }));
    await waitFor(() => expect(queryByRole("button", { name: "script.json" })).toBeNull());
    expect(await findByText(/Save commits the deletion/)).toBeTruthy();
    expect(getByRole("button", { name: "Save (1)" })).toHaveProperty("disabled", false);
    await user.click(await findByRole("button", { name: "Undo" }));
    expect(await findByRole("button", { name: "script.json" })).toBeTruthy();
    expect(getByRole("button", { name: "Save (0)" })).toHaveProperty("disabled", true);
    await user.click(getByRole("button", { name: "Delete script.json" }));
    await waitFor(() => expect(queryByRole("button", { name: "script.json" })).toBeNull());
    await user.click(getByRole("button", { name: "New file" }));
    await user.type(getByLabelText("File path"), "index.ts");
    expect(await findByText("A file or folder with this path already exists.")).toBeTruthy();
    expect(getByRole("button", { name: "Add file" })).toHaveProperty("disabled", true);
  });

  it("replays with a malformed fixture (the fixture is not used in replay mode)", async () => {
    let test: OpInput | null = null;
    const a = api({
      "scripts.test": (i) => {
        test = i;
        return { inv_id: "inv_t", status: "ok", effects: [], would_do: [], logs: [] };
      },
    });
    const { findByLabelText, findByRole, getByLabelText, user } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: a },
    );
    const fixture = await findByLabelText("ctx fixture (JSON)");
    await user.clear(fixture);
    await user.type(fixture, "{{");
    await user.click(await findByRole("tab", { name: "Replay" }));
    await user.type(getByLabelText("Captured invocation id"), "inv_9");
    await user.click(await findByRole("button", { name: "Run test" }));
    await waitFor(() => expect(test).toMatchObject({ from: { inv_id: "inv_9" } }));
  });

  it("the AI wand drafts the fixture and mocks as proposals: replace with undo, insert into an empty field", async () => {
    const asked: OpInput[] = [];
    const a = api({
      "scripts.generate_test_input": (i) => {
        asked.push(i);
        if (i.target === "mocks") throw new ApiError(502, "upstream_error", "openai: rate limited");
        return {
          target: i.target,
          hook: i.hook,
          ctx_type: "EventContext",
          ctx: { event: { name: "signup", props: { plan: "pro" } } },
          mocks: { kv: { visits: 3 } },
          cost_micros: 1,
        };
      },
    });
    const { findByLabelText, findByRole, getByLabelText, findByText, queryByRole, user } =
      renderRoute("/acme/app/production/scripts/hello", { api: a });
    const fixture = (await findByLabelText("ctx fixture (JSON)")) as HTMLTextAreaElement;
    const before = fixture.value;

    // one wand fills both fields; the instruction and the editor's code go to the Op
    await user.click(await findByRole("button", { name: "Generate ctx and mocks with AI" }));
    await user.type(await findByRole("textbox", { name: "Instruction" }), "a pro user");
    await user.click(await findByRole("button", { name: "Generate" }));
    await waitFor(() => expect(asked).toHaveLength(1));
    expect(asked[0]).toMatchObject({ target: "both", instruction: "a pro user" });
    expect(String(asked[0].source)).toContain("// file: index.ts");
    expect(asked[0].current).toMatchObject({ ctx: { event: { name: "signup" } } });

    // the non-empty fixture gets a diff, the empty mocks the proposal as is
    const proposals = await waitFor(() => {
      const p = document.querySelectorAll('section[aria-label="Proposal"]');
      expect(p).toHaveLength(2);
      return p;
    });
    expect(proposals[0].textContent).toContain('+      "plan": "pro"');
    await user.click(within(proposals[0] as HTMLElement).getByRole("button", { name: "Replace" }));
    expect(JSON.parse(fixture.value)).toEqual({
      event: { name: "signup", props: { plan: "pro" } },
    });
    expect(await findByText("ctx fixture (JSON) replaced")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Undo" }));
    await waitFor(() => expect(fixture.value).toBe(before));
    await user.click(within(proposals[1] as HTMLElement).getByRole("button", { name: "Insert" }));
    expect(JSON.parse((getByLabelText("Mocks (JSON)") as HTMLTextAreaElement).value)).toEqual({
      kv: { visits: 3 },
    });

    // a provider error stays in the popover
    await user.click(getByLabelText("Generate Mocks (JSON) with AI"));
    await user.click(await findByRole("button", { name: "Generate" }));
    expect(await findByText("openai: rate limited")).toBeTruthy();
    expect(queryByRole("region", { name: "Proposal" })).toBeNull();
  });

  it("a JSON field checks its text as it is typed", async () => {
    const { findByLabelText, findByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: api() },
    );
    const mocks = await findByLabelText("Mocks (JSON)");
    await user.type(mocks, "{{");
    expect(mocks.getAttribute("aria-invalid")).toBe("true");
    expect((await findByRole("alert")).textContent).toMatch(/JSON|property|position/i);
  });

  it("promoting a production canary needs a confirmation that names the env", async () => {
    let promoted: OpInput | null = null;
    const a = api({
      "script_deployments.list": (i) => ({
        deployments: [
          {
            id: `dep_${i.track}`,
            track: i.track,
            status: "active",
            version_id: i.track === "canary" ? "scv_2" : "scv_1",
            rollout_bp: i.track === "canary" ? 1000 : 10_000,
            created_at: "2026-11-22T10:00:00Z",
          },
        ],
        next: null,
      }),
      "scripts.canary_status": () => ({
        deployment: { rollout_bp: 1000 },
        action: "hold",
        reason: "",
        stable: { version_id: "scv_1", n: 10, errors: 0, err: 0, p99_us: 100 },
        canary: { version_id: "scv_2", n: 2, errors: 0, err: 0, p99_us: 100 },
      }),
      "scripts.promote": (i) => {
        promoted = i;
        return { deployment: { id: "dep_x" } };
      },
    });
    const { findByRole, getByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello/deployments",
      { api: a },
    );
    await user.click(await findByRole("button", { name: "Promote to 100 %" }));
    const dialog = await findByRole("alertdialog");
    expect(within(dialog).getByText("Promote the canary to 100 % in Production?")).toBeTruthy();
    const ok = within(dialog).getByRole("button", { name: "Promote to 100 %" });
    expect(ok).toHaveProperty("disabled", true);
    expect(promoted).toBeNull();
    await user.click(within(dialog).getByText("I understand this deploys to production"));
    await user.click(ok);
    await waitFor(() => expect(promoted).toEqual({ env_id: "env_production", script_id: "hello" }));
    expect(getByRole("button", { name: "Roll back canary" })).toBeTruthy();
  });

  it("flipping 'Replayable' starts again from the first page", async () => {
    const calls: OpInput[] = [];
    const a = api({
      "script_invocations.list": (i) => {
        calls.push(i);
        return {
          invocations: [{ inv_id: `inv_${calls.length}`, hook: "h", status: "ok", wall_us: 1 }],
          next: "cur_2",
        };
      },
    });
    const { findByRole, getByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello/invocations",
      { api: a },
    );
    await user.click(await findByRole("button", { name: "Next" }));
    await waitFor(() => expect(calls.some((c) => c.after === "cur_2")).toBe(true));
    await user.click(getByRole("button", { name: "Replayable" }));
    await waitFor(() => expect(calls.at(-1)).toMatchObject({ captured: true }));
    expect(calls.at(-1)?.after).toBeUndefined();
  });
});

describe("scripts list filters", () => {
  const listApi = () =>
    api({
      // the server's q and runtime (search reaches scripts past the loaded pages)
      "scripts.list": (i) => ({
        scripts: [
          SCRIPT,
          { ...SCRIPT, id: "scr_2", slug: "nightly", name: "Nightly digest", runtime: "elixir" },
        ].filter(
          (s) =>
            (!i.q || `${s.slug} ${s.name}`.toLowerCase().includes(String(i.q))) &&
            (!i.runtime || s.runtime === i.runtime),
        ),
        next: null,
      }),
      "script_deployments.list": (i) => ({
        deployments:
          i.status === "active"
            ? [{ script_id: "scr_1", status: "active", version_id: "scv_1", track: "stable" }]
            : [],
        next: null,
      }),
      "script_handlers.list": () => ({ version: 1, hooks: [] }),
    });

  it("filters by status and runtime from the URL, and says when nothing matches", async () => {
    const { findByRole, findByText, queryByRole } = renderRoute(
      "/acme/app/production/scripts?state=not_deployed",
      { api: listApi() },
    );
    expect(await findByRole("link", { name: "Nightly digest" })).toBeTruthy();
    expect(queryByRole("link", { name: "Hello" })).toBeNull();
    expect(await findByText("Status:")).toBeTruthy();
  });

  it("says when no script matches the filters", async () => {
    const { findByText } = renderRoute("/acme/app/production/scripts?state=paused&runtime=js", {
      api: listApi(),
    });
    expect(await findByText("No scripts match")).toBeTruthy();
  });

  it("searches names and slugs", async () => {
    const { findByRole, getByRole, queryByRole, user } = renderRoute(
      "/acme/app/production/scripts",
      { api: listApi() },
    );
    expect(await findByRole("link", { name: "Hello" })).toBeTruthy();
    await user.type(getByRole("searchbox", { name: "Search scripts" }), "night");
    await waitFor(() => expect(queryByRole("link", { name: "Hello" })).toBeNull());
    expect(getByRole("link", { name: "Nightly digest" })).toBeTruthy();
  });
});

describe("version page", () => {
  const V = (n: number, id: string) => ({
    id,
    number: n,
    status: "ready",
    message: `v${n} message`,
    manifest: { hooks: [{ id: "crash.report" }], capabilities: { kv: "write" } },
    deps: {},
    diagnostics: [],
  });
  const versionApi = (files: OpInput[]) =>
    api({
      "script_versions.get": (i) => ({
        ...(i.id === "scv_2" ? V(2, "scv_2") : V(1, "scv_1")),
        hooks: [{ hook_id: "crash.report", durable: false, timeout_ms: 50, priority: 100 }],
      }),
      "script_versions.list": () => ({ versions: [V(2, "scv_2"), V(1, "scv_1")], next: null }),
      "script_versions.diff": () => ({
        from: "scv_1",
        to: "scv_2",
        files: [{ path: "index.ts", status: "changed", patch: "-old line\n+new line" }],
        package_json_changed: false,
        hooks: { added: [], removed: [] },
        capabilities: { escalation: ["kv: write"], removed: [] },
        deps: [],
      }),
      "script_versions.files": (i) => {
        files.push(i);
        return {
          id: i.id,
          files: { "index.ts": i.id === "scv_2" ? "new line" : "old line" },
          package_json: null,
        };
      },
    });

  it("compares with the previous version side by side, from both versions' sources", async () => {
    const calls: OpInput[] = [];
    const { findByRole, findByText } = renderRoute(
      "/acme/app/production/scripts/hello/versions/scv_2",
      { api: versionApi(calls) },
    );
    expect(await findByText("Changes since v1")).toBeTruthy();
    expect(await findByText("kv: write")).toBeTruthy();
    const diff = await findByRole("region", { name: "Diff of index.ts" });
    expect(within(diff).getByText("old line")).toBeTruthy();
    expect(within(diff).getByText("new line")).toBeTruthy();
    expect(calls.map((c) => c.id).sort()).toEqual(["scv_1", "scv_2"]);
    expect(await findByRole("table", { name: "Hooks" })).toBeTruthy();
  });

  it("shows unified patches without fetching the sources", async () => {
    const calls: OpInput[] = [];
    const { findByText, getByRole, user, router } = renderRoute(
      "/acme/app/production/scripts/hello/versions/scv_2?view=unified",
      { api: versionApi(calls) },
    );
    expect(await findByText("+new line")).toBeTruthy();
    expect(calls).toEqual([]);
    await user.click(getByRole("tab", { name: "Side by side" }));
    await waitFor(() => expect(router.state.location.search).not.toHaveProperty("view"));
  });
});

describe("Monaco token theme", () => {
  it("takes its colors from the design tokens and falls back for non-hex values", () => {
    document.documentElement.style.setProperty("--card", "#123456");
    document.documentElement.style.setProperty("--brand", "color-mix(in srgb, red, blue)");
    try {
      const theme = ketTheme(false);
      expect(theme.base).toBe("vs");
      expect(theme.colors["editor.background"]).toBe("#123456");
      expect(theme.colors["editorCursor.foreground"]).toBe("#5b5bd6");
      expect(ketTheme(true).base).toBe("vs-dark");
    } finally {
      document.documentElement.style.removeProperty("--card");
      document.documentElement.style.removeProperty("--brand");
    }
  });
});

describe("DB connectors", () => {
  it("an empty list is one centered state with the one Add connector button; kinds show their logos", async () => {
    const a = api({ "connectors.list": () => ({ connectors: [], next: null }) });
    const { findByRole, findByText, getAllByRole, user } = renderRoute(
      "/acme/app/production/connectors",
      { api: a },
    );
    expect(await findByRole("heading", { name: "Connectors" })).toBeTruthy();
    expect(await findByText("No connectors yet")).toBeTruthy();
    await waitFor(() => expect(getAllByRole("button", { name: "Add connector" })).toHaveLength(1));
    await user.click(getAllByRole("button", { name: "Add connector" })[0]);
    const dlg = await findByRole("dialog");
    await user.click(within(dlg).getByRole("combobox", { name: "Kind" }));
    const pg = await findByRole("option", { name: "PostgreSQL" });
    // the selected option shows its check in place of its logo
    expect(pg.querySelector("[data-brand=postgresql]")).toBeTruthy();
    expect((await findByRole("option", { name: "HTTP" })).querySelector("svg")).toBeTruthy();
  });

  it("lists kinds as logo + label in the data grid, hides an empty Description and opens a row", async () => {
    const row = (id: string, name: string, kind: string) => ({
      id,
      name,
      kind,
      description: null,
      updated_at: "2026-11-30T10:00:00Z",
    });
    const a = api({
      "connectors.list": () => ({
        connectors: [row("con_1", "orders_db", "postgres"), row("con_2", "legacy", "fancydb")],
        next: null,
      }),
    });
    const { findByText, getByRole, queryByRole, router, user } = renderRoute(
      "/acme/app/production/connectors",
      { api: a },
    );
    const label = (await findByText("PostgreSQL")).closest("[data-slot=kind-label]");
    expect(label?.querySelector("[data-brand=postgresql]")).toBeTruthy();
    // an unknown kind (a newer server) shows as is, without a logo
    expect(
      (await findByText("fancydb")).closest("[data-slot=kind-label]")?.querySelector("svg"),
    ).toBeNull();
    const table = getByRole("table", { name: "Connectors" });
    expect(table.closest("[data-slot=data-grid]")).toBeTruthy();
    expect(queryByRole("columnheader", { name: "Description" })).toBeNull();
    await user.click(await findByText("PostgreSQL"));
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/production/connectors/con_1"),
    );
  });
});

describe("observability connector", () => {
  it("has a tenant field instead of mode and pool; saving keeps the stored settings", async () => {
    let sent: OpInput | null = null;
    const a = api({
      "connectors.get": () => ({
        id: "con_1",
        name: "metrics",
        kind: "prometheus",
        description: null,
        environments: [
          {
            env_id: "env_production",
            status: "ok",
            breaker: "closed",
            mode: "read_only",
            pool_size: 2,
            max_concurrency: 4,
            private_network: true,
            has_credentials: false,
            version: 1,
            settings: { base_url: "https://mimir.internal/prometheus", tenant: "team-a" },
          },
        ],
      }),
      "connectors.configure": (i) => {
        sent = i;
        return {};
      },
    });
    const { findByLabelText, findByRole, queryByText, user } = renderRoute(
      "/acme/app/production/connectors/con_1",
      { api: a },
    );
    const tenant = await findByLabelText("Tenant (X-Scope-OrgID)");
    expect((tenant as HTMLInputElement).value).toBe("team-a");
    expect(queryByText("Mode")).toBeNull();
    expect(queryByText("Pool size")).toBeNull();
    await user.clear(tenant);
    await user.type(tenant, "team-b");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(sent).toMatchObject({
        settings: { base_url: "https://mimir.internal/prometheus", tenant: "team-b" },
      }),
    );
    expect(sent).not.toHaveProperty("mode");
  });
});

describe("hooks list", () => {
  const family = (id: string, more: Record<string, unknown> = {}) => ({
    id,
    background_id: `${id}.background`,
    keyed: false,
    api: id,
    fires: `when ${id} fires`,
    ctx_type: "CrashContext",
    result_type: null,
    default_timeout_ms: 5000,
    max_timeout_ms: 30_000,
    request_path: false,
    effects: [],
    area: "crashes",
    fail_mode: "log",
    fanout: "all",
    always_durable: false,
    cacheable: false,
    max_handlers: 20,
    background: {
      default_timeout_ms: 5000,
      max_timeout_ms: 30_000,
      durable_default_timeout_ms: 30_000,
      durable_max_timeout_ms: 900_000,
      fail_mode: "log",
      effects: [],
    },
    ...more,
  });
  const CATALOG = {
    grammar: "<family>[.background][:<key>]",
    hooks: [
      family("events.trigger", {
        keyed: true,
        api: "events.event(name).trigger",
        area: "ingest",
        ctx_type: "EventContext",
      }),
      family("crash.report"),
      family("computed.compute", {
        keyed: true,
        api: "computed.value(key).compute",
        area: "computed",
        result_type: "CompVal<K>",
        background_id: null,
        background: null,
        cacheable: true,
      }),
    ],
    registered: [
      {
        hook: "events.trigger.background:signup",
        family: "events.trigger",
        variant: "background",
        key: "signup",
        env_id: "env_production",
        script: "signup-mail",
        script_name: "Signup mail",
        script_id: "scr_9",
        version: 4,
        track: "stable",
      },
      {
        hook: "events.trigger.background:signup",
        family: "events.trigger",
        variant: "background",
        key: "signup",
        env_id: "env_staging",
        script: "signup-mail",
        script_name: "Signup mail",
        script_id: "scr_9",
        version: 5,
        track: "stable",
      },
    ],
  };

  it("lists every catalog row and the instances scripts register, filters them and opens a hook", async () => {
    const calls: OpInput[] = [];
    const created: OpInput[] = [];
    const a = api({
      "scripts.hooks_catalog": (i) => {
        calls.push(i);
        return CATALOG;
      },
      "scripts.create": (i) => {
        created.push(i);
        return { ...SCRIPT, id: "scr_new", slug: "on-signup", name: "On signup" };
      },
    });
    const { findByRole, findByText, getByRole, queryByText, user } = renderRoute(
      "/acme/app/production/hooks?tab=list",
      { api: a },
    );
    const grid = await findByRole("table", { name: "Hooks list" });
    await waitFor(() =>
      expect(calls[0]).toMatchObject({ project_id: "prj_app", registered: true }),
    );
    // 2 + 2 + 1 catalog rows and one script instance, grouped by area
    for (const id of [
      "events.trigger:<key>",
      "events.trigger.background:<key>",
      "crash.report",
      "crash.report.background",
      "computed.compute:<key>",
      "events.trigger.background:signup",
    ])
      expect(within(grid).getByText(id)).toBeTruthy();
    for (const area of ["ingest", "crashes", "computed"])
      expect(within(grid).getByRole("columnheader", { name: area })).toBeTruthy();
    // the instance row: its script and version in this env, both envs where it is live
    expect(within(grid).getByText("Signup mail v4")).toBeTruthy();
    expect(within(grid).getAllByText("Production, Staging").length).toBeGreaterThan(0);

    // "Has handlers here" keeps the rows with a live handler in production
    await user.click(getByRole("button", { name: "Has handlers here" }));
    await waitFor(() => expect(queryByText("crash.report")).toBeNull());
    expect(within(grid).getByText("events.trigger.background:signup")).toBeTruthy();
    expect(within(grid).getByText("events.trigger.background:<key>")).toBeTruthy();

    // the drawer: facts, signature, example with the key, and a new script from it
    await user.click(within(grid).getByText("events.trigger.background:signup"));
    expect(await findByText("(ctx: EventContext) => Promise<void>")).toBeTruthy();
    expect(await findByText(/events\.event\("signup"\)\.trigger\.background = async/)).toBeTruthy();
    await user.click(getByRole("button", { name: "New script for this hook" }));
    await user.type(await findByRole("textbox", { name: "Name" }), "On signup");
    await user.click(getByRole("button", { name: "Create script" }));
    await waitFor(() =>
      expect(created[0]).toMatchObject({
        project_id: "prj_app",
        name: "On signup",
        slug: "on-signup",
      }),
    );
  });

  it("builds the registration path from the hook's API and key", () => {
    const j = { id: "journeys.node", api: "journeys.node(slug, def).run" };
    expect(hookPath(j, "lead_score", false)).toBe(
      'journeys.node("lead_score", { name: "My node", outputs: ["next"] }).run',
    );
    const c = { id: "schedules.cron", api: "schedules.cron(name, expr).run" };
    expect(hookPath(c, "nightly", false)).toBe('schedules.cron("nightly", "0 * * * *").run');
    const r = { id: "http.route", api: "http.route(spec).handle" };
    expect(hookPath(r, "GET /x/:id", false)).toBe('http.route("GET /x/:id").handle');
    expect(hookPath(r, null, false)).toBe('http.route("GET /hello").handle');
    expect(hookPath({ id: "crash.report", api: "crash.report" }, null, true)).toBe(
      "crash.report.background",
    );
    expect(parseHookId("events.trigger.background:a:b")).toEqual({
      family: "events.trigger",
      background: true,
      key: "a:b",
    });
  });

  it("an empty registry group is one line", async () => {
    const { findByText, queryByRole } = renderRoute("/acme/app/production/hooks", {
      api: api({
        "script_handlers.list": () => ({
          version: 1,
          hooks: [{ hook: "events.trigger.background:signup", handlers: [{ script: "a" }] }],
        }),
        "script_handlers.stats": () => ({ hooks: {} }),
      }),
    });
    expect(await findByText("No sync hook handlers.")).toBeTruthy();
    // a keyed .background id is a background hook
    expect(queryByRole("table", { name: "Background hooks (.background)" })).toBeTruthy();
  });
});

describe("hook output cache (03 §6.4)", () => {
  it("lists the script's cached hooks with deps, TTL and hit rate, and clears them", async () => {
    let cleared: OpInput | null = null;
    const a = api({
      "script_invocations.list": () => ({
        invocations: [
          {
            inv_id: "inv_1",
            hook: "ai.onRequest.initialPickModel",
            status: "ok",
            wall_us: 3,
            cache: "hit",
          },
        ],
        next: null,
      }),
      "script_handlers.list": () => ({
        version: 3,
        hooks: [
          {
            hook: "ai.onRequest.initialPickModel",
            handlers: [
              {
                script: "hello",
                script_id: "scr_1",
                deps: ["user.flags.router"],
                cache_ttl_ms: 3_600_000,
              },
              { script: "other", script_id: "scr_2", deps: ["user"] },
            ],
          },
          { hook: "crash.report", handlers: [{ script: "hello", script_id: "scr_1" }] },
        ],
      }),
      "script_handlers.stats": () => ({
        hooks: { "ai.onRequest.initialPickModel": { counts: {}, cache: { hit: 30, miss: 10 } } },
      }),
      "script_cache.clear": (i) => {
        cleared = i;
        return { cleared: 4 };
      },
    });
    const { findByRole, findByText, user } = renderRoute(
      "/acme/app/production/scripts/hello/invocations",
      { api: a },
    );
    expect(await findByText("cached")).toBeTruthy();
    const table = await findByRole("table", { name: "Cache" });
    expect(await within(table).findByText("user.flags.router")).toBeTruthy();
    expect(within(table).getByText("1 h")).toBeTruthy();
    expect(within(table).getByText("75 %")).toBeTruthy();
    // another script's handler and hooks without deps stay out
    expect(within(table).queryByText("user")).toBeNull();
    expect(within(table).queryByText("crash.report")).toBeNull();
    await user.click(await findByRole("button", { name: "Clear cache" }));
    await waitFor(() => expect(cleared).toEqual({ env_id: "env_production", script_id: "scr_1" }));
    expect(await findByText("Cleared 4 cached results")).toBeTruthy();
  });

  it("has no cache table when the script declares no deps", async () => {
    const a = api({
      "script_invocations.list": () => ({ invocations: [], next: null }),
      "script_handlers.list": () => ({
        hooks: [{ hook: "crash.report", handlers: [{ script: "hello", script_id: "scr_1" }] }],
      }),
    });
    const { findByText, queryByRole } = renderRoute(
      "/acme/app/production/scripts/hello/invocations",
      { api: a },
    );
    expect(await findByText("No runs yet")).toBeTruthy();
    expect(queryByRole("table", { name: "Cache" })).toBeNull();
  });
});
