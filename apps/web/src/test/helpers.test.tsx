// #174 agent helpers (08 §13) against the mocked API: the scratchpad's Agent tab sends the scratch with each
// message, puts every source the agent runs into the editor and streams that run in the console; the script
// editor's Agent tab sends the editor files, shows a proposed version as a diff against the buffer and, once the
// member accepts it, puts the files into the buffer. Plus the line diff and the event helpers.
import { fireEvent, waitFor, within } from "@testing-library/react";
import type { ChangeEvent } from "react";
import { describe, expect, it, vi } from "vitest";
import type { CodeEditorProps } from "@/components/scripts/editor-loader";
import { type AgentEvent, acceptedFiles } from "@/lib/agent";
import type { OpInput } from "@/lib/api";
import { filesDiff, hunks, lineDiff } from "@/lib/diff";
import { agentScratch, scratchRunId } from "@/lib/scratchpad";
import { env, ev, me, mockApi, org, project, signedIn } from "@/test/api";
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

const PERMS = ["agent:read", "agent:write", "scripts:read", "scripts:write", "users:read"];
const ME = me({
  orgs: [org("acme", [project("app", [env("staging", "staging")], PERMS)])],
});
const SLOW = { timeout: 5000 };

const at = (seq: number) => 1_795_000_000_000 + seq * 1000;
const aev = (seq: number, type: string, payload: Record<string, unknown>): AgentEvent => ({
  seq,
  at: at(seq),
  type,
  payload,
});
const untrusted = (op: string, v: unknown) =>
  `<untrusted source="${op}">${JSON.stringify(v)}</untrusted>`;

const run = (status: string) => ({
  id: "agr_h",
  env_id: "env_staging",
  member_id: "mem_1",
  status,
  mode: "propose",
  plan_first: false,
  model_mode: "smart",
  model_alias: "ket.agent.smart",
  title: "Totals per currency",
  last_seq: 0,
  turns: 2,
  tool_calls: 2,
  input_tokens: 1000,
  output_tokens: 40,
  cache_read_tokens: 0,
  cost_micros: 4200,
  budget_micros: 2_000_000,
  shared: false,
  pending: null,
  error: null,
  inserted_at: "2026-11-25T10:00:00Z",
  updated_at: "2026-11-25T10:01:00Z",
  completed_at: null,
});

type Ops = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["ops"]>;
type Streams = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["streams"]>;

const AGENT_SOURCE = "const orders = utils.scratchpad.args();\nreturn orders.length;\n";

describe("scratchpad agent helper", () => {
  it("sends the scratch, puts the agent's source in the editor and streams its run", async () => {
    localStorage.setItem("ket.scratchpad.side", "agent");
    const events = [
      aev(1, "msg.user", { text: "count the orders" }),
      aev(2, "tool.start", {
        call_id: "c1",
        tool: "ops_call",
        input: { name: "scripts.scratch_run", input: { source: AGENT_SOURCE, lang: "ts" } },
        turn: 1,
        risk: "read",
      }),
      aev(3, "tool.result", {
        call_id: "c1",
        ok: true,
        summary: "scripts.scratch_run: ok",
        content: untrusted("scripts.scratch_run", { run_id: "inv_abc1", read_only: true }),
        ms: 12,
      }),
      aev(4, "text.done", { text: "It returned 2.", turn: 2 }),
    ];
    const a = mockApi({
      requests: signedIn(ME),
      ops: {
        "agent.runs_create": () => run("running"),
        "agent.events_list": (i: OpInput) => ({
          run: run("completed"),
          events: events.filter((e) => e.seq > Number(i.after_seq ?? 0)),
          last_seq: events.length,
        }),
      } as Ops,
      streams: {
        "/environments/env_staging/scratch_runs/inv_abc1/stream": () => [
          ev("log", { level: "info", message: "from the agent's run", t_us: 100 }),
          ev("result", { value: 2, t_us: 200 }),
          ev("done", { outcome: "ok", cpu_us: 100, wall_us: 300 }),
        ],
      } as Streams,
    });
    const { findByRole, getByRole, findByText, user } = renderRoute(
      "/acme/app/staging/scratchpad",
      {
        api: a,
      },
    );
    const src = await findByRole("textbox", { name: "Scratch source" }, SLOW);
    fireEvent.change(src, { target: { value: "return 1;" } });
    expect(await findByText("Let the agent write it")).toBeTruthy();
    expect(getByRole("button", { name: /Show the 10 most active users/ })).toBeTruthy();
    await user.type(getByRole("textbox", { name: "Message the agent" }), "count the orders");
    await user.click(getByRole("button", { name: "Send" }));

    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "agent.runs_create")?.input).toMatchObject({
        env_id: "env_staging",
        message: "count the orders",
        workspace: { kind: "scratch", source: "return 1;", lang: "ts", allow_writes: false },
      }),
    );
    // the agent's run: its source is in the editor, the member's text one click away
    await waitFor(() =>
      expect((getByRole("textbox", { name: "Scratch source" }) as HTMLTextAreaElement).value).toBe(
        AGENT_SOURCE,
      ),
    );
    expect(await findByText("The agent wrote this version of the scratch")).toBeTruthy();
    expect(await findByText("started, read-only")).toBeTruthy();
    // and its events in the console
    await user.click(getByRole("tab", { name: "Console" }));
    const log = await findByRole("log", { name: "Console" });
    expect(await within(log).findByText("from the agent's run")).toBeTruthy();
    await user.click(getByRole("button", { name: "Restore yours" }));
    expect((getByRole("textbox", { name: "Scratch source" }) as HTMLTextAreaElement).value).toBe(
      "return 1;",
    );
    localStorage.removeItem("ket.scratchpad.side");
  });
});

const SCRIPT = { id: "scr_1", slug: "hello", name: "Hello", runtime: "js", origin: "dashboard" };
const HEAD = "a".repeat(40);
const OLD = 'events.event("signup").trigger = async (ctx) => {\n  ctx.log.info("hi");\n};\n';
const NEW = 'events.event("signup").trigger = async (ctx) => {\n  ctx.log.info("hello");\n};\n';

describe("script editor agent helper", () => {
  it("shows a proposed version as a diff against the buffer and accepts it into the editor", async () => {
    localStorage.setItem("ket.editor.side", "agent");
    let accepted = false;
    const card = {
      proposal_id: "prp_1",
      call_id: "c1",
      op: "script_versions.create",
      input: { script_id: "scr_1", files: { "index.ts": NEW } },
      risk: "write",
      policy: "card",
      dry_run: null,
      undo: "none",
      status: "pending",
    };
    const events = () => [
      aev(1, "msg.user", { text: "say hello" }),
      aev(2, "tool.start", {
        call_id: "c1",
        tool: "script_versions_create",
        input: card.input,
        turn: 1,
        risk: "write",
      }),
      aev(3, "proposal.created", { proposal: card }),
      aev(4, "run.status", { status: "awaiting_approval" }),
      ...(accepted
        ? [
            aev(5, "tool.result", { call_id: "c1", ok: true, summary: "ok", ms: 3 }),
            aev(6, "proposal.resolved", { proposal_id: "prp_1", status: "applied", ok: true }),
          ]
        : []),
    ];
    const a = mockApi({
      requests: signedIn(ME),
      ops: {
        "scripts.get": () => SCRIPT,
        "git_refs.list": () => ({
          refs: [{ name: "refs/heads/env/staging", sha: HEAD }],
          next: null,
        }),
        "git_trees.get": () => ({
          commit: HEAD,
          path: "scripts/hello",
          entries: [{ type: "blob", path: "scripts/hello/index.ts", sha: "s1", name: "index.ts" }],
        }),
        "git_blobs.get": () => ({ encoding: "utf-8", content: OLD }),
        "script_types.generate": () => ({ api_version: "2026-11", env_d_ts: "", counts: {} }),
        "agent.runs_create": () => run("running"),
        "agent.events_list": (i: OpInput) => {
          const all = events();
          return {
            run: run(accepted ? "running" : "awaiting_approval"),
            events: all.filter((e) => e.seq > Number(i.after_seq ?? 0)),
            last_seq: all.length,
          };
        },
        "agent.proposals_decide": () => {
          accepted = true;
          return run("running");
        },
      } as Ops,
    });
    const { findByLabelText, findByRole, getByRole, findByText, user } = renderRoute(
      "/acme/app/staging/scripts/hello",
      { api: a },
    );
    expect(
      ((await findByLabelText("Editor: index.ts", {}, SLOW)) as HTMLTextAreaElement).value,
    ).toBe(OLD);
    await user.type(getByRole("textbox", { name: "Message the agent" }), "say hello");
    await user.click(getByRole("button", { name: "Send" }));
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "agent.runs_create")?.input).toMatchObject({
        workspace: {
          kind: "script",
          script_id: "scr_1",
          slug: "hello",
          branch: "env/staging",
          entry: "index.ts",
          files: { "index.ts": OLD },
        },
      }),
    );
    // the card: the diff against the buffer, approved as "Accept into editor"
    expect(await findByText("Against the files in your editor")).toBeTruthy();
    expect(await findByText(/^- ctx\.log\.info\("hi"\);$/)).toBeTruthy();
    expect(await findByText(/^\+ ctx\.log\.info\("hello"\);$/)).toBeTruthy();
    await user.click(await findByRole("button", { name: "Accept into editor" }));
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "agent.proposals_decide")?.input).toMatchObject({
        proposal_id: "prp_1",
        decision: "approve",
      }),
    );
    await waitFor(() =>
      expect(
        (getByRole("textbox", { name: "Editor: index.ts" }) as HTMLTextAreaElement).value,
      ).toBe(NEW),
    );
    expect(getByRole("button", { name: "Save (1)" })).toHaveProperty("disabled", false);
    localStorage.removeItem("ket.editor.side");
  });
});

describe("helper pieces", () => {
  it("diffs lines into unified hunks with context", () => {
    expect(lineDiff("a\nb\nc", "a\nx\nc")).toEqual([" a", "-b", "+x", " c"]);
    expect(lineDiff("", "a")).toEqual(["+a"]);
    const long = Array.from({ length: 20 }, (_, i) => `l${i}`);
    const changed = [...long];
    changed[10] = "changed";
    const h = hunks(lineDiff(long.join("\n"), changed.join("\n")));
    expect(h.split("\n")[0]).toBe("@@ -8,7 +8,7 @@");
    expect(h).toContain("-l10\n+changed");
    expect(h).not.toContain(" l0");
    const d = filesDiff(
      { "a.ts": "x", "b.ts": "same", "old.ts": "gone" },
      { "a.ts": "y", "b.ts": "same", "c.ts": "n" },
    );
    expect(d.map((f) => [f.path, f.status, f.added, f.removed])).toEqual([
      ["a.ts", "changed", 1, 1],
      ["c.ts", "added", 1, 0],
      ["old.ts", "deleted", 0, 1],
    ]);
  });

  it("reads the agent's scratch runs and accepted files from events", () => {
    expect(
      agentScratch({
        tool: "ops_call",
        input: { name: "scripts.scratch_run", input: { source: "x" } },
      }),
    ).toEqual({ source: "x" });
    expect(agentScratch({ tool: "scripts_scratch_run", input: { source: "y" } })).toEqual({
      source: "y",
    });
    expect(agentScratch({ tool: "flags_list", input: { source: "z" } })).toBeNull();
    expect(
      scratchRunId(untrusted("scripts.scratch_run", { status: "running", run_id: "inv_1" })),
    ).toBe("inv_1");
    expect(scratchRunId(undefined)).toBeNull();
    const evs = [
      aev(1, "proposal.created", {
        proposal: {
          proposal_id: "p1",
          op: "script_versions.create",
          input: { files: { a: "1", b: 2 } },
        },
      }),
    ];
    expect(acceptedFiles(evs, "p1")).toEqual({ a: "1" });
    expect(acceptedFiles(evs, "p2")).toBeNull();
  });
});
