// External scripts in the dashboard (12 §5, #233) against the mocked API client: the create dialog's runtime, the form
// over `ket.external.json` (eligible hooks only, mode from the hook, the address per tool), Save, Send test with the
// tool's answer, and an external invocation.
import { waitFor, within } from "@testing-library/react";
import type { ChangeEvent } from "react";
import { describe, expect, it, vi } from "vitest";
import type { CodeEditorProps } from "@/components/scripts/editor-loader";
import { ApiError, type OpInput } from "@/lib/api";
import {
  externalUrl,
  jsonProblems,
  parseExternal,
  starterFiles,
  versionInput,
} from "@/lib/scripts";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/scripts/code-editor", () => ({
  default: (p: CodeEditorProps) => (
    <textarea
      aria-label={p.label}
      value={p.value}
      onChange={(e: ChangeEvent<HTMLTextAreaElement>) => p.onChange?.(e.target.value)}
    />
  ),
}));

const PERMS = ["scripts:read", "scripts:write", "scripts:deploy", "integrations:write"];
const ME = me({
  orgs: [org("acme", [project("app", [env("production", "production")], PERMS)])],
});
const HEAD = "a".repeat(40);
const family = (id: string, external_id: string | null, mode: string | null, more = {}) => ({
  id,
  background_id: id === "journeys.node" ? null : `${id}.background`,
  external_id,
  external_mode: mode,
  keyed: false,
  fires: id,
  area: "test",
  always_durable: false,
  ...more,
});
const HOOKS = [
  family("events.trigger", "events.trigger.background", "async", { keyed: true }),
  family("crash.report", "crash.report.background", "async"),
  family("schedules.cron", "schedules.cron", "async", { keyed: true, always_durable: true }),
  family("journeys.node", "journeys.node", "reply", { keyed: true }),
  family("revenue.event", null, null),
];
const INSTALLS = [
  {
    id: "int_1",
    name: "n8n",
    kind: "n8n",
    enabled: true,
    config: { base_url: "https://n8n.test/" },
  },
  { id: "int_2", name: "wm", kind: "windmill", enabled: true, config: {} },
  { id: "int_3", name: "eng", kind: "slack", enabled: true, provides: ["notification_channel"] },
].map((i) => ({ provides: ["script_source"], ...i }));
const FILE = {
  hooks: [{ id: "events.trigger.background:paid", priority: 5 }],
  external: { integration: "n8n", path: "ket/orders", mode: "async", pii: "masked" },
};

type Ops = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["ops"]>;
const api = (text: string, ops: Ops = {}) =>
  mockApi({
    requests: signedIn(ME),
    ops: {
      "scripts.get": () => SCRIPT,
      "git_refs.list": () => ({ refs: [{ name: "refs/heads/env/production", sha: HEAD }] }),
      "git_trees.get": () => ({
        entries: [{ type: "blob", path: "scripts/sync/ket.external.json", sha: "s1" }],
      }),
      "git_blobs.get": () => ({ encoding: "utf-8", content: text }),
      "script_types.generate": () => ({ api_version: "2026-11", env_d_ts: "", counts: {} }),
      "scripts.hooks_catalog": () => ({ hooks: HOOKS }),
      "integrations.list": () => ({ integrations: INSTALLS, next: null }),
      "script_versions.create": () => ({ id: "scv_9", number: 1, status: "ready" }),
      ...ops,
    },
  });
const SCRIPT = { id: "scr_1", slug: "sync", name: "Sync", runtime: "external" };
const URL = "/acme/app/production/scripts/sync";

describe("external scripts", () => {
  it("creates one from the New script dialog", async () => {
    let created: OpInput | null = null;
    const a = api("{}", {
      "scripts.list": () => ({ scripts: [SCRIPT], next: null }),
      "script_deployments.list": () => ({ deployments: [], next: null }),
      "scripts.create": (i) => {
        created = i;
        return SCRIPT;
      },
    });
    const { findByRole, getByLabelText, getByRole, user } = renderRoute(
      "/acme/app/production/scripts",
      { api: a },
    );
    expect(await findByRole("cell", { name: "External" })).toBeTruthy();
    await user.click(getByRole("button", { name: "New script" }));
    await user.type(getByLabelText("Name"), "Sync");
    await user.click(getByRole("tab", { name: "Another tool" }));
    await user.click(getByRole("button", { name: "Create script" }));
    await waitFor(() =>
      expect(created).toEqual({
        project_id: "prj_app",
        name: "Sync",
        slug: "sync",
        runtime: "external",
      }),
    );
  });

  it("offers only eligible hooks of one mode and keeps settings it does not show", async () => {
    let commit: OpInput | null = null;
    const a = api(JSON.stringify(FILE), {
      "git_commits.create": (i) => {
        commit = i;
        return { branch: "env/production", commit: { sha: HEAD }, messages: [] };
      },
    });
    const { findByRole, getByRole, getByText, user } = renderRoute(URL, { api: a });
    const path = await findByRole("textbox", { name: "Webhook path" });
    expect((path as HTMLInputElement).value).toBe("ket/orders");
    expect(getByText("https://n8n.test/webhook/ket/orders")).toBeTruthy();

    await user.click(getByRole("button", { name: "Add hook" }));
    await user.click(getByRole("combobox", { name: "Hook: Choose a hook" }));
    const list = await findByRole("listbox");
    const names = within(list)
      .getAllByRole("option")
      .map((o) => [o.textContent?.split(" ")[0], o.getAttribute("aria-disabled")]);
    expect(names.map(([n]) => n).join()).not.toContain("revenue.event");
    // a journey node answers: it cannot share a script with hooks that do not
    expect(names.find(([n]) => n?.startsWith("journeys.node"))?.[1]).toBe("true");
    await user.click(within(list).getByRole("option", { name: /^crash\.report\.background/ }));
    await user.click((await findByRole("button", { name: "Save (1)" })) as HTMLElement);
    await waitFor(() => expect(commit).not.toBeNull());
    const files = (commit as unknown as { files: { path: string; content: string }[] }).files;
    expect(files.map((f) => f.path)).toEqual(["scripts/sync/ket.external.json"]);
    expect(JSON.parse(files[0].content)).toEqual({
      ...FILE,
      hooks: [...FILE.hooks, { id: "crash.report.background" }],
    });
  });

  it("a journey node sets reply mode; a file of another shape opens as JSON", async () => {
    const text = JSON.stringify({ hooks: [], external: { integration: "wm", path: "f/x" } });
    const { findByRole, findByLabelText, getByRole, user } = renderRoute(URL, { api: api(text) });
    await user.click(await findByRole("button", { name: "Add hook" }));
    await user.click(getByRole("combobox", { name: "Hook: Choose a hook" }));
    await user.click(await findByRole("option", { name: /^journeys\.node/ }));
    await user.type(getByRole("textbox", { name: "Key" }), "score");
    await user.click(getByRole("tab", { name: "JSON" }));
    const code = (await findByLabelText("Editor: ket.external.json")) as HTMLTextAreaElement;
    expect(JSON.parse(code.value)).toMatchObject({
      hooks: [{ id: "journeys.node:score", node: { outputs: ["next"] } }],
      external: { integration: "wm", path: "f/x", mode: "reply" },
    });
    await user.clear(code);
    await user.type(code, "nope");
    await user.click(getByRole("tab", { name: "Form" }));
    expect(await findByRole("button", { name: "Open JSON" })).toBeTruthy();
  });

  it("sends a signed test of the edited file and shows the tool's answer", async () => {
    let test: OpInput | null = null;
    const a = api(JSON.stringify(FILE), {
      "scripts.test": (i) => {
        test = i;
        return {
          inv_id: "inv_t",
          hook: "events.trigger.background:paid",
          status: "ok",
          result: null,
          effects: [],
          would_do: [],
          logs: [],
          wall_us: 1500,
          response: {
            url: "https://n8n.test/webhook-test/ket/orders",
            status: 200,
            headers: { "content-type": "application/json" },
            body: '{"message":"Workflow was started"}',
            external_ref: "18422",
            request_bytes: 900,
          },
        };
      },
    });
    const { findByRole, findByText, getByRole, queryByRole, user } = renderRoute(URL, { api: a });
    await user.click(await findByRole("switch", { name: "n8n test URL" }));
    // mocks and live reads belong to the JS sandbox
    expect(queryByRole("textbox", { name: "Mocks (JSON)" })).toBeNull();
    await user.click(getByRole("button", { name: "Send test" }));
    expect(await findByText("18422")).toBeTruthy();
    expect(test).toMatchObject({
      env_id: "env_production",
      version_id: "scv_9",
      hook: "events.trigger.background:paid",
      test_url: true,
    });
    expect(test).not.toHaveProperty("bridge");
    expect(getByRole("button", { name: "Headers (1)" })).toBeTruthy();
  });

  it("an external invocation shows the tool's run id and answer", async () => {
    const row = {
      inv_id: "inv_1",
      ts: "2026-12-22T09:00:00Z",
      hook: "events.trigger.background:paid",
      status: "ok",
      runtime: "external",
      external_ref: "18422",
      wall_us: 1000,
    };
    const { findByRole, findByText, queryByText } = renderRoute(`${URL}/invocations?inv=inv_1`, {
      api: api(JSON.stringify(FILE), {
        "script_invocations.list": () => ({ invocations: [row], next: null }),
        "script_handlers.list": () => ({ hooks: [] }),
        "script_invocations.get": () => ({
          invocation: row,
          capture: null,
          spans: [],
          logs: [{ seq: 1, level: "info", message: "POST", attrs: { response: "Accepted" } }],
        }),
      }),
    });
    const sheet = await findByRole("dialog");
    expect(await findByText("Accepted")).toBeTruthy();
    expect(within(sheet).getByText("18422")).toBeTruthy();
    expect(queryByText("Bridge calls")).toBeNull();
  });

  it("a hook catalog that fails to load can be retried", async () => {
    let fails = true;
    const { findByRole, findByText, user } = renderRoute(URL, {
      api: api(JSON.stringify(FILE), {
        "scripts.hooks_catalog": () => {
          if (fails) throw new ApiError(400, "invalid_input", "catalog is down");
          return { hooks: HOOKS };
        },
      }),
    });
    expect(await findByText("catalog is down")).toBeTruthy();
    fails = false;
    await user.click(await findByRole("button", { name: /retry/i }));
    expect(await findByRole("region", { name: "Hooks" })).toBeTruthy();
  });

  it("builds the address each tool is called at, as the server does", () => {
    const base = { base_url: "https://t.test/", workspace: "acme", http_node_root: "/red/" };
    const at = (kind: string, ext: Parameters<typeof externalUrl>[2], test = false) =>
      externalUrl(kind, base, ext, test);
    expect(at("n8n", { path: "/a/b" }, true)).toBe("https://t.test/webhook-test/a/b");
    expect(at("node_red", { path: "a" })).toBe("https://t.test/red/a");
    expect(at("windmill", { path: "f/x", target: "flow", mode: "reply" })).toBe(
      "https://t.test/api/w/acme/jobs/run_wait_result/f/f/x",
    );
    expect(at("windmill", { path: "f/x" })).toBe("https://t.test/api/w/acme/jobs/run/p/f/x");
    expect(at("activepieces", { url: "https://t.test/w/1", mode: "reply" })).toBe(
      "https://t.test/w/1/sync",
    );
    expect(at("activepieces", { url: "https://t.test/w/1?x=1", mode: "reply" })).toBe(
      "https://t.test/w/1/sync?x=1",
    );
    expect(at("activepieces", { url: "https://t.test/w/1/sync", mode: "reply" })).toBe(
      "https://t.test/w/1/sync",
    );
    expect(externalUrl("workflow", { url: "https://t.test/in" }, {})).toBe("https://t.test/in");
    expect(at("n8n", {})).toBeNull();
  });

  it("the starter is one file that is sent as the version's source", () => {
    const files = starterFiles("Sync", "external");
    expect(Object.keys(files)).toEqual(["ket.external.json"]);
    expect(parseExternal(files["ket.external.json"])?.hooks).toEqual([]);
    expect(versionInput(files).files).toEqual(files);
    expect(jsonProblems({ "ket.external.json": "{" })).toHaveLength(1);
    expect(parseExternal('{"hooks": {}}')).toBeNull();
  });
});
