// #101 automation pages against the mocked API client: script list, editor (git files, save, branch picker, test
// runner, deploy), invocations with replay, deploy requests, configs, secrets, jobs. Monaco is replaced by a
// textarea (the real editor needs a browser; its loading is covered by the e2e harness, not run here).
import { waitFor, within } from "@testing-library/react";
import type { ChangeEvent } from "react";
import { describe, expect, it, vi } from "vitest";
import type { CodeEditorProps } from "@/components/scripts/editor-loader";
import { ApiError, type OpInput } from "@/lib/api";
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
      fixture: { event: { name: "signup", properties: {} } },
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
    await user.click(await findByRole("button", { name: /Open invocation inv_1/ }));
    expect(await findByText("boom line")).toBeTruthy();
    expect(await findByText("kv.get")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Replay" }));
    await waitFor(() =>
      expect(replay).toEqual({ env_id: "env_production", from: { inv_id: "inv_1" } }),
    );
    expect(await findByText(/Matches the original/)).toBeTruthy();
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
    const { findByRole, findByText, queryByText, user } = renderRoute(
      "/acme/app/production/scripts/hello/invocations",
      { api: a },
    );
    expect(await findByText("cached")).toBeTruthy();
    await user.click(await findByRole("tab", { name: "Cache" }));
    const table = await findByRole("table", { name: "Cache" });
    expect(await within(table).findByText("user.flags.router")).toBeTruthy();
    expect(within(table).getByText("1 h")).toBeTruthy();
    expect(within(table).getByText("75 %")).toBeTruthy();
    // another script's handler and hooks without deps stay out
    expect(within(table).queryByText("user")).toBeNull();
    expect(queryByText("crash.report")).toBeNull();
    await user.click(await findByRole("button", { name: "Clear cache" }));
    await waitFor(() => expect(cleared).toEqual({ env_id: "env_production", script_id: "scr_1" }));
    expect(await findByText("Cleared 4 cached results")).toBeTruthy();
  });

  it("has no cache tab when the script declares no deps", async () => {
    const a = api({
      "script_invocations.list": () => ({ invocations: [], next: null }),
      "script_handlers.list": () => ({
        hooks: [{ hook: "crash.report", handlers: [{ script: "hello", script_id: "scr_1" }] }],
      }),
    });
    const { findByRole, queryByRole } = renderRoute(
      "/acme/app/production/scripts/hello/invocations",
      { api: a },
    );
    expect(await findByRole("tab", { name: "Logs" })).toBeTruthy();
    expect(queryByRole("tab", { name: "Cache" })).toBeNull();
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

  it("asks before deleting a file and rejects a path that already exists", async () => {
    const { findByRole, getByRole, getByLabelText, findByText, queryByRole, user } = renderRoute(
      "/acme/app/production/scripts/hello",
      { api: api() },
    );
    await user.click(await findByRole("button", { name: "Delete script.json" }));
    expect(await findByText(/Save commits the deletion/)).toBeTruthy();
    await user.click(getByRole("button", { name: "Delete" }));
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

  it("flipping 'Replayable only' starts again from the first page", async () => {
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
    await user.click(getByRole("switch", { name: "Replayable only" }));
    await waitFor(() => expect(calls.at(-1)).toMatchObject({ captured: true }));
    expect(calls.at(-1)?.after).toBeUndefined();
  });
});
