// "Create with agent" on SQL editors (owner item 16): the shared insert-target module, the button that opens the
// side panel with the editor's context, and Insert / Replace / Undo on the agent's SQL blocks.
import { waitFor, within } from "@testing-library/react";
import { useEffect, useRef } from "react";
import { describe, expect, it, vi } from "vitest";
import type { SqlEditorProps } from "@/components/sql/sql-editor";
import {
  editorContext,
  registerInsertTarget,
  schemaLines,
  splitCode,
  targetFor,
  withInsertTarget,
} from "@/lib/insert-target";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

// Monaco needs a real browser: a textarea speaking the same props, whose handle edits through onChange like Monaco
vi.mock("@/components/sql/sql-editor", () => ({
  default: function FakeEditor(p: SqlEditorProps) {
    const live = useRef(p);
    live.current = p;
    // biome-ignore lint/correctness/useExhaustiveDependencies: once, like the real editor
    useEffect(() => {
      p.onReady?.({
        insert: (s) => live.current.onChange(live.current.value + s),
        setText: (s) => live.current.onChange(s),
        focus: () => {},
      });
    }, []);
    return (
      <textarea aria-label={p.label} value={p.value} onChange={(e) => p.onChange(e.target.value)} />
    );
  },
}));

describe("insert targets", () => {
  it("splits out only the code blocks a target takes, by language alias", () => {
    const text = "Here:\n\n```postgresql\nselect 1\n```\n\nand JS:\n\n```js\nx()\n```\n";
    const t = { id: "a", language: "sql", label: "SQL", get: () => "", set: () => {} };
    const parts = splitCode(text, (tag) => !!targetFor([t], tag));
    expect(parts.map((p) => p.kind)).toEqual(["md", "code", "md"]);
    expect(parts[1]).toMatchObject({ kind: "code", tag: "postgresql", code: "select 1" });
    expect(parts[2]).toMatchObject({ kind: "md", text: expect.stringContaining("```js") });
    expect(targetFor([t], "ts")).toBeUndefined();
  });

  it("keeps the editor context under the server's page-context limit", () => {
    const views = Array.from({ length: 200 }, (_, i) => ({
      name: `view_${i}`,
      columns: Array.from({ length: 40 }, (_, j) => ({ name: `column_${j}`, type: "String" })),
    }));
    const ctx = editorContext({
      purpose: "ad-hoc export",
      dialect: "ketql",
      language: "sql",
      text: "SELECT 'é' ".repeat(1000),
      schema: schemaLines({ views, properties: [] }),
    });
    expect(new TextEncoder().encode(JSON.stringify(ctx)).length).toBeLessThan(3_300);
    expect(String(ctx.text)).toMatch(/…\(cut\)$/);
    expect((ctx.schema as string[]).length).toBeGreaterThan(0);
  });

  it("attaches the active target's context as selection", () => {
    expect(withInsertTarget({ route: "/sql" })).toEqual({ route: "/sql" });
    const off = registerInsertTarget({
      id: "b",
      language: "sql",
      label: "SQL",
      get: () => "select 1",
      set: () => {},
      context: () => ({ text: "select 1" }),
    });
    expect(withInsertTarget({ route: "/sql" })).toEqual({
      route: "/sql",
      selection: { text: "select 1" },
    });
    off();
    expect(withInsertTarget(null)).toBeNull();
  });
});

const PERMS = ["data:export", "pipelines:read", "pipelines:write", "agent:read", "agent:write"];
const run = (status: string) => ({
  id: "agr_new",
  env_id: "env_production",
  member_id: "mem_1",
  status,
  mode: "propose",
  plan_first: false,
  model_mode: "smart",
  model_alias: "ket.agent.smart",
  title: "Signups export",
  last_seq: 2,
  turns: 1,
  tool_calls: 0,
  input_tokens: 0,
  output_tokens: 0,
  cache_read_tokens: 0,
  cost_micros: 0,
  budget_micros: 2_000_000,
  shared: false,
  pending: null,
  error: null,
  inserted_at: "2026-11-30T10:00:00Z",
  updated_at: "2026-11-30T10:01:00Z",
  completed_at: null,
});
const SQL = "SELECT toDate(timestamp) AS day, count() FROM events GROUP BY day";
const events = [
  { seq: 1, at: 1, type: "msg.user", payload: { text: "signups by day" } },
  {
    seq: 2,
    at: 2,
    type: "text.done",
    payload: { text: `This exports one row per day:\n\n\`\`\`sql\n${SQL}\n\`\`\`` },
  },
];

function exportsApi() {
  return mockApi({
    requests: signedIn(me({ orgs: [org("acme", [project("app", [env("production")], PERMS)])] })),
    ops: {
      "export_destinations.list": () => ({ destinations: [], next: null }),
      "exports.list_adhoc": () => ({ exports: [], next: null }),
      "sql.schema": () => ({
        views: [
          {
            name: "events",
            columns: [
              { name: "event", type: "String" },
              { name: "timestamp", type: "DateTime64(3)" },
            ],
          },
        ],
        properties: [],
      }),
      "agent.settings_get": () => ({
        smart: { alias: "ket.agent.smart", available: true },
        fast: { alias: "ket.agent.fast", available: true },
        small: { alias: "ket.agent.small", available: true },
      }),
      "agent.runs_list": () => ({ runs: [], next: null }),
      "agent.runs_create": () => run("completed"),
      "agent.events_list": (i) => ({
        run: run("completed"),
        events: events.filter((e) => e.seq > Number(i.after_seq ?? 0)),
        last_seq: events.length,
      }),
    },
  });
}

describe("Create with agent", () => {
  it("opens the panel with the editor's context; the reply's SQL replaces the editor, with a diff and Undo", async () => {
    const api = exportsApi();
    const { findByLabelText, findByRole, getByRole, user } = renderRoute(
      "/acme/app/production/exports",
      { api },
    );
    const editor = (await findByLabelText("SQL")) as HTMLTextAreaElement;
    await user.type(editor, "SELECT 1");
    await user.click(await findByRole("button", { name: "Create with agent" }));

    const panel = await findByRole("complementary", { name: "Agent" });
    const box = within(panel).getByLabelText("Message the agent");
    expect(box.getAttribute("placeholder")).toBe("What should this export contain?");
    expect(within(panel).getByText("Export SQL")).toBeTruthy();
    await user.type(box, "signups by day{Enter}");
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "agent.runs_create")?.input).toMatchObject({
        message: "signups by day",
        page_context: {
          route: "/exports",
          selection: {
            kind: "editor",
            purpose: "ad-hoc export",
            dialect: "ketql",
            language: "sql",
            text: "SELECT 1",
            schema: ["events(event, timestamp)"],
          },
        },
      }),
    );

    await user.click(await within(panel).findByRole("button", { name: "Replace editor" }));
    expect(editor.value).toBe(SQL);
    expect(within(panel).getByRole("status").textContent).toBe("Replaced Export SQL");
    await user.click(within(panel).getByRole("button", { name: "Show changes" }));
    expect(within(panel).getByText("-SELECT 1")).toBeTruthy();
    expect(within(panel).getByText(`+${SQL}`)).toBeTruthy();

    await user.click(within(panel).getByRole("button", { name: "Undo" }));
    expect(editor.value).toBe("SELECT 1");
    await user.click(within(panel).getByRole("button", { name: "Insert into editor" }));
    expect(editor.value).toBe(`SELECT 1\n\n${SQL}`);
    expect(getByRole("button", { name: "Create with agent" })).toBeTruthy();
  });
});
