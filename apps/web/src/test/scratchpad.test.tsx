// #172 scratchpad against the mocked API client: run with the live console (log/call/result/error/done over the
// run's SSE stream), cancel, allow-writes with the production confirmation, read-only refusals, page context,
// recent scratches, "Save as script", the palette overlay and "Open in scratchpad" on entity pages.
// Monaco is replaced by a textarea (as in scripts.test.tsx).
import { fireEvent, waitFor, within } from "@testing-library/react";
import type { ChangeEvent } from "react";
import { describe, expect, it, vi } from "vitest";
import type { CodeEditorProps } from "@/components/scripts/editor-loader";
import { ApiError, type OpInput, type StreamEvent } from "@/lib/api";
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

const PERMS = ["scripts:read", "scripts:write", "users:read", "flags:read"];
const ME = me({
  orgs: [
    org("acme", [
      project("app", [env("production", "production"), env("staging", "staging")], PERMS),
    ]),
  ],
});
// the lazy editor chunk loads on first use: the first test of a run waits longer for it
const SLOW = { timeout: 5000 };
const STG = "/acme/app/staging";
const PROD = "/acme/app/production";
const path = (envId: string, run = "scr_run_1") =>
  `/environments/${envId}/scratch_runs/${run}/stream`;

/** A stream the test feeds event by event. */
function channel() {
  const q: StreamEvent[] = [];
  let wake: (() => void) | null = null;
  let closed = false;
  return {
    push(...e: StreamEvent[]) {
      q.push(...e);
      wake?.();
    },
    close() {
      closed = true;
      wake?.();
    },
    async *iter() {
      for (;;) {
        while (q.length) yield q.shift() as StreamEvent;
        if (closed) return;
        await new Promise<void>((r) => {
          wake = r;
        });
        wake = null;
      }
    },
  };
}

type Ops = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["ops"]>;
type Streams = NonNullable<NonNullable<Parameters<typeof mockApi>[0]>["streams"]>;
const api = (ops: Ops = {}, streams: Streams = {}, m = ME) =>
  mockApi({
    requests: signedIn(m),
    ops: { "scripts.scratch_run": () => ({ run_id: "scr_run_1" }), ...ops } as Ops,
    streams,
  });
const runs = (a: ReturnType<typeof api>) =>
  a.calls.filter((c) => c.name === "scripts.scratch_run").map((c) => c.input as OpInput);

const FULL = [
  ev("log", { level: "info", message: "hello from scratch", t_us: 1200 }),
  ev("call", { op: "users.get", dur_us: 800, outcome: "ok", t_us: 3000 }),
  ev("log", { level: "warn", message: "careful", t_us: 3500 }),
  ev("result", { value: { ok: true, n: 3 }, t_us: 4000 }),
  ev("done", { outcome: "ok", cpu_us: 2500, wall_us: 4100 }),
];

describe("/scratchpad", () => {
  it("runs read-only by default and streams logs, calls, result and timings", async () => {
    const a = api({}, { [path("env_staging")]: () => FULL });
    const { findByRole, getByRole, findByText, user } = renderRoute(`${STG}/scratchpad`, {
      api: a,
    });
    const src = await findByRole("textbox", { name: "Scratch source" }, SLOW);
    fireEvent.change(src, { target: { value: 'console.log("x")' } });
    await user.click(getByRole("button", { name: "Run" }));
    const log = await findByRole("log", { name: "Console" });
    expect(await within(log).findByText("hello from scratch")).toBeTruthy();
    expect(within(log).getByText(/users\.get → ok/)).toBeTruthy();
    expect(await findByText("Done", { selector: "[data-slot=status-badge] span" })).toBeTruthy();
    // the outcome and times once, in the output header; the console has no done row
    expect(await findByText("4.1 ms wall · 2.5 ms CPU")).toBeTruthy();
    expect(log.querySelector('[data-kind="done"]')).toBeNull();
    // offsets from the run's start
    expect(within(log).getByText("1.2 ms")).toBeTruthy();
    expect(runs(a)[0]).toEqual({
      env_id: "env_staging",
      source: 'console.log("x")',
      lang: "ts",
      timeout_ms: 10000,
    });
    // the returned value is the console's last row, open
    const res = within(log).getByRole("tree", { name: "Result" });
    expect(within(res).getAllByText("true").length).toBeGreaterThan(0);
    expect(within(res).getAllByText("3").length).toBeGreaterThan(0);
    // one filter: a kind at a time
    await user.click(getByRole("button", { name: /^Calls/ }));
    expect(within(log).queryByText("hello from scratch")).toBeNull();
    expect(within(log).getByText(/users\.get/)).toBeTruthy();
    await user.click(getByRole("button", { name: "All" }));
    expect(within(log).getByText("hello from scratch")).toBeTruthy();
    // recent scratches are kept in this browser, per env
    const stored = JSON.parse(localStorage.getItem("ket.scratchpad.recent.env_staging") ?? "[]");
    expect(stored[0]).toMatchObject({ source: 'console.log("x")', lang: "ts" });
  });

  it("reads the server's event envelopes: log text, logged objects as trees, the returned value, the outcome", async () => {
    // what KetWeb.ScratchStream sends: `data` is the whole event `{id, event, ts, data}`
    const env = (id: number, event: string, data: unknown) =>
      ev(event, { id, event, ts: 1_796_060_215_455 + id, t_us: id * 6000, data }, String(id));
    const a = api(
      {},
      {
        [path("env_staging")]: () => [
          env(1, "log", { level: "info", message: "hello", at: 1_796_060_215_455 }),
          env(2, "log", { level: "info", message: 'user {"id":7,"tags":["a"]}' }),
          env(3, "call", { op: "users.get", status: "ok", us: 1500 }),
          env(4, "result", { value: { ok: true } }),
          env(5, "done", { status: "ok", wall_ms: 197, cpu_ms: 12, build_ms: 40 }),
        ],
      },
    );
    const { findByRole, getByRole, findByText, user } = renderRoute(`${STG}/scratchpad`, {
      api: a,
    });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "Run" }));
    const log = await findByRole("log", { name: "Console" });
    expect(await within(log).findByText("hello")).toBeTruthy();
    expect(log.textContent).not.toContain('"event":"log"');
    // the logged object is a collapsed tree with its preview; Enter opens it
    const logged = within(log).getByRole("tree", { name: "Logged value" });
    expect(logged.textContent).toContain("id: 7");
    expect(within(log).getByText(/users\.get → ok/).textContent).toContain("1.5 ms");
    // the envelope's t_us is the offset (log 2 at 12 ms, the call at 18 ms)
    expect(within(log).getByText("12 ms")).toBeTruthy();
    expect(within(log).getByText("18 ms")).toBeTruthy();
    // the result row shows the value; the header the outcome and times
    const returned = within(log).getByRole("tree", { name: "Result" });
    expect(returned.textContent).toContain("ok: true");
    expect(await findByText("197 ms wall · 12 ms CPU")).toBeTruthy();
    const row = within(logged).getAllByRole("treeitem")[0];
    row.focus();
    await user.keyboard("{Enter}");
    expect(within(logged).getAllByRole("treeitem").length).toBe(3);
  });

  it("runs with Mod+Enter from the editor", async () => {
    const a = api({}, { [path("env_staging")]: () => FULL });
    const { findByRole } = renderRoute(`${STG}/scratchpad`, { api: a });
    const src = await findByRole("textbox", { name: "Scratch source" }, SLOW);
    fireEvent.keyDown(src, { key: "Enter", ctrlKey: true });
    await waitFor(() => expect(runs(a)).toHaveLength(1));
  });

  it("asks before a production run with writes and sends allow_writes + confirm", async () => {
    const a = api({}, { [path("env_production")]: () => FULL });
    const { findByRole, getByRole, findByText, user } = renderRoute(`${PROD}/scratchpad`, {
      api: a,
    });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "Writes" }));
    expect(await findByText(/you confirm before it starts/)).toBeTruthy();
    await user.click(getByRole("button", { name: "Run" }));
    const dialog = await findByRole("alertdialog");
    expect(runs(a)).toHaveLength(0);
    const go = within(dialog).getByRole("button", { name: "Run with writes" });
    expect((go as HTMLButtonElement).disabled).toBe(true);
    await user.click(within(dialog).getByRole("checkbox"));
    await user.click(go);
    await waitFor(() => expect(runs(a)).toHaveLength(1));
    expect(runs(a)[0]).toMatchObject({ allow_writes: true, confirm: true });
  });

  it("cancels a running scratch", async () => {
    const ch = channel();
    let cancelled: OpInput | null = null;
    const a = api(
      {
        "scripts.scratch_cancel": (i: OpInput) => {
          cancelled = i;
          ch.push(ev("done", { outcome: "cancelled", cpu_us: 10, wall_us: 20 }));
          return { ok: true };
        },
      } as Ops,
      { [path("env_staging")]: () => ch.iter() },
    );
    const { findByRole, getByRole, findByText, user } = renderRoute(`${STG}/scratchpad`, {
      api: a,
    });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "Run" }));
    ch.push(ev("log", { message: "working", t_us: 5 }));
    expect(await findByText("working")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(cancelled).toEqual({ env_id: "env_staging", run_id: "scr_run_1" }));
    expect(
      await findByText("Cancelled", { selector: "[data-slot=status-badge] span" }),
    ).toBeTruthy();
    expect(getByRole("button", { name: "Run" })).toBeTruthy();
  });

  it("shows a script error from the stream", async () => {
    const a = api(
      {},
      {
        [path("env_staging")]: () => [
          ev("log", { message: "before", t_us: 1 }),
          ev("error", { code: "script_error", message: "boom", details: { stack: "at main:1" } }),
        ],
      },
    );
    const { findByRole, getByRole, findByText, user } = renderRoute(`${STG}/scratchpad`, {
      api: a,
    });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "Run" }));
    expect(await findByText("script_error: boom")).toBeTruthy();
    expect(await findByText("at main:1")).toBeTruthy();
    expect(await findByText("Failed", { selector: "[data-slot=status-badge] span" })).toBeTruthy();
  });

  it("explains a read-only refusal", async () => {
    const a = api({
      "scripts.scratch_run": () => {
        throw new ApiError(403, "forbidden", "nope", { reason: "scratch_read_only" });
      },
    } as Ops);
    const { findByRole, getByRole, user } = renderRoute(`${STG}/scratchpad`, { api: a });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "Run" }));
    expect((await findByRole("alert")).textContent).toContain("Switch to Writes");
  });

  it("starts with the page context from the URL and sends it", async () => {
    const a = api({}, { [path("env_staging")]: () => FULL });
    const { findByRole, getByRole, getByText, user } = renderRoute(
      `${STG}/scratchpad?kind=user&id=usr_ada`,
      { api: a },
    );
    const src = (await findByRole(
      "textbox",
      { name: "Scratch source" },
      SLOW,
    )) as HTMLTextAreaElement;
    expect(src.value.split("\n")[0]).toBe('const u = await utils.scratchpad.user("usr_ada");');
    expect(getByText("user: usr_ada")).toBeTruthy();
    await user.click(getByRole("button", { name: "Run" }));
    await waitFor(() =>
      expect(runs(a)[0]).toMatchObject({ context: { kind: "user", id: "usr_ada" } }),
    );
  });

  it("restores a recent scratch", async () => {
    localStorage.setItem(
      "ket.scratchpad.recent.env_staging",
      JSON.stringify([{ source: "return 42;\n", lang: "js", at: Date.UTC(2026, 10, 1) }]),
    );
    const { findByRole, getByRole, user } = renderRoute(`${STG}/scratchpad`, { api: api() });
    const src = (await findByRole(
      "textbox",
      { name: "Scratch source" },
      SLOW,
    )) as HTMLTextAreaElement;
    await user.click(getByRole("button", { name: "More" }));
    await user.click(await findByRole("menuitem", { name: "Recent scratches" }));
    // the submenu is still growing in (pointer-events off while it animates): click it directly
    fireEvent.click(await findByRole("menuitem", { name: /return 42;/ }));
    expect(src.value).toBe("return 42;\n");
  });

  it("saves the scratch as a script draft and opens it", async () => {
    let promoted: OpInput | null = null;
    const a = api({
      "scripts.scratch_promote": (i: OpInput) => {
        promoted = i;
        return { script: { id: "scr_9" } };
      },
      "scripts.get": () => ({ id: "scr_9", slug: "tmp", name: "Tmp", runtime: "js", live: [] }),
    } as Ops);
    const { findByRole, getByRole, user, router } = renderRoute(`${STG}/scratchpad`, { api: a });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "More" }));
    await user.click(await findByRole("menuitem", { name: "Save as script" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByLabelText("Script name"), "Tmp");
    await user.click(within(dialog).getByRole("button", { name: "Create draft" }));
    await waitFor(() => expect(promoted).toMatchObject({ env_id: "env_staging", name: "Tmp" }));
    await waitFor(() => expect(router.state.location.pathname).toBe(`${STG}/scripts/scr_9`));
  });

  it("is a no-access state without scripts:write", async () => {
    const m = me({
      orgs: [org("acme", [project("app", [env("staging", "staging")], ["scripts:read"])])],
    });
    const { findByText } = renderRoute(`${STG}/scratchpad`, { api: api({}, {}, m) });
    expect(await findByText("No access")).toBeTruthy();
  });
});

describe("Open in scratchpad", () => {
  it("links the user page to the scratchpad with its context", async () => {
    const a = api({
      "users.get": () => ({
        user_id: "usr_ada",
        distinct_ids: [],
        properties: {},
        first_seen: null,
        last_seen: null,
      }),
    } as Ops);
    const { findByRole } = renderRoute(`${STG}/users/usr_ada`, { api: a });
    const link = await findByRole("link", { name: "Open in scratchpad" });
    expect(link.getAttribute("href")).toBe(`${STG}/scratchpad?kind=user&id=usr_ada`);
  });

  it("opens the overlay from the command palette with the page's entity", async () => {
    const a = api({
      "flags.get": () => ({ key: "new-ui", name: "New UI", enabled: true, version: 1 }),
      "flags.list": () => ({ flags: [], next: null }),
    } as Ops);
    const { findByRole, user } = renderRoute(`${STG}/flags/new-ui/settings`, { api: a });
    await user.click(await findByRole("button", { name: /^Search (⌘|Ctrl) K$/ }));
    await user.click(await findByRole("option", { name: /Open scratchpad/ }));
    const dialog = await findByRole("dialog", { name: "Scratchpad" });
    const src = within(dialog).getByRole("textbox", {
      name: "Scratch source",
    }) as HTMLTextAreaElement;
    expect(src.value.split("\n")[0]).toBe('const f = await utils.scratchpad.flag("new-ui");');
  });
});

describe("/scratchpad review fixes", () => {
  it("cancels a live run when the scratchpad unmounts", async () => {
    const ch = channel();
    let cancelled: OpInput | null = null;
    const a = api(
      {
        "scripts.scratch_cancel": (i: OpInput) => {
          cancelled = i;
          return { ok: true };
        },
      } as Ops,
      { [path("env_staging")]: () => ch.iter() },
    );
    const { findByRole, getByRole, findByText, user, unmount } = renderRoute(`${STG}/scratchpad`, {
      api: a,
    });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "Run" }));
    ch.push(ev("log", { message: "working", t_us: 5 }));
    expect(await findByText("working")).toBeTruthy();
    unmount();
    await waitFor(() => expect(cancelled).toEqual({ env_id: "env_staging", run_id: "scr_run_1" }));
  });

  it("does not offer the overlay on the scratchpad page itself", async () => {
    const { findByRole, queryByRole, user } = renderRoute(`${STG}/scratchpad`, { api: api() });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(await findByRole("button", { name: /^Search (⌘|Ctrl) K$/ }));
    await findByRole("dialog");
    expect(queryByRole("option", { name: /Open scratchpad/ })).toBeNull();
  });

  it("keeps a context scratch's draft under its own key", async () => {
    const { findByRole } = renderRoute(`${STG}/scratchpad?kind=user&id=usr_ada`, { api: api() });
    const src = await findByRole("textbox", { name: "Scratch source" }, SLOW);
    fireEvent.change(src, { target: { value: "return 7;" } });
    await waitFor(() =>
      expect(localStorage.getItem("ket.scratchpad.draft.env_staging.user.usr_ada")).toBe(
        "return 7;",
      ),
    );
  });

  it("renders only the newest 500 console lines and is keyboard scrollable", async () => {
    const many = Array.from({ length: 600 }, (_, i) =>
      ev("log", { message: `line ${i}`, t_us: i }),
    );
    const a = api({}, { [path("env_staging")]: () => [...many, ev("done", { outcome: "ok" })] });
    const { findByRole, getByRole, findByText, user } = renderRoute(`${STG}/scratchpad`, {
      api: a,
    });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "Run" }));
    expect(await findByText(/^100 earlier lines not shown/)).toBeTruthy();
    const log = getByRole("log", { name: "Console" });
    expect(log.getAttribute("tabindex")).toBe("0");
    expect(within(log).getByText("line 599")).toBeTruthy();
    expect(within(log).queryByText("line 99")).toBeNull();
  });

  it("shows a non-ok outcome as failed and flags a truncated result", async () => {
    const a = api(
      {},
      {
        [path("env_staging")]: () => [
          ev("result", { value: { part: 1 }, truncated: true }),
          ev("done", { outcome: "timeout", cpu_us: 1, wall_us: 2 }),
        ],
      },
    );
    const { findByRole, getByRole, findByText, user } = renderRoute(`${STG}/scratchpad`, {
      api: a,
    });
    await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "Run" }));
    const badge = await findByText("Failed", { selector: "[data-slot=status-badge] span" });
    expect(badge.closest("[aria-live]")?.textContent).toContain("timeout");
    expect(await findByText(/Truncated at 1 MiB/)).toBeTruthy();
  });

  it("ignores Mod+Enter in its dialogs and on an empty source", async () => {
    const a = api();
    const { findByRole, getByRole, user } = renderRoute(`${STG}/scratchpad`, { api: a });
    const src = await findByRole("textbox", { name: "Scratch source" }, SLOW);
    await user.click(getByRole("button", { name: "More" }));
    await user.click(await findByRole("menuitem", { name: "Save as script" }));
    const dialog = await findByRole("dialog");
    fireEvent.keyDown(within(dialog).getByLabelText("Script name"), {
      key: "Enter",
      ctrlKey: true,
    });
    await user.keyboard("{Escape}");
    fireEvent.change(src, { target: { value: "   " } });
    fireEvent.keyDown(src, { key: "Enter", ctrlKey: true });
    expect(runs(a)).toHaveLength(0);
  });
});
