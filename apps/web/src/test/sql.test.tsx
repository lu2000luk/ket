// /sql page (08 §2.5, 02 §10.7, §10.9) against the mocked API client. Monaco and uPlot need a real browser, so the
// editor is a textarea speaking the same props and the chart a labelled div.
import { fireEvent, waitFor, within } from "@testing-library/react";
import { useEffect, useRef } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { SqlEditorProps } from "@/components/sql/sql-editor";
import { ApiError } from "@/lib/api";
import { sqlTiming } from "@/routes/$org.$project.$env.sql";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/sql/sql-editor", () => ({
  default: function FakeEditor(p: SqlEditorProps) {
    const live = useRef(p);
    live.current = p;
    // biome-ignore lint/correctness/useExhaustiveDependencies: once, like the real editor
    useEffect(() => {
      p.onReady?.({
        insert: (s) => live.current.onChange(live.current.value + s),
        setText: () => {},
        focus: () => {},
      });
    }, []);
    return (
      <textarea
        aria-label={p.label}
        aria-describedby={p.describedBy}
        value={p.value}
        data-error={p.error ? `${p.error.line}:${p.error.column}` : ""}
        data-dialect={p.dialect}
        data-active={p.active}
        onChange={(e) => p.onChange(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter" && e.ctrlKey) p.onRun();
        }}
      />
    );
  },
}));
vi.mock("@/components/sql/result-chart", () => ({
  default: ({ label }: { label: string }) => <div role="img" aria-label={label} />,
}));

const PATH = "/acme/app/production/sql";
// the default fixture plus insights:write (save, delete)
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
      ],
    },
    { name: "users", columns: [{ name: "user_id", type: "String" }] },
  ],
  properties: [{ scope: "event", key: "$os", type: "String" }],
  group_types: [],
  cohorts: [{ id: "coh_1", name: "Power users" }],
});

const result = (
  rows: unknown[][] = [
    ["signup", 12],
    ["login", 7],
  ],
) => ({
  columns: [
    { name: "event", type: "String" },
    { name: "n", type: "UInt64" },
  ],
  rows,
  sql: "SELECT `event`, count() FROM `ket_sql`.`events`",
  meta: {
    query_id: "q1",
    query_ms: 31,
    rows_read: 812,
    bytes_read: 4096,
    row_limit: 10000,
    truncated: false,
  },
});

const history = () => ({
  runs: [
    {
      id: "sqh_1",
      query: "SELECT 42 AS answer",
      dialect: "clickhouse",
      status: "ok",
      error_code: null,
      duration_ms: 5,
      rows: 1,
      ran_at: "2026-11-20T10:00:00Z",
    },
  ],
  next: null,
});

const insight = (over: Record<string, unknown> = {}) => ({
  id: "ins_1",
  project_id: "prj_app",
  name: "Signups by plan",
  description: "for the weekly review",
  query: {
    kind: "sql",
    dialect: "ketql",
    query: "SELECT {plan:String} AS p",
    params: { plan: { type: "String", default: "pro" } },
    viz: { type: "table" },
  },
  view_name: "signups",
  created_by: "mem_1",
  created_at: "2026-11-01T00:00:00Z",
  updated_at: "2026-11-01T00:00:00Z",
  ...over,
});

function setup(ops: Record<string, (i: Record<string, unknown>) => unknown> = {}, m = me()) {
  return mockApi({
    requests: signedIn(m),
    ops: {
      "sql.schema": schema,
      "sql.history": history,
      "insights.list": () => ({ insights: [insight()] }),
      "sql.query": () => result(),
      ...ops,
    },
  });
}

async function editor(r: ReturnType<typeof renderRoute>) {
  return (await r.findByRole("textbox", { name: "SQL query" })) as HTMLTextAreaElement;
}

function type(el: HTMLTextAreaElement, value: string) {
  fireEvent.change(el, { target: { value } });
}

beforeEach(() => {
  sqlTiming.pollMs = 0;
  sqlTiming.waitMs = 2000;
});
afterEach(() => vi.restoreAllMocks());

describe("SQL editor", () => {
  it("needs sql:read", async () => {
    const m = me({
      orgs: [org("acme", [project("app", [env("production", "production")], ["events:read"])])],
    });
    const r = renderRoute(PATH, { api: setup({}, m) });
    expect(await r.findByText("No access")).toBeTruthy();
  });

  it("needs pii:read to run raw SQL", async () => {
    const m = me({
      orgs: [org("acme", [project("app", [env("production", "production")], ["sql:read"])])],
    });
    const r = renderRoute(PATH, { api: setup({}, m) });
    expect(await r.findByText(/also needs the pii:read permission/)).toBeTruthy();
  });

  it("ignores Ctrl+Enter while a query runs", async () => {
    sqlTiming.pollMs = 60_000;
    const api = setup({ "sql.query": () => ({ status: "running", query_id: "qry_1" }) });
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.findByRole("button", { name: "Cancel" });
    fireEvent.keyDown(ed, { key: "Enter", ctrlKey: true });
    expect(api.calls.filter((c) => c.name === "sql.query")).toHaveLength(1);
  });

  it("kills the running query in ClickHouse when the page goes away", async () => {
    sqlTiming.pollMs = 60_000;
    const api = setup({
      "sql.query": () => ({ status: "running", query_id: "qry_7" }),
      "sql.query_cancel": () => ({ query_id: "qry_7", status: "cancelled" }),
    });
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.findByRole("button", { name: "Cancel" });
    r.unmount();
    expect(api.calls.find((c) => c.name === "sql.query_cancel")?.input).toEqual({
      env_id: "env_production",
      query_id: "qry_7",
    });
  });

  it("cancel during the first wait still kills the query once its id arrives", async () => {
    let answer: (v: unknown) => void = () => {};
    const api = setup({
      "sql.query": () => new Promise((res) => (answer = res)),
      "sql.query_cancel": () => ({ query_id: "qry_3", status: "cancelled" }),
    });
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.user.click(await r.findByRole("button", { name: "Cancel" }));
    expect(await r.findByText("Query cancelled.")).toBeTruthy();
    answer({ status: "running", query_id: "qry_3" });
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "sql.query_cancel")?.input).toEqual({
        env_id: "env_production",
        query_id: "qry_3",
      }),
    );
  });

  it("says so when a query returns columns but no rows", async () => {
    const r = renderRoute(PATH, { api: setup({ "sql.query": () => result([]) }) });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    expect(await r.findByText("The query returned no rows.")).toBeTruthy();
    expect(r.queryByRole("table")).toBeNull();
  });

  it("hides the estimate and translated SQL once the query changes", async () => {
    const api = setup({
      "sql.estimate": () => ({ rows: 10, marks: 1, parts: 1 }),
      "sql.translate": () => ({ sql: "SELECT 'A'", params: {}, referenced_views: [] }),
    });
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    await r.user.click(r.getByRole("button", { name: "Estimate" }));
    await r.findByText(/Reads about 10 rows/);
    await r.user.click(r.getByRole("button", { name: "Show ClickHouse SQL" }));
    await r.findByText("SELECT 'A'");
    type(ed, "SELECT 'B'");
    expect(r.queryByText("SELECT 'A'")).toBeNull();
    expect(r.queryByText(/Reads about 10 rows/)).toBeNull();
  });

  it("runs a query async-first and shows rows and stats; Ctrl+Enter runs too", async () => {
    const api = setup();
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    type(ed, "SELECT event, count() AS n FROM events GROUP BY event");
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    const table = await r.findByRole("table");
    expect(within(table).getByText("signup")).toBeTruthy();
    expect(r.getByText("2 rows")).toBeTruthy();
    expect(r.getByText("812 rows read")).toBeTruthy();
    const call = api.calls.find((c) => c.name === "sql.query");
    expect(call?.input).toMatchObject({
      env_id: "env_production",
      query: "SELECT event, count() AS n FROM events GROUP BY event",
      dialect: "ketql",
      async: true,
      wait_ms: 2000,
    });

    fireEvent.keyDown(ed, { key: "Enter", ctrlKey: true });
    await waitFor(() => expect(api.calls.filter((c) => c.name === "sql.query")).toHaveLength(2));
  });

  it("polls a running query to its result with progress", async () => {
    let polls = 0;
    const api = setup({
      "sql.query": () => ({ status: "running", query_id: "qry_1" }),
      "sql.query_result": () =>
        ++polls < 2
          ? {
              query_id: "qry_1",
              status: "running",
              progress: { read_rows: 10, total_rows_approx: 100, fraction: 0.1 },
            }
          : { query_id: "qry_1", status: "done", result: result([["purchase", 3]]) },
    });
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    expect(await r.findByText("purchase")).toBeTruthy();
    expect(api.calls.filter((c) => c.name === "sql.query_result")[0].input).toEqual({
      env_id: "env_production",
      query_id: "qry_1",
    });
  });

  it("cancels a running query in ClickHouse", async () => {
    sqlTiming.pollMs = 60_000;
    const api = setup({
      "sql.query": () => ({ status: "running", query_id: "qry_9" }),
      "sql.query_cancel": () => ({ query_id: "qry_9", status: "cancelled" }),
    });
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.user.click(await r.findByRole("button", { name: "Cancel" }));
    expect(await r.findByText("Query cancelled.")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "sql.query_cancel")?.input).toEqual({
      env_id: "env_production",
      query_id: "qry_9",
    });
  });

  it("switches the dialect in place: same editor, same text, the Tab hint shows with editor focus and is announced", async () => {
    const api = setup();
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    type(ed, "SELECT 42");
    const calls = api.calls.length;
    for (const name of ["ClickHouse", "KetQL"]) {
      await r.user.click(r.getByRole("combobox", { name: "Dialect" }));
      await r.user.click(await r.findByRole("option", { name }));
    }
    expect(await editor(r)).toBe(ed);
    expect(ed.value).toBe("SELECT 42");
    expect(api.calls.length).toBe(calls);
    const hint = document.getElementById(ed.getAttribute("aria-describedby") ?? "");
    expect(hint?.textContent).toMatch(/^Tab indents in the editor/);
    expect(hint?.className).toMatch(/^sr-only .*group-focus-within\/editor:not-sr-only/);
  });

  it("marks the error position and suggests raw mode for parse errors", async () => {
    const api = setup({
      "sql.query": () => {
        throw new ApiError(422, "invalid_input", "unexpected token at 2:5", { line: 2, column: 5 });
      },
    });
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    expect(await r.findByText("Query failed")).toBeTruthy();
    expect(r.getByText(/switch the dialect to ClickHouse/)).toBeTruthy();
    expect(ed.dataset.error).toBe("2:5");
  });

  it("estimates and shows the translated SQL", async () => {
    const api = setup({
      "sql.estimate": () => ({ rows: 1200000, marks: 150, parts: 4 }),
      "sql.translate": () => ({
        sql: "SELECT `event` FROM `ket_sql`.`events`",
        params: {},
        referenced_views: ["events"],
      }),
    });
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: "Estimate" }));
    expect(await r.findByText("Reads about 1,200,000 rows (150 granules, 4 parts)")).toBeTruthy();
    await r.user.click(r.getByRole("button", { name: "Show ClickHouse SQL" }));
    expect(await r.findByText("SELECT `event` FROM `ket_sql`.`events`")).toBeTruthy();
    expect(r.getByText("Views read: events")).toBeTruthy();
  });

  it("downloads the result as CSV", async () => {
    const created = vi.fn(() => "blob:1");
    vi.stubGlobal(
      "URL",
      Object.assign(URL, { createObjectURL: created, revokeObjectURL: vi.fn() }),
    );
    const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {});
    const api = setup({
      "sql.download": () => ({
        format: "csv",
        content_type: "text/csv",
        content: "event,n\nsignup,12\n",
        rows: 1,
        truncated: false,
      }),
    });
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: "Download" }));
    await r.user.click(await r.findByRole("menuitem", { name: "CSV" }));
    await waitFor(() => expect(click).toHaveBeenCalled());
    expect(api.calls.find((c) => c.name === "sql.download")?.input).toMatchObject({
      format: "csv",
    });
    expect(created).toHaveBeenCalled();
  });

  it("binds typed params and KetQL variables", async () => {
    const api = setup();
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    type(
      ed,
      "SELECT count() FROM events WHERE properties.plan = {plan:String} AND timestamp >= {date_from}",
    );
    fireEvent.change(await r.findByRole("textbox", { name: /plan/ }), { target: { value: "pro" } });
    fireEvent.change(r.getByLabelText("From"), { target: { value: "2026-11-01" } });
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.findByRole("table");
    expect(api.calls.find((c) => c.name === "sql.query")?.input).toMatchObject({
      params: { plan: "pro" },
      variables: { date_from: "2026-11-01" },
    });
  });

  it("binds the {filters} variable from the filter builder", async () => {
    const api = setup({
      "events.list_definitions": () => ({ definitions: [] }),
      "events.list_properties": () => ({ properties: [{ key: "plan" }] }),
    });
    const r = renderRoute(PATH, { api });
    type(await editor(r), "SELECT count() FROM events WHERE {filters}");
    await r.user.click(await r.findByRole("button", { name: "Add Filters" }));
    fireEvent.change(r.getByRole("combobox", { name: "Property" }), { target: { value: "plan" } });
    fireEvent.change(r.getByRole("textbox", { name: "Value" }), { target: { value: "pro" } });
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.findByRole("table");
    expect(api.calls.find((c) => c.name === "sql.query")?.input).toMatchObject({
      variables: { filters: [{ scope: "event", prop: "plan", op: "eq", value: "pro" }] },
    });
  });

  it("schema browser inserts columns and sample values", async () => {
    const api = setup({
      "sql.column_values": () => ({ values: [{ value: "$pageview", count: 5400 }] }),
    });
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    type(ed, "SELECT ");
    await r.user.click(await r.findByRole("button", { name: "events" }));
    await r.user.click(await r.findByRole("button", { name: "Insert event" }));
    expect(ed.value).toBe("SELECT event");
    await r.user.click(r.getByRole("button", { name: "Values of event" }));
    await r.user.click(await r.findByRole("button", { name: /\$pageview/ }));
    expect(ed.value).toBe("SELECT event'$pageview'");
    expect(api.calls.find((c) => c.name === "sql.column_values")?.input).toEqual({
      env_id: "env_production",
      view: "events",
      column: "event",
    });
  });

  it("history reopens an earlier query", async () => {
    const r = renderRoute(PATH, { api: setup() });
    const ed = await editor(r);
    await r.user.click(r.getByRole("tab", { name: "History" }));
    await r.user.click(await r.findByRole("button", { name: /Open query run/ }));
    expect(ed.value).toBe("SELECT 42 AS answer");
  });

  it("saves a query as a SQL insight and view, then opens it by URL", async () => {
    const api = setup(
      {
        "insights.create": (i) =>
          insight({ id: "ins_new", name: i.name, view_name: i.view_name, query: i.query }),
        "insights.get": () => insight({ id: "ins_new", name: "Weekly", view_name: "weekly" }),
      },
      writer(),
    );
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    type(ed, "SELECT 1");
    await r.user.click(r.getByRole("button", { name: "Save…" }));
    const dialog = await r.findByRole("dialog");
    fireEvent.change(within(dialog).getByLabelText("Name"), { target: { value: "Weekly" } });
    fireEvent.change(within(dialog).getByLabelText("View name (optional)"), {
      target: { value: "weekly" },
    });
    await r.user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(r.router.state.location.search).toEqual({ insight: "ins_new" }));
    expect(api.calls.find((c) => c.name === "insights.create")?.input).toEqual({
      project_id: "prj_app",
      name: "Weekly",
      description: "",
      view_name: "weekly",
      query: { kind: "sql", dialect: "ketql", query: "SELECT 1", viz: { type: "table" } },
    });
    expect(await r.findByRole("heading", { level: 1, name: /Weekly/ })).toBeTruthy();
  });

  it("a deep link to a builder insight opens the builder", async () => {
    const api = setup(
      { "insights.get": () => insight({ query: { kind: "trends", series: [] } }) },
      writer(),
    );
    const r = renderRoute(`${PATH}?insight=ins_1`, { api });
    await waitFor(() =>
      expect(r.router.state.location.pathname).toBe("/acme/app/production/insights/ins_1"),
    );
  });

  it("a deep link opens a saved query with its param defaults and can delete it", async () => {
    const api = setup(
      { "insights.get": () => insight(), "insights.delete": () => undefined },
      writer(),
    );
    const r = renderRoute(`${PATH}?insight=ins_1`, { api });
    expect(await r.findByRole("heading", { name: /Signups by plan/ })).toBeTruthy();
    await waitFor(async () => expect((await editor(r)).value).toBe("SELECT {plan:String} AS p"));
    expect((r.getByRole("textbox", { name: /plan/ }) as HTMLInputElement).value).toBe("pro");
    await r.user.click(r.getByRole("button", { name: "More query actions" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Delete" }));
    const dlg = await r.findByRole("alertdialog");
    expect(within(dlg).getByText(/read the view signups stop working/)).toBeTruthy();
    await r.user.click(within(dlg).getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(r.router.state.location.search).toEqual({}));
    expect(api.calls.find((c) => c.name === "insights.delete")?.input).toEqual({
      project_id: "prj_app",
      id: "ins_1",
    });
  });

  it("charts a result with the default viz", async () => {
    const r = renderRoute(PATH, { api: setup() });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.findByRole("table");
    await r.user.click(r.getByRole("tab", { name: "Chart" }));
    // a text x column draws a bar list
    expect(await r.findByRole("figure", { name: "Chart of n by event" })).toBeTruthy();
  });

  it("keeps a picked chart across tab switches and saves it with the insight", async () => {
    const api = setup(
      {
        "insights.create": (i) => insight({ id: "ins_new", name: i.name, query: i.query }),
        "insights.get": () => insight({ id: "ins_new", name: "Top" }),
      },
      writer(),
    );
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.findByRole("table");
    await r.user.click(r.getByRole("tab", { name: "Chart" }));
    await r.user.click(r.getByRole("combobox", { name: "Chart" }));
    await r.user.click(await r.findByRole("option", { name: "Pie" }));
    await r.user.click(r.getByRole("tab", { name: "Table" }));
    await r.user.click(r.getByRole("tab", { name: "Chart" }));
    expect(r.getByRole("combobox", { name: "Chart" }).textContent).toContain("Pie");
    await r.user.click(r.getByRole("button", { name: "Save…" }));
    const dialog = await r.findByRole("dialog");
    fireEvent.change(within(dialog).getByLabelText("Name"), { target: { value: "Top" } });
    await r.user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "insights.create")?.input).toMatchObject({
        query: { viz: { type: "pie", x: "event", y: ["n"] } },
      }),
    );
  });

  it("offers KetQL and the active backend's dialect only, raw DuckDB disabled until the server runs it", async () => {
    const api = setup({ "sql.schema": () => ({ ...schema(), dialect: "duckdb" }) });
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    await waitFor(() => expect(ed.dataset.active).toBe("duckdb"));
    expect(ed.dataset.dialect).toBe("ketql");
    expect(r.getByText("Column types are DuckDB types.")).toBeTruthy();
    await r.user.click(r.getByRole("combobox", { name: "Dialect" }));
    expect((await r.findAllByRole("option")).map((o) => o.textContent)).toEqual([
      "KetQL",
      "DuckDB",
    ]);
    // sql.query accepts only ketql | clickhouse until #194/#197: a raw DuckDB run would be a 422
    expect(r.getByRole("option", { name: "DuckDB" }).getAttribute("aria-disabled")).toBe("true");
    await r.user.keyboard("{Escape}");
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.findByRole("table");
    expect(api.calls.find((c) => c.name === "sql.query")?.input).toMatchObject({
      dialect: "ketql",
    });
  });

  it("keeps a stored raw dialect in the draft while the backend is still unknown", async () => {
    const key = "ket:sql:draft:env_production";
    localStorage.setItem(key, JSON.stringify({ query: "SELECT 1", dialect: "duckdb" }));
    const api = setup({ "sql.schema": () => new Promise(() => {}) });
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    expect(ed.dataset.dialect).toBe("ketql");
    type(ed, "SELECT 2");
    await waitFor(() =>
      expect(JSON.parse(localStorage.getItem(key) ?? "{}").query).toBe("SELECT 2"),
    );
    expect(JSON.parse(localStorage.getItem(key) ?? "{}").dialect).toBe("duckdb");
    localStorage.removeItem(key);
  });

  it("flags a saved raw query of another backend and opens it as KetQL", async () => {
    const old = insight({
      query: { kind: "sql", dialect: "clickhouse", query: "SELECT uniq(user_id) FROM events" },
      view_name: null,
    });
    const api = setup({
      "sql.schema": () => ({ ...schema(), dialect: "doris" }),
      "insights.get": () => old,
      "insights.list": () => ({ insights: [old, insight({ id: "ins_2", name: "Fine" })] }),
    });
    const r = renderRoute(`${PATH}?insight=ins_1`, { api });
    expect(await r.findByText("Rewrite needed")).toBeTruthy();
    expect(r.getByText(/saved as ClickHouse SQL, but this instance now runs Doris/)).toBeTruthy();
    const ed = await editor(r);
    await waitFor(() => expect(ed.value).toBe("SELECT uniq(user_id) FROM events"));
    expect(ed.dataset.dialect).toBe("ketql");
    await r.user.click(r.getByRole("tab", { name: "Saved" }));
    const list = await r.findByRole("list", { name: "Saved" });
    expect(within(list).getAllByText("Needs rewrite")).toHaveLength(1);
  });

  it("shows no rewrite banner for a raw query of the active backend", async () => {
    const api = setup({
      "insights.get": () =>
        insight({ query: { kind: "sql", dialect: "clickhouse", query: "SELECT 1" } }),
    });
    const r = renderRoute(`${PATH}?insight=ins_1`, { api });
    expect(await r.findByRole("heading", { name: /Signups by plan/ })).toBeTruthy();
    await waitFor(async () => expect((await editor(r)).dataset.dialect).toBe("clickhouse"));
    expect(r.queryByText("Rewrite needed")).toBeNull();
  });
});

describe("SQL editor chart actions", () => {
  async function chart(r: ReturnType<typeof renderRoute>) {
    await editor(r);
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.findByRole("table");
    await r.user.click(r.getByRole("tab", { name: "Chart" }));
    await r.findByRole("figure");
  }

  it("saves the drawn chart as a new insight", async () => {
    const api = setup(
      {
        "insights.create": (i) => insight({ id: "ins_new", name: i.name, query: i.query }),
        "insights.get": () => insight({ id: "ins_new", name: "Top" }),
      },
      writer(),
    );
    const r = renderRoute(PATH, { api });
    await chart(r);
    await r.user.click(r.getByRole("button", { name: "Save as insight" }));
    const dialog = await r.findByRole("dialog");
    fireEvent.change(within(dialog).getByLabelText("Name"), { target: { value: "Top" } });
    await r.user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() => expect(r.router.state.location.search).toEqual({ insight: "ins_new" }));
    expect(api.calls.find((c) => c.name === "insights.create")?.input).toMatchObject({
      name: "Top",
      query: { kind: "sql", viz: { x: "event", y: ["n"] } },
    });
  });

  it("adds an unsaved result to a dashboard as a new insight", async () => {
    const api = setup(
      {
        "dashboards.list": () => ({
          dashboards: [{ id: "dsh_1", name: "Growth", tiles: [], variables: {} }],
          next: null,
        }),
        "insights.create": (i) => insight({ id: "ins_new", name: i.name, query: i.query }),
        "dashboards.add_tile": () => ({ id: "dsh_1", name: "Growth", tiles: [], variables: {} }),
      },
      writer(),
    );
    const r = renderRoute(PATH, { api });
    await chart(r);
    await r.user.click(r.getByRole("button", { name: "Add to dashboard…" }));
    const dialog = await r.findByRole("dialog");
    fireEvent.change(within(dialog).getByLabelText("Insight name"), {
      target: { value: "Top events" },
    });
    await r.user.click(within(dialog).getByRole("button", { name: "Add" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.add_tile")?.input).toEqual({
        project_id: "prj_app",
        id: "dsh_1",
        tile: { type: "insight", insight_id: "ins_new" },
      }),
    );
    expect(api.calls.find((c) => c.name === "insights.create")?.input).toMatchObject({
      name: "Top events",
      query: { kind: "sql", query: expect.any(String), viz: { x: "event", y: ["n"] } },
    });
    expect(await r.findByRole("button", { name: "Open" })).toBeTruthy();
  });

  it("an open insight's chart shows unsaved changes, resets and saves alone", async () => {
    const api = setup(
      {
        "insights.get": () => insight(),
        "insights.update": (i) => insight({ query: i.query }),
      },
      writer(),
    );
    const r = renderRoute(`${PATH}?insight=ins_1`, { api });
    await r.findByRole("heading", { name: /Signups by plan/ });
    await chart(r);
    const panel = r.getByRole("tabpanel", { name: "Chart" });
    expect(within(panel).queryByText("Unsaved chart")).toBeNull();
    await r.user.click(within(panel).getByRole("combobox", { name: "Chart" }));
    await r.user.click(await r.findByRole("option", { name: "Pie" }));
    expect(await within(panel).findByText("Unsaved chart")).toBeTruthy();
    await r.user.click(within(panel).getByRole("button", { name: "Reset" }));
    expect(within(panel).queryByText("Unsaved chart")).toBeNull();
    await r.user.click(within(panel).getByRole("combobox", { name: "Chart" }));
    await r.user.click(await r.findByRole("option", { name: "Pie" }));
    await r.user.click(within(panel).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "insights.update")?.input).toEqual({
        project_id: "prj_app",
        id: "ins_1",
        query: { ...insight().query, viz: { type: "pie", x: "event", y: ["n"] } },
      }),
    );
    await waitFor(() => expect(within(panel).queryByText("Unsaved chart")).toBeNull());
  });
});

// inline query help (15 §8.1): answers open as a diff above the editor; applying one changes only the text
describe("SQL assist", () => {
  const assistant = () =>
    me({
      orgs: [
        org("acme", [
          project(
            "app",
            [env("production", "production")],
            ["sql:read", "pii:read", "insights:read", "agent:read"],
          ),
        ]),
      ],
    });
  const answer = (over: Record<string, unknown> = {}) => ({
    task: "fix",
    target: "editor",
    status: "ok",
    query: "SELECT event, count() AS n\nFROM events\nGROUP BY event",
    dialect: "ketql",
    state: null,
    summary: "GROUP BY named evnt, a typo of the event column.",
    explanation: [],
    confidence: 0.93,
    validated: true,
    repaired: false,
    errors: [],
    estimate: { rows: 81920, marks: 10, parts: 2 },
    baseline_estimate: null,
    escalation: null,
    handoff: null,
    cost_micros: 280,
    ...over,
  });

  it("fixes the failed query from its error and applies the diff without running it", async () => {
    const api = setup(
      {
        "sql.query": () => {
          throw new ApiError(422, "query_failed", "Unknown identifier evnt", {
            line: 3,
            column: 10,
          });
        },
        "sql.assist": () => answer(),
      },
      assistant(),
    );
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    type(ed, "SELECT event, count() AS n\nFROM events\nGROUP BY evnt");
    await r.user.click(r.getByRole("button", { name: /^Run Ctrl/ }));
    await r.user.click(await r.findByRole("button", { name: "Fix" }));

    const region = await r.findByRole("region", { name: "Assist" });
    await within(region).findByText("GROUP BY named evnt, a typo of the event column.");
    expect(within(region).getByText("-GROUP BY evnt")).toBeTruthy();
    expect(within(region).getByText("+GROUP BY event")).toBeTruthy();
    expect(within(region).getByText("Reads about 81,920 rows")).toBeTruthy();
    expect(api.calls.find((c) => c.name === "sql.assist")?.input).toMatchObject({
      env_id: "env_production",
      task: "fix",
      dialect: "ketql",
      query: "SELECT event, count() AS n\nFROM events\nGROUP BY evnt",
      error: { message: "Unknown identifier evnt", line: 3, column: 10 },
    });

    const runs = api.calls.filter((c) => c.name === "sql.query").length;
    await r.user.click(within(region).getByRole("button", { name: "Apply" }));
    expect(ed.value).toBe("SELECT event, count() AS n\nFROM events\nGROUP BY event");
    expect(r.queryByRole("region", { name: "Assist" })).toBeNull();
    expect(api.calls.filter((c) => c.name === "sql.query")).toHaveLength(runs);
  });

  it("explains the query by line ranges", async () => {
    const api = setup(
      {
        "sql.assist": () =>
          answer({
            task: "explain",
            query: null,
            summary: "Events per name.",
            explanation: [
              { from_line: 1, to_line: 1, text: "Counts rows per event." },
              { from_line: 2, to_line: 3, text: "Over every event, one row per name." },
            ],
            estimate: null,
          }),
      },
      assistant(),
    );
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: "Assist" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Explain" }));
    const region = await r.findByRole("region", { name: "Assist" });
    expect(await within(region).findByText("Lines 2–3")).toBeTruthy();
    expect(within(region).getByText("Counts rows per event.")).toBeTruthy();
    expect(within(region).queryByRole("button", { name: "Apply" })).toBeNull();
  });

  it("writes from a description and offers the agent panel when unsure", async () => {
    const api = setup(
      {
        "sql.assist": (i) =>
          answer({
            task: "write",
            status: "low_confidence",
            confidence: 0.4,
            escalation: "low_confidence",
            handoff: { message: `Write the query for: ${String(i.prompt)}` },
          }),
      },
      assistant(),
    );
    const r = renderRoute(PATH, { api });
    await editor(r);
    await r.user.click(r.getByRole("button", { name: "Assist" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Write a query" }));
    const box = await r.findByRole("textbox", { name: "Write a query" });
    await r.user.type(box, "drop-off per onboarding step{Enter}");
    const region = await r.findByRole("region", { name: "Assist" });
    expect(await within(region).findByText("Low confidence")).toBeTruthy();
    expect(
      within(region).getByRole("button", { name: "Continue in the agent panel" }),
    ).toBeTruthy();
    expect(api.calls.find((c) => c.name === "sql.assist")?.input).toMatchObject({
      task: "write",
      prompt: "drop-off per onboarding step",
    });
  });

  it("converts to another dialect and switches the editor to it on apply", async () => {
    const api = setup(
      {
        "sql.assist": () =>
          answer({
            task: "convert",
            query: "SELECT 1 AS one",
            dialect: "clickhouse",
            validated: true,
            estimate: null,
          }),
      },
      assistant(),
    );
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    await r.user.click(r.getByRole("button", { name: "Assist" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Convert to ClickHouse" }));
    const region = await r.findByRole("region", { name: "Assist" });
    await r.user.click(await within(region).findByRole("button", { name: "Apply" }));
    expect(ed.value).toBe("SELECT 1 AS one");
    expect(ed.dataset.dialect).toBe("clickhouse");
  });

  it("is hidden without agent:read", async () => {
    const r = renderRoute(PATH, { api: setup({}, writer()) });
    await editor(r);
    expect(r.queryByRole("button", { name: "Assist" })).toBeNull();
  });
});

// 15 §8.2 (#295): the side panel's conversation attaches the editor as the `sql` workspace, and the agent's
// workspace_propose card is a diff against the editor that "Accept into editor" applies without running it
describe("SQL agent helper", () => {
  const helperMe = () =>
    me({
      orgs: [
        org("acme", [
          project(
            "app",
            [env("production", "production")],
            ["sql:read", "pii:read", "insights:read", "agent:read", "agent:write"],
          ),
        ]),
      ],
    });
  const agentRun = (status: string) => ({
    id: "agr_h",
    env_id: "env_production",
    member_id: "mem_1",
    status,
    mode: "ask",
    plan_first: false,
    model_mode: "smart",
    model_alias: "ket.agent.smart",
    title: "Top events",
    last_seq: 0,
    turns: 1,
    tool_calls: 1,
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
  const aev = (seq: number, type: string, payload: Record<string, unknown>) => ({
    seq,
    at: 1_795_000_000_000 + seq * 1000,
    type,
    payload,
  });
  const OLD = "SELECT event, count() AS n\nFROM events\nGROUP BY event";
  const NEXT = `${OLD}\nLIMIT 5`;

  it("attaches the editor to a new conversation instead of the insert target", async () => {
    localStorage.setItem("ket:agent:open", "1");
    const api = setup(
      {
        "agent.runs_create": () => agentRun("running"),
        "agent.events_list": () => ({ run: agentRun("running"), events: [], last_seq: 0 }),
      },
      helperMe(),
    );
    const r = renderRoute(PATH, { api });
    type(await editor(r), OLD);
    await r.user.type(await r.findByLabelText("Message the agent"), "only the top 5{Enter}");
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "agent.runs_create")?.input).toMatchObject({
        workspace: { kind: "sql", query: OLD, dialect: "ketql" },
      }),
    );
    const input = api.calls.find((c) => c.name === "agent.runs_create")?.input as {
      page_context?: Record<string, unknown>;
    };
    expect(input.page_context?.selection).toBeUndefined();
  });

  it("caps the attached query at the Op's 256 KiB limit", async () => {
    localStorage.setItem("ket:agent:open", "1");
    const api = setup(
      {
        "agent.runs_create": () => agentRun("running"),
        "agent.events_list": () => ({ run: agentRun("running"), events: [], last_seq: 0 }),
      },
      helperMe(),
    );
    const r = renderRoute(PATH, { api });
    type(await editor(r), `SELECT 1 -- ${"x".repeat(300_000)}`);
    await r.user.type(await r.findByLabelText("Message the agent"), "why{Enter}");
    await waitFor(() => expect(api.calls.find((c) => c.name === "agent.runs_create")).toBeTruthy());
    const input = api.calls.find((c) => c.name === "agent.runs_create")?.input as {
      workspace: { query: string };
    };
    expect(input.workspace.query).toHaveLength(262_144);
  });

  it("shows a proposed query as a diff and accepts it into the editor without running it", async () => {
    localStorage.setItem("ket:agent:open", "1");
    localStorage.setItem("ket:agent:run:env_production", "agr_h");
    let accepted = false;
    const card = {
      proposal_id: "wsp_1",
      call_id: "c1",
      kind: "workspace",
      op: "workspace.propose",
      input: { text: NEXT, dialect: "ketql", summary: "Top 5 events" },
      risk: "read",
      policy: "card",
      dry_run: null,
      undo: "none",
      status: "pending",
    };
    const events = () => [
      aev(1, "msg.user", { text: "only the top 5" }),
      aev(2, "tool.start", {
        call_id: "c1",
        tool: "workspace_propose",
        input: card.input,
        turn: 1,
        risk: "read",
      }),
      aev(3, "proposal.created", { proposal: card }),
      aev(4, "run.status", { status: "awaiting_approval" }),
      ...(accepted
        ? [
            aev(5, "tool.result", { call_id: "c1", ok: true, summary: "accepted", ms: 0 }),
            aev(6, "proposal.resolved", { proposal_id: "wsp_1", status: "applied", ok: true }),
          ]
        : []),
    ];
    const api = setup(
      {
        "agent.events_list": (i) => {
          const all = events();
          return {
            run: agentRun(accepted ? "running" : "awaiting_approval"),
            events: all.filter((e) => e.seq > Number(i.after_seq ?? 0)),
            last_seq: all.length,
          };
        },
        "agent.proposals_decide": () => {
          accepted = true;
          return agentRun("running");
        },
      },
      helperMe(),
    );
    const r = renderRoute(PATH, { api });
    const ed = await editor(r);
    type(ed, OLD);
    expect(await r.findByText("+LIMIT 5")).toBeTruthy();
    expect((await r.findAllByText("Top 5 events")).length).toBeGreaterThan(0);

    await r.user.click(await r.findByRole("button", { name: "Accept into editor" }));
    await waitFor(() => expect(ed.value).toBe(NEXT));
    expect(api.calls.find((c) => c.name === "agent.proposals_decide")?.input).toMatchObject({
      proposal_id: "wsp_1",
      decision: "approve",
    });
    expect(await r.findByText("Accepted into the editor.")).toBeTruthy();
    expect(api.calls.filter((c) => c.name === "sql.query")).toHaveLength(0);
  });
});
