// Grafana JSON import and export (26 §19, #560) against a mocked API: the import dialog (file, mapping, choosing
// tiles, the 50-tile limit), the export dialog, unsupported and imported tiles on a dashboard, and the helpers.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { parseDashboard, rowGroups } from "@/components/dashboards/grafana-import";
import { reducePoints } from "@/components/dashboards/obs-tile";
import { fillPicked, fillSelector } from "@/components/dashboards/params-bar";
import type { OpName } from "@/lib/api";
import { fillTitle } from "@/lib/dashboards";
import { thresholdColor, unitFormat } from "@/lib/grafana-units";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const BASE = "/acme/app/production";
const at = "2026-12-08T10:00:00Z";
const T0 = Date.parse("2026-12-08T09:00:00Z");
const PERMS = ["insights:read", "insights:write", "analytics:read"];

const dashboard = (tiles: unknown[], variables: Record<string, unknown> = {}) => ({
  id: "dsh_1",
  project_id: "prj_app",
  name: "Nodes",
  description: null,
  tiles,
  variables: { range: "24h", ...variables },
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
});

const apiWith = (ops: Partial<Record<OpName, (i: Record<string, unknown>) => unknown>>) =>
  mockApi({
    requests: signedIn(me({ orgs: [org("acme", [project("app", [env("production")], PERMS)])] })),
    ops: {
      "insights.list": () => ({ insights: [] }),
      "dashboards.list": () => ({ dashboards: [dashboard([])], next: null }),
      "dashboards.get": () => dashboard([]),
      "obs.sources": () => ({ sources: [], max_sources: 8 }),
      ...ops,
    },
  });

const tile = (key: string, title: string, over: Record<string, unknown> = {}) => ({
  key,
  section: null,
  panel_type: "timeseries",
  title,
  status: "ok",
  notes: [],
  construct: null,
  tile: { id: key, type: "metric", config: { promql: `up{panel="${key}"}` } },
  ...over,
});
const preview = (tiles: unknown[], mapping = "prometheus") => ({
  name: "Node Exporter",
  datasources: [
    { key: "DS_PROM", name: "Prometheus", type: "prometheus", panels: tiles.length, mapping },
  ],
  tiles,
  variables: {},
  warnings: ["annotations are not imported"],
  max_tiles: 50,
});
const TILES = [
  tile("g1", "CPU", { panel_type: "row" }),
  tile("g2", "Busy"),
  tile("g3", "Trend", {
    status: "unsupported",
    notes: ["holt_winters is not supported"],
    construct: "holt_winters",
  }),
  tile("g4", "Memory", { panel_type: "row" }),
  tile("g5", "Used"),
];
const file = (text: string) => new File([text], "node.json", { type: "application/json" });

describe("Grafana helpers", () => {
  it("formats Grafana units", () => {
    expect(unitFormat("percentunit")?.(0.42)).toBe("42%");
    expect(unitFormat("percent", 1)?.(42)).toBe("42.0%");
    expect(unitFormat("bytes")?.(1536)).toBe("1.5 KiB");
    expect(unitFormat("Bps")?.(2_500_000)).toBe("2.5 MB/s");
    expect(unitFormat("s")?.(0.042)).toBe("42 ms");
    expect(unitFormat("ms")?.(5_400_000)).toBe("1.5 h");
    expect(unitFormat("ns")?.(1500)).toBe("1.5 µs");
    expect(unitFormat("reqps")?.(12)).toBe("12 req/s");
    expect(unitFormat("suffix:jobs")?.(3)).toBe("3 jobs");
    expect(unitFormat(undefined, 2)?.(1)).toBe("1.00");
    expect(unitFormat("bool_yes_no")?.(1)).toBe("Yes");
    // what Ket does not know, prototype keys included, keeps the tile's own format
    for (const u of [undefined, "", "furlongs", "constructor", 7])
      expect(unitFormat(u)).toBe(undefined);
  });

  it("colors a value by the highest threshold it reached", () => {
    const steps = [
      { value: null, color: "green" },
      { value: 85, color: "#d44a3a red" },
      { value: 70, color: "semi-dark-orange" },
    ];
    expect(thresholdColor(steps, 10)).toBe(undefined);
    expect(thresholdColor(steps, 70)).toBe("var(--warning-foreground)");
    expect(thresholdColor(steps, 90)).toBe("var(--destructive-foreground)");
    expect(thresholdColor(undefined, 90)).toBe(undefined);
  });

  it("reduces a series to one value", () => {
    const p: [number, number | null][] = [
      [1, 2],
      [2, 6],
      [3, 4],
      [4, null],
    ];
    expect(
      [undefined, "mean", "max", "min", "sum"].map((c) => reducePoints(p, c as never)),
    ).toEqual([4, 4, 6, 2, 12]);
    expect(reducePoints([[1, null]], "max")).toBe(null);
  });

  it("fills titles and label selectors with the params", () => {
    // biome-ignore lint/suspicious/noTemplateCurlyInString: Grafana's variable syntax
    expect(fillTitle("CPU of $node, ${job} [[x]] for $5", { node: "a|b", job: "" })).toBe(
      "CPU of a + b, All [[x]] for $5",
    );
    const q = 'up{job="$job",env="prod"}';
    expect(fillSelector(q, { job: "node" })).toBe('up{job="node",env="prod"}');
    expect(fillSelector(q, { job: "" })).toBe('up{job=~".*",env="prod"}');
    expect(fillSelector(q, { job: "" }, true)).toBe('up{job=~".+",env="prod"}');
    expect(fillSelector(q, { job: "a.b|c" })).toBe('up{job=~"(a\\\\.b|c)",env="prod"}');
    // a value cannot close the string
    expect(fillSelector(q, { job: 'x"} or up{a="' })).toBe(
      'up{job="x\\"} or up{a=\\"",env="prod"}',
    );
    expect(fillSelector('up{job="$other"}', { job: "x" })).toBe('up{job="$other"}');
  });

  it("matches a picked value as it is written and leaves regexes to who wrote them", () => {
    const sources = {
      mount: { kind: "prom_label", label: "mountpoint", multi: true },
      env: { kind: "options", options: ["prod.*"] },
    } as const;
    const params = { mount: "/mnt/a+b|x (old)", env: "prod.*", job: "node|.*exporter", none: "" };
    const q = 'x{m=~"$mount",e=~"$env",j=~"$job",n="$none"}';
    const picked = 'x{m=~"(/mnt/a\\\\+b|x \\\\(old\\\\))",e=~"$env",j=~"$job",n="$none"}';
    expect(fillPicked({ promql: q }, params, sources as never)).toEqual({ promql: picked });
    expect(
      fillPicked({ queries: [{ lang: "promql", query: q }] }, params, sources as never),
    ).toEqual({ queries: [{ lang: "promql", query: picked }] });
    // a raw literal becomes the quoted one of the same string
    expect(fillPicked({ logql: "{m=~`$mount\\d`}" }, { mount: "a.b" }, sources as never)).toEqual({
      logql: '{m=~"a\\\\.b\\\\d"}',
    });
    const same = { promql: q };
    expect(fillPicked(same, params, undefined)).toBe(same);
    // a picker's own selector: a constant's regex stays one
    expect(fillSelector('up{j=~"$job"}', params, false, sources as never)).toBe(
      'up{j=~"(node|.*exporter)"}',
    );
  });

  it("groups tiles by row and refuses JSON that is no object", () => {
    expect(rowGroups(TILES as never).map((g) => [g.head?.key, g.tiles.map((x) => x.key)])).toEqual([
      ["g1", ["g2", "g3"]],
      ["g4", ["g5"]],
    ]);
    for (const s of ["", "[1]", "null", "{"]) expect(parseDashboard(s)).toBe(null);
  });
});

describe("Import Grafana dashboard", () => {
  it("reads a file, maps the data source, leaves tiles out and opens the dashboard", async () => {
    const api = apiWith({
      "dashboards.import_grafana_preview": (i) =>
        preview(TILES, (i.datasources as Record<string, string>)?.DS_PROM ?? "prometheus"),
      "dashboards.import_grafana": () => dashboard([]),
    });
    const r = renderRoute(`${BASE}/dashboards`, { api });
    await r.user.click(await r.findByRole("button", { name: "Import Grafana dashboard" }));
    const dlg = within(await r.findByRole("dialog"));
    // a file that is no JSON says what to do; nothing is sent
    await r.user.upload(dlg.getByTestId("grafana-file"), file("<html>"));
    expect((await dlg.findByText(/node\.json is not valid JSON/)).textContent).toContain("Export");
    expect(api.calls.some((c) => c.name === "dashboards.import_grafana_preview")).toBe(false);

    await r.user.upload(dlg.getByTestId("grafana-file"), file('{"title":"Node Exporter"}'));
    expect(await dlg.findByText("holt_winters is not supported")).toBeTruthy();
    expect(dlg.getByText("5 of 50 tiles")).toBeTruthy();

    await r.user.click(dlg.getByRole("combobox", { name: "Prometheus" }));
    await r.user.click(await r.findByRole("option", { name: "Ket logs" }));
    await waitFor(() =>
      expect(
        api.calls.filter((c) => c.name === "dashboards.import_grafana_preview").at(-1)?.input,
      ).toMatchObject({ json: { title: "Node Exporter" }, datasources: { DS_PROM: "loki" } }),
    );

    // the row's menu, without a right click
    await r.user.click(dlg.getByRole("button", { name: "Actions for Used" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Leave out the whole row" }));
    expect(dlg.getByText("3 of 50 tiles")).toBeTruthy();
    await r.user.click(dlg.getByRole("checkbox", { name: "Keep Memory" }));

    await r.user.click(dlg.getByRole("button", { name: "Leave out unsupported" }));
    await r.user.click(dlg.getByRole("checkbox", { name: "Keep Memory" }));
    expect(dlg.getByText("2 of 50 tiles")).toBeTruthy();
    await r.user.click(await dlg.findByRole("button", { name: "Import 2 tiles" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.import_grafana")?.input).toEqual({
        project_id: "prj_app",
        env_id: "env_production",
        json: { title: "Node Exporter" },
        datasources: { DS_PROM: "loki" },
        skip: ["g3", "g4", "g5"],
        name: "Node Exporter",
      }),
    );
    expect(await r.findByRole("heading", { name: "Nodes" })).toBeTruthy();
  });

  it("asks to leave tiles out over the limit", async () => {
    const api = apiWith({
      "dashboards.import_grafana_preview": () =>
        preview(Array.from({ length: 53 }, (_, i) => tile(`g${i}`, `Panel ${i}`))),
    });
    const r = renderRoute(`${BASE}/dashboards`, { api });
    await r.user.click(await r.findByRole("button", { name: "Import Grafana dashboard" }));
    const dlg = within(await r.findByRole("dialog"));
    await r.user.click(dlg.getByRole("button", { name: "URL" }));
    await r.user.type(dlg.getByRole("textbox", { name: "Dashboard URL" }), "https://x.dev/1");
    await r.user.click(dlg.getByRole("button", { name: "Preview" }));
    expect(await dlg.findByText("53 of 50 tiles. Leave out 3 more.")).toBeTruthy();
    const go = dlg.getByRole("button", { name: "Import 53 tiles" }) as HTMLButtonElement;
    expect(go.disabled).toBe(true);
    await r.user.click(dlg.getByRole("button", { name: "Keep the first 50" }));
    expect(dlg.getByText("50 of 50 tiles")).toBeTruthy();
    expect(
      (dlg.getByRole("button", { name: "Import 50 tiles" }) as HTMLButtonElement).disabled,
    ).toBe(false);
  });
});

describe("imported tiles and export", () => {
  it("duplicates on the server, with what the import kept", async () => {
    const api = apiWith({ "dashboards.create": () => dashboard([]) });
    const r = renderRoute(`${BASE}/dashboards`, { api });
    await r.user.click(await r.findByRole("button", { name: "Actions for Nodes" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Duplicate" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.create")?.input).toEqual({
        project_id: "prj_app",
        name: "Nodes (copy)",
        from_dashboard_id: "dsh_1",
      }),
    );
  });

  it("fixes the query of an unsupported tile", async () => {
    const api = apiWith({
      "dashboards.get": () =>
        dashboard(
          [
            {
              id: "g3",
              type: "unsupported",
              title: "Trend of $node",
              w: 6,
              h: 3,
              config: {
                reason: "holt_winters is not supported",
                language: "promql",
                query: "holt_winters(up[5m], 0.3, 0.3)",
                tile: "metric",
              },
            },
          ],
          { params: { node: "web-1" } },
        ),
      "dashboards.update": () => dashboard([]),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    expect(await r.findByText("holt_winters is not supported")).toBeTruthy();
    expect(r.getByRole("heading", { name: "Trend of web-1" })).toBeTruthy();
    await r.user.click(r.getByRole("button", { name: "Edit query" }));
    const dlg = within(await r.findByRole("dialog"));
    const q = dlg.getByRole("textbox", { name: "Query 1, PromQL" }) as HTMLTextAreaElement;
    expect(q.value).toBe("holt_winters(up[5m], 0.3, 0.3)");
    await r.user.clear(q);
    await r.user.type(q, "up");
    await r.user.click(dlg.getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.update")?.input).toMatchObject({
        tiles: [
          {
            id: "g3",
            type: "metric",
            title: "Trend of $node",
            config: { source: "local", promql: "up" },
          },
        ],
      }),
    );
  });

  it("draws a value per series in the panel's unit and keeps its display on edit", async () => {
    const viz = { mode: "value", unit: "percentunit", calc: "max", decimals: 0, thresholds: [] };
    const api = apiWith({
      "dashboards.get": () =>
        dashboard([
          {
            id: "g2",
            type: "metric",
            title: "Busy",
            w: 6,
            h: 3,
            viz,
            config: {
              queries: [
                { lang: "promql", query: "a", legend: "{{instance}}" },
                { lang: "logql", query: "b" },
              ],
            },
          },
        ]),
      "obs.tile": () => ({
        type: "metric",
        step_s: 60,
        partial: false,
        sources: [],
        result: {
          series: [
            {
              labels: { instance: "web-1" },
              legend: "web-1",
              points: [
                [T0, 0.71],
                [T0 + 60_000, 0.4],
              ],
            },
            { labels: { level: "error" }, points: [[T0, 0.12]] },
          ],
        },
      }),
      "dashboards.update": () => dashboard([]),
    });
    const r = renderRoute(`${BASE}/dashboards/dsh_1`, { api });
    expect(await r.findByText("71%")).toBeTruthy();
    expect(r.getByText("web-1")).toBeTruthy();
    expect(r.getByText("12%")).toBeTruthy();
    await r.user.click(r.getByRole("button", { name: "Actions for Busy" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Edit tile…" }));
    const dlg = within(await r.findByRole("dialog"));
    await r.user.click(dlg.getByRole("button", { name: "Remove query 1" }));
    await r.user.click(dlg.getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "dashboards.update")?.input).toMatchObject({
        tiles: [{ id: "g2", viz, config: { queries: [{ lang: "logql", query: "b" }] } }],
      }),
    );
  });

  it("exports with the picked data sources and plugin", async () => {
    const api = apiWith({
      "dashboards.export_grafana": () => ({
        dashboard: { title: "Nodes", panels: [] },
        filename: "nodes.json",
        notes: [{ tile_id: "a", title: "Deploy", note: "action tiles have no Grafana panel" }],
      }),
      "dashboards.list": () => ({
        dashboards: [dashboard([{ id: "a", type: "insight", insight_id: "ins_1", w: 6, h: 3 }])],
        next: null,
      }),
    });
    const r = renderRoute(`${BASE}/dashboards`, { api });
    await r.user.click(await r.findByRole("button", { name: "Actions for Nodes" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Export to Grafana JSON…" }));
    const dlg = within(await r.findByRole("dialog"));
    expect(await dlg.findByText(/"title": "Nodes"/)).toBeTruthy();
    expect(dlg.getByRole("button", { name: "1 panel differs in Grafana" })).toBeTruthy();
    await r.user.click(dlg.getByRole("button", { name: "Ket's provisioned" }));
    await r.user.click(dlg.getByRole("button", { name: "Ket plugin" }));
    await waitFor(() =>
      expect(
        api.calls.filter((c) => c.name === "dashboards.export_grafana").at(-1)?.input,
      ).toMatchObject({ datasource: "provisioned", target_plugin: "ket", id: "dsh_1" }),
    );
  });
});
