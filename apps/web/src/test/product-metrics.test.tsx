// Settings → Product metrics (21 §5.4, #406): the list, create with labels and params, preview, enable toggle,
// current values and delete, against the mocked API.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const BASE = "/acme/app/production";
const URL = `${BASE}/settings/product-metrics`;

const SOURCES = [
  {
    key: "events",
    title: "Events",
    labels: ["event", "platform", "country"],
    property_labels: true,
    params: ["event", "property", "filters", "window_s", "buckets"],
    measures: [
      {
        key: "count",
        title: "Events",
        kind: "counter",
        unit: null,
        requires: [],
        default_window_s: null,
      },
      {
        key: "histogram",
        title: "Property distribution",
        kind: "histogram",
        unit: null,
        requires: ["property"],
        default_window_s: null,
      },
    ],
  },
  {
    key: "ai",
    title: "AI gateway",
    labels: ["model", "provider"],
    property_labels: false,
    params: ["filters", "window_s", "buckets"],
    measures: [
      {
        key: "cost",
        title: "Cost",
        kind: "counter",
        unit: "usd",
        requires: [],
        default_window_s: null,
      },
    ],
  },
];

const METRIC = {
  id: "pdm_1",
  env_id: "env_production",
  name: "signups",
  family: "ket_signups",
  source: "events",
  measure: "count",
  kind: "counter",
  unit: null,
  params: { event: "signup" },
  labels: ["platform"],
  interval_s: 60,
  max_series: 100,
  store: true,
  enabled: true,
  description: null,
  series_count: 3,
  dropped_total: 12,
  estimate: 101,
  computed_at: "2026-12-09T10:00:00Z",
  reset_at: "2026-12-01T10:00:00Z",
  last_error: null,
  created_by: null,
  inserted_at: "2026-12-01T10:00:00Z",
  updated_at: "2026-12-01T10:00:00Z",
};

function api(perms: string[], metrics = [METRIC]) {
  return mockApi({
    requests: signedIn(
      me({ orgs: [org("acme", [project("app", [env("production", "production")], perms)])] }),
    ),
    ops: {
      "product_metrics.list": () => ({ metrics, next: null }),
      "product_metrics.sources": () => ({ sources: SOURCES }),
      "product_metrics.create": (input) => ({ ...METRIC, ...(input as object), id: "pdm_2" }),
      "product_metrics.update": (input) => ({ ...METRIC, ...(input as object) }),
      "product_metrics.delete": () => METRIC,
      "product_metrics.preview": () => ({
        estimate: 1001,
        env_series: 101,
        env_cap: 20000,
        series: 2,
        dropped: 0,
        values: [
          { labels: { model: "gpt-5" }, value: 1.84 },
          { labels: { model: "claude-sonnet-4" }, value: 0.62 },
        ],
      }),
      "product_metrics.values": () => ({
        metrics: [{ name: "signups", series: [{ labels: { platform: "ios" }, value: 412 }] }],
      }),
    },
  });
}

const callOf = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input;

describe("product metrics", () => {
  it("lists metrics with their family, series and folded count", async () => {
    const { findByText, getByText } = renderRoute(URL, { api: api(["analytics:read"]) });
    expect(await findByText("ket_signups")).toBeTruthy();
    expect(getByText("3 of 100")).toBeTruthy();
    expect(getByText("12 folded")).toBeTruthy();
  });

  it("creates a metric with labels, previews it and saves", async () => {
    const a = api(["analytics:read", "analytics:write"], []);
    const { findByRole, getByRole, findByText, user } = renderRoute(URL, { api: a });
    // the empty state's button (the header one hides on an empty list), enabled once the catalog is in
    await findByText("No product metrics");
    await waitFor(() =>
      expect(getByRole("button", { name: "New metric" }).hasAttribute("disabled")).toBe(false),
    );
    await user.click(getByRole("button", { name: "New metric" }));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByRole("textbox", { name: "Name" }), "ai_cost");
    await user.click(within(sheet).getByRole("combobox", { name: "Source" }));
    await user.click(await findByRole("option", { name: "AI gateway" }));
    expect(await within(sheet).findByText("Exported as ket_ai_cost_usd")).toBeTruthy();
    await user.click(within(sheet).getByRole("combobox", { name: "Labels" }));
    await user.click(await findByRole("option", { name: "model" }));
    await user.keyboard("{Escape}");
    await user.click(within(sheet).getByRole("button", { name: "Preview" }));
    await waitFor(() =>
      expect(callOf(a, "product_metrics.preview")).toMatchObject({
        env_id: "env_production",
        source: "ai",
        measure: "cost",
        labels: ["model"],
      }),
    );
    expect(await findByText(/Up to 1,001 series/)).toBeTruthy();
    expect(getByRole("cell", { name: "model=gpt-5" })).toBeTruthy();
    await user.click(within(sheet).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(callOf(a, "product_metrics.create")).toEqual({
        env_id: "env_production",
        name: "ai_cost",
        description: null,
        source: "ai",
        measure: "cost",
        labels: ["model"],
        params: {},
        interval_s: 60,
        max_series: 1000,
        store: true,
        enabled: true,
      }),
    );
  });

  it("toggles, shows current values and deletes", async () => {
    const a = api(["analytics:read", "analytics:write"]);
    const { findByRole, findByText, queryByRole, user } = renderRoute(URL, { api: a });
    await user.click(await findByRole("switch", { name: "Enable signups" }));
    await waitFor(() =>
      expect(callOf(a, "product_metrics.update")).toEqual({
        env_id: "env_production",
        id: "pdm_1",
        enabled: false,
      }),
    );
    await user.click(await findByRole("button", { name: "Actions for signups" }));
    await user.click(await findByRole("menuitem", { name: "Current values" }));
    expect(await findByText("platform=ios")).toBeTruthy();
    await user.click(within(await findByRole("dialog")).getByRole("button", { name: "Close" }));
    await waitFor(() => expect(queryByRole("dialog")).toBeNull());
    await user.click(await findByRole("button", { name: "Actions for signups" }));
    await user.click(await findByRole("menuitem", { name: "Delete" }));
    await user.click(await findByRole("button", { name: "Delete" }));
    await waitFor(() =>
      expect(callOf(a, "product_metrics.delete")).toEqual({
        env_id: "env_production",
        id: "pdm_1",
      }),
    );
  });

  it("is read-only without analytics:write", async () => {
    const { findByRole, queryByRole } = renderRoute(URL, { api: api(["analytics:read"]) });
    const sw = await findByRole("switch", { name: "Enable signups" });
    expect(sw.getAttribute("aria-disabled") === "true" || sw.hasAttribute("data-disabled")).toBe(
      true,
    );
    expect(queryByRole("button", { name: "New metric" })).toBeNull();
    expect(queryByRole("button", { name: "Edit signups" })).toBeNull();
  });
});
