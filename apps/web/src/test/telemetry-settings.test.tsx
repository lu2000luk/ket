// The receiver and SDK tracing tabs of `/settings/observability`, and what an observability kind adds to an install
// (21 §5.2, §6.1, §16): store mode asks first, platform switches merge one by one, the matrix, the Pull and Federation
// tabs.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import type { CodeEditorProps } from "@/components/editor/monaco";
import { limitText } from "@/components/settings/obs-install";
import { switched } from "@/components/settings/telemetry";
import { ApiError } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

vi.mock("@/components/editor", () => ({
  CodeEditor: (p: CodeEditorProps) => (
    <textarea aria-label={p.label} value={p.value} onChange={(e) => p.onChange(e.target.value)} />
  ),
}));

const PERMS = [
  "analytics:read",
  "analytics:write",
  "events:write",
  "integrations:read",
  "integrations:write",
];
const receiver = {
  env_id: "env_production",
  endpoint: "/otlp",
  enabled: true,
  accept_publishable_keys: true,
  store: "all",
  warnings: [],
  lost_signals: [],
  max_items: 10_000,
  max_attributes: 128,
  max_attribute_value_bytes: 4096,
  max_log_body_bytes: 65_536,
  max_span_events: 128,
  max_span_links: 128,
  max_series_per_metric: 10_000,
  federation_cache_s: 30,
  max_forward_rules: 32,
  max_forward_destinations: 20,
};
const tracing = {
  enabled: false,
  sample: 1,
  propagate_origins: ["self"],
  browser: { fetch: true, page_load: true, resources: false },
  mobile: { http: true },
  event_trace_ids: true,
};
const signals = (list: string[], limits = {}) => ({ signals: list, limits });
const loki = {
  kind: "loki",
  title: "Loki",
  category: "observability",
  syncs: true,
  matrix: {
    push: signals(["logs"]),
    pull: signals(["logs"], { page_size: 5000, max_range_s: 2_592_000 }),
    federated: signals(["logs"]),
    backfill: signals(["logs"]),
  },
  config_schema: {
    type: "object",
    properties: {
      base_url: { type: "string", title: "URL" },
      pull_signals: {
        type: "array",
        title: "Pulled signals",
        items: { type: "string", enum: ["logs"] },
        default: ["logs"],
      },
      pull_filter: { type: "string", title: "Keep only" },
      interval_s: { type: "integer", title: "Pull every (seconds)", default: 60 },
    },
    required: ["base_url"],
  },
};
const install = {
  id: "int_loki",
  scope: "env",
  env_id: "env_production",
  kind: "loki",
  name: "loki",
  provides: ["otel_pull", "otel_federated", "otel_backfill"],
  config: { base_url: "https://loki.example.com" },
  enabled: true,
  status: "ok",
  env_overrides: [],
};

function api(ops: Record<string, unknown> = {}) {
  const m = me({
    orgs: [
      {
        ...org("acme", [project("app", [env("production", "production")], PERMS)]),
        permissions: PERMS,
      },
    ],
  });
  return mockApi({
    requests: signedIn(m),
    ops: {
      "otel_settings.get": () => receiver,
      "otel_settings.update": () => ({ ...receiver, store: "forward_only" }),
      "tracing_settings.get": () => tracing,
      "tracing_settings.update": () => tracing,
      "integrations.kinds": () => ({ kinds: [loki] }),
      "integrations.get": () => install,
      "integrations.update": () => install,
      "integration_runs.list": () => ({ runs: [], next: null }),
      "obs.push_guide": () => ({
        collector: "receivers:\n  otlp:\n",
        alloy: "otelcol.receiver.otlp",
        env: { OTEL_EXPORTER_OTLP_ENDPOINT: "https://ket.example.com/otlp" },
        notes: ["Loki needs structured metadata on."],
        token: null,
      }),
      ...ops,
    },
  });
}
const last = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input as Record<string, unknown> | undefined;
const SETTINGS = "/acme/app/production/settings/observability";
const LOKI = "/acme/app/production/settings/integrations/int_loki";

describe("receiver and SDK tracing", () => {
  it("stops keeping telemetry only after a confirmation", async () => {
    const a = api();
    const r = renderRoute(`${SETTINGS}?tab=receiver`, { api: a });
    await r.user.click(await r.findByRole("combobox", { name: "Received telemetry" }));
    await r.user.click(await r.findByRole("option", { name: "Only forward" }));
    await r.user.click(r.getByRole("button", { name: "Save" }));
    const dialog = within(await r.findByRole("alertdialog"));
    expect(last(a, "otel_settings.update")).toBeUndefined();
    await r.user.click(dialog.getByRole("button", { name: "Only forward" }));
    await waitFor(() =>
      expect(last(a, "otel_settings.update")).toEqual({
        env_id: "env_production",
        store: "forward_only",
      }),
    );
  });

  it("names the signals that are lost, with the way to the rules", async () => {
    const a = api({
      "otel_settings.get": () => ({
        ...receiver,
        store: "forward_only",
        lost_signals: ["metrics"],
      }),
    });
    const r = renderRoute(`${SETTINGS}?tab=receiver`, { api: a });
    const alert = within(await r.findByRole("alert"));
    expect(alert.getByText(/^Lost now: Metrics\./)).toBeTruthy();
    expect(alert.getByRole("link", { name: "Integrations" }).getAttribute("href")).toBe(
      "/acme/app/production/settings/integrations",
    );
  });

  it("sends only the platform switches that moved and the sample as a share", async () => {
    expect(switched({ a: true, b: false }, ["b"])).toEqual({ a: false, b: true });
    const a = api();
    const r = renderRoute(`${SETTINGS}?tab=tracing`, { api: a });
    await r.user.click(await r.findByRole("button", { name: "Loaded files" }));
    const sample = r.getByRole("spinbutton", { name: "Sessions traced (%)" });
    await r.user.clear(sample);
    await r.user.type(sample, "10");
    await r.user.click(r.getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(last(a, "tracing_settings.update")).toEqual({
        env_id: "env_production",
        sample: 0.1,
        browser: { resources: true },
      }),
    );
  });
});

describe("an observability install", () => {
  it("says when the last run's filter kept nothing of a signal", async () => {
    const run = (stats: object) => ({
      id: "isr_1",
      kind: "sync",
      status: "ok",
      started_at: "2026-12-01T10:00:00Z",
      stats,
    });
    const a = api({
      "integrations.get": () => ({
        ...install,
        config: { ...install.config, pull_filter: "duration_ms > 100" },
      }),
      "integration_runs.list": () => ({
        runs: [run({ read: 4, filtered: 4, filtered_out: ["logs"] })],
        next: null,
      }),
    });
    const r = renderRoute(`${LOKI}?tab=pull`, { api: a });
    expect(await r.findByText(/The last run kept nothing of: Logs/)).toBeTruthy();
    expect(r.getByText(/Kept nothing of Logs/)).toBeTruthy();
  });

  it("shows the matrix with the vendor's limits and the push guide", async () => {
    expect(limitText({ page_size: 5000, max_range_s: 7200, retention_days: 14 })).toEqual([
      "5,000 per page",
      "2 hours per query",
      "Kept 14 days",
    ]);
    const r = renderRoute(LOKI, { api: api() });
    const table = within(await r.findByRole("table", { name: "What it can do" }));
    expect(table.getByText("30 days per query")).toBeTruthy();
    expect(table.getAllByRole("img", { name: "Yes" })).toHaveLength(4);
    expect(await r.findByText("Loki needs structured metadata on.")).toBeTruthy();
    // a field of the Pull tab is not on this one
    expect(r.queryByLabelText("Pull every (seconds)")).toBeNull();
  });

  it("saves the pull filter and says why one does not compile", async () => {
    const a = api({
      "integrations.update": () => {
        throw new ApiError(400, "invalid_input", "pull_filter: line 1, column 10: unexpected end");
      },
    });
    const r = renderRoute(`${LOKI}?tab=pull`, { api: a });
    await r.user.type(
      await r.findByRole("textbox", { name: "Keep only items where" }),
      "severity >",
    );
    await r.user.click(r.getByRole("button", { name: "Save" }));
    expect((await r.findAllByText(/unexpected end/)).length).toBeGreaterThan(0);
    expect(last(a, "integrations.update")).toMatchObject({ config: { pull_filter: "severity >" } });
  });

  it("turns live queries of a signal off and tests the source", async () => {
    const a = api({
      "obs.query": () => ({
        shape: "log_search",
        result: { logs: [{ time_ns: 1.7e18, service: "web", body: "served", span_id: "a" }] },
        sources: [
          { name: "loki", type: "integration", kind: "loki", status: "ok", took_ms: 12, items: 1 },
        ],
        partial: false,
        cached: false,
      }),
    });
    const r = renderRoute(`${LOKI}?tab=federation`, { api: a });
    await r.user.click(await r.findByRole("button", { name: "Run" }));
    expect(await r.findByText("web served")).toBeTruthy();
    expect(last(a, "obs.query")).toMatchObject({ shape: "log_search", sources: ["loki"] });
    await r.user.click(r.getByRole("button", { name: "Logs" }));
    await waitFor(() =>
      expect(last(a, "integrations.update")).toMatchObject({ config: { federated_signals: [] } }),
    );
  });
});
