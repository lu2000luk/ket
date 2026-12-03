// The Builder tab on /sql (15 §7) against the mocked API: build and preview, the two-way switch with the SQL tab, the
// read-only fallback, saving with the builder state, keyboard paths and the live region.
import { fireEvent, waitFor, within } from "@testing-library/react";
import { useEffect, useRef } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { SqlEditorProps } from "@/components/sql/sql-editor";
import { type BuilderState, builderTiming } from "@/lib/query-builder";
import { sqlTiming } from "@/routes/$org.$project.$env.sql";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/sql/sql-editor", () => ({
  default: function FakeEditor(p: SqlEditorProps) {
    const live = useRef(p);
    live.current = p;
    // biome-ignore lint/correctness/useExhaustiveDependencies: once, like the real editor
    useEffect(() => {
      p.onReady?.({ insert: () => {}, setText: () => {}, focus: () => {} });
    }, []);
    return (
      <textarea aria-label={p.label} value={p.value} onChange={(e) => p.onChange(e.target.value)} />
    );
  },
}));
vi.mock("@/components/sql/result-chart", () => ({
  default: ({ label }: { label: string }) => <div role="img" aria-label={label} />,
}));

const PATH = "/acme/app/production/sql";
const writer = () =>
  me({
    orgs: [
      org("acme", [
        project(
          "app",
          [env("production", "production")],
          ["sql:read", "pii:read", "insights:read", "insights:write"],
        ),
      ]),
    ],
  });

const schema = () => ({
  views: [
    {
      name: "events",
      columns: [
        { name: "event", type: "String" },
        { name: "timestamp", type: "DateTime64(3)" },
        { name: "user_id", type: "String" },
      ],
    },
    { name: "users", columns: [{ name: "user_id", type: "String" }] },
  ],
  properties: [{ scope: "event", key: "plan", type: "String" }],
  group_types: [],
  cohorts: [{ id: "coh_1", name: "Power users" }],
});

const STATE: BuilderState = {
  source: "events",
  filters: { all: [{ ref: "events.timestamp", op: "in_last", value: { n: 7, unit: "day" } }] },
  summarize: { measures: [{ fn: "count" }], bucket: { ref: "events.timestamp", unit: "day" } },
  sort: [{ ref: "day", dir: "asc" }],
  limit: 500,
};

/** A stand-in for `sql.build`: one line per part, so tests can read what was built. */
function print(s: BuilderState): string {
  const where = s.filters ? `\nWHERE ${JSON.stringify(s.filters)}` : "";
  return `SELECT count() AS count\nFROM ${s.source}${where}\nLIMIT ${s.limit ?? 100}`;
}

const result = () => ({
  columns: [
    { name: "day", type: "DateTime" },
    { name: "count", type: "UInt64" },
  ],
  rows: [
    ["2026-12-01 00:00:00", 12],
    ["2026-12-02 00:00:00", 7],
  ],
  sql: "SELECT …",
  meta: { query_id: "q1", query_ms: 3, rows_read: 10, bytes_read: 100, truncated: false },
});

function setup(ops: Record<string, (i: Record<string, unknown>) => unknown> = {}, m = writer()) {
  return mockApi({
    requests: signedIn(m),
    ops: {
      "sql.schema": schema,
      "sql.history": () => ({ runs: [], next: null }),
      "insights.list": () => ({ insights: [] }),
      "sql.build": (i) => {
        const state = i.state as BuilderState;
        return {
          query: print(state),
          state,
          sql: "SELECT …",
          params: {},
          referenced_views: [state.source],
          relations: [
            {
              id: "events.user",
              name: "user",
              label: "their user",
              kind: "sugar",
              to: "users",
              key: null,
            },
          ],
        };
      },
      "sql.estimate": () => ({ rows: 10, marks: 1, parts: 1 }),
      "sql.query": () => result(),
      "sql.unbuild": () => ({ fits: true, state: STATE, reasons: [] }),
      ...ops,
    },
  });
}

/** Opens the page on the Builder tab with `state` (the draft the page keeps per env). */
function inBuilder(state: BuilderState = STATE) {
  localStorage.setItem(
    "ket:sql:draft:env_production",
    JSON.stringify({ query: "", dialect: "ketql", mode: "builder", builder: state }),
  );
}

const calls = (api: ReturnType<typeof setup>, name: string) =>
  api.calls.filter((c) => c.name === name);

beforeEach(() => {
  builderTiming.debounceMs = 0;
  sqlTiming.pollMs = 0;
});
afterEach(() => vi.restoreAllMocks());

describe("query builder", () => {
  it("builds the state, previews at most 100 rows and announces the row count", async () => {
    inBuilder();
    const api = setup();
    const r = renderRoute(PATH, { api });
    expect(await r.findByText("Preview: 2 rows")).toBeTruthy();
    expect(r.getByRole("tab", { name: "Builder", selected: true })).toBeTruthy();
    expect(calls(api, "sql.build")[0].input).toEqual({ env_id: "env_production", state: STATE });
    const run = calls(api, "sql.query")[0].input as { query: string; dialect: string };
    expect(run.dialect).toBe("ketql");
    expect(run.query.endsWith("\nLIMIT 100")).toBe(true);
    // the live region is one persistent element
    expect(r.getByText("Preview: 2 rows").getAttribute("aria-live")).toBe("polite");
  });

  it("runs the full query with Ctrl+Enter from a chip", async () => {
    inBuilder();
    const api = setup();
    const r = renderRoute(PATH, { api });
    await r.findByText("Preview: 2 rows");
    const chip = r.getByRole("button", { name: "Count" });
    fireEvent.keyDown(chip, { key: "Enter", ctrlKey: true });
    await waitFor(() => expect(calls(api, "sql.query")).toHaveLength(2));
    expect(
      (calls(api, "sql.query")[1].input as { query: string }).query.endsWith("\nLIMIT 500"),
    ).toBe(true);
    expect(await r.findByText("2 rows", { selector: "p[role=status]" })).toBeTruthy();
  });

  it("removes a focused chip with Backspace and rebuilds without it", async () => {
    inBuilder();
    const api = setup();
    const r = renderRoute(PATH, { api });
    await r.findByText("Preview: 2 rows");
    const chip = r.getByRole("button", { name: "timestamp in the last 7 days" });
    chip.focus();
    fireEvent.keyDown(chip, { key: "Backspace" });
    await waitFor(() => expect(calls(api, "sql.build")).toHaveLength(2));
    expect(
      (calls(api, "sql.build")[1].input as { state: BuilderState }).state.filters,
    ).toBeUndefined();
    expect(r.queryByRole("button", { name: "timestamp in the last 7 days" })).toBeNull();
  });

  it("opens the focused section's add menu with +, and a new condition opens its editor", async () => {
    inBuilder();
    const api = setup();
    const r = renderRoute(PATH, { api });
    await r.findByText("Preview: 2 rows");
    const filter = r.getByRole("group", { name: "Filter" });
    fireEvent.keyDown(
      within(filter).getByRole("button", { name: "timestamp in the last 7 days" }),
      {
        key: "+",
      },
    );
    await r.user.click(await r.findByRole("menuitem", { name: "Condition" }));
    const editor = await r.findByRole("dialog");
    expect(within(editor).getByText("Field")).toBeTruthy();
    expect(within(editor).getByRole("combobox", { name: "Operator" })).toBeTruthy();
    // still empty: nothing new was built
    const last = calls(api, "sql.build").at(-1)?.input as { state: BuilderState } | undefined;
    expect(last?.state.filters).toEqual(STATE.filters);
  });

  it("switching to SQL and back keeps the state", async () => {
    inBuilder();
    const api = setup();
    const r = renderRoute(PATH, { api });
    await r.findByText("Preview: 2 rows");
    await r.user.click(r.getByRole("tab", { name: "SQL" }));
    const ed = (await r.findByRole("textbox", { name: "SQL query" })) as HTMLTextAreaElement;
    expect(ed.value).toBe(print(STATE));
    await r.user.click(r.getByRole("tab", { name: "Builder" }));
    expect(await r.findByRole("button", { name: "Count" })).toBeTruthy();
    expect(r.getByRole("button", { name: "timestamp in the last 7 days" })).toBeTruthy();
    expect(calls(api, "sql.unbuild")).toHaveLength(0);
  });

  it("reads edited SQL back into the builder", async () => {
    const api = setup();
    const r = renderRoute(PATH, { api });
    const ed = (await r.findByRole("textbox", { name: "SQL query" })) as HTMLTextAreaElement;
    fireEvent.change(ed, { target: { value: "SELECT count() FROM events" } });
    await r.user.click(r.getByRole("tab", { name: "Builder" }));
    expect(await r.findByRole("button", { name: "Count" })).toBeTruthy();
    expect(calls(api, "sql.unbuild")[0].input).toEqual({
      env_id: "env_production",
      query: "SELECT count() FROM events",
      dialect: "ketql",
    });
  });

  it("shows a query that does not fit read-only with its first reason", async () => {
    const api = setup({
      "sql.unbuild": () => ({
        fits: false,
        state: null,
        reasons: [{ message: "Uses a window function", line: 1, column: 8, position: 7 }],
      }),
    });
    const r = renderRoute(PATH, { api });
    const ed = (await r.findByRole("textbox", { name: "SQL query" })) as HTMLTextAreaElement;
    fireEvent.change(ed, { target: { value: "SELECT row_number() OVER () FROM events" } });
    await r.user.click(r.getByRole("tab", { name: "Builder" }));
    expect(await r.findByText("This query can't be shown in the builder")).toBeTruthy();
    expect(r.getByText("Line 1, column 8: Uses a window function")).toBeTruthy();
    expect(r.getByText("SELECT row_number() OVER () FROM events")).toBeTruthy();
    expect(r.queryByRole("group", { name: "Filter" })).toBeNull();
    expect(calls(api, "sql.build")).toHaveLength(0);
    await r.user.click(r.getByRole("button", { name: "Edit in SQL" }));
    const back = (await r.findByRole("textbox", { name: "SQL query" })) as HTMLTextAreaElement;
    expect(back.value).toBe("SELECT row_number() OVER () FROM events");
  });

  it("saves as a SQL insight with the builder state", async () => {
    inBuilder();
    const api = setup({
      "insights.create": (i) => ({
        id: "ins_b",
        project_id: "prj_app",
        name: i.name,
        description: null,
        query: i.query,
        view_name: null,
        created_by: "mem_1",
        created_at: "2026-12-01T00:00:00Z",
        updated_at: "2026-12-01T00:00:00Z",
      }),
    });
    const r = renderRoute(PATH, { api });
    await r.findByText("Preview: 2 rows");
    await r.user.click(r.getByRole("button", { name: "Save…" }));
    const dialog = await r.findByRole("dialog");
    fireEvent.change(within(dialog).getByLabelText("Name"), { target: { value: "Daily" } });
    await r.user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(calls(api, "insights.create")).toHaveLength(1));
    expect((calls(api, "insights.create")[0].input as { query: unknown }).query).toEqual({
      kind: "sql",
      dialect: "ketql",
      query: print(STATE),
      viz: { type: "table" },
      builder: STATE,
    });
  });

  it("opens a saved builder insight on the Builder tab", async () => {
    const api = setup({
      "insights.get": () => ({
        id: "ins_b",
        project_id: "prj_app",
        name: "Daily",
        description: null,
        query: {
          kind: "sql",
          dialect: "ketql",
          query: print(STATE),
          viz: { type: "table" },
          builder: STATE,
        },
        view_name: null,
        created_by: "mem_1",
        created_at: "2026-12-01T00:00:00Z",
        updated_at: "2026-12-01T00:00:00Z",
      }),
    });
    const r = renderRoute(`${PATH}?insight=ins_b`, { api });
    expect(await r.findByRole("tab", { name: "Builder", selected: true })).toBeTruthy();
    expect(await r.findByRole("button", { name: "Count" })).toBeTruthy();
  });

  it("asks before previewing a query that reads over a billion rows", async () => {
    inBuilder();
    const api = setup({ "sql.estimate": () => ({ rows: 2_000_000_000, marks: 1, parts: 1 }) });
    const r = renderRoute(PATH, { api });
    expect(await r.findByText(/This preview reads about/)).toBeTruthy();
    expect(calls(api, "sql.query")).toHaveLength(0);
    await r.user.click(r.getByRole("button", { name: "Run anyway" }));
    expect(await r.findByText("Preview: 2 rows")).toBeTruthy();
  });

  it("shows the build error", async () => {
    inBuilder();
    const api = setup({
      "sql.build": () => {
        throw Object.assign(new Error("filters.all.0.value: is a number"), {
          code: "invalid_input",
        });
      },
    });
    const r = renderRoute(PATH, { api });
    expect(await r.findByText("The query can't be built")).toBeTruthy();
  });
});
