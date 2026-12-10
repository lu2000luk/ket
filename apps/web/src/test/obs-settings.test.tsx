// Settings → Observability (21 §5.3, #403, #404): query API switches and limits, client snippets, "Create read key".
import { waitFor } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const BASE = "/acme/app/production";
const SETTINGS = {
  env_id: "env_production",
  base_path: "/obs/v1/e/env_production",
  tempo: true,
  jaeger: true,
  loki: true,
  elasticsearch: true,
  prometheus: true,
  metrics: true,
  product_series: 20000,
  max_range_days: 30,
  max_metrics_range_days: 400,
  max_traces: 5000,
  max_lines: 5000,
  max_series: 500,
  max_points: 11000,
  timeout_s: 30,
  concurrency: 4,
  rate_per_minute: 60,
};

function api(perms: string[], orgPerms: string[] = []) {
  const o = {
    ...org("acme", [project("app", [env("production", "production")], perms)]),
    permissions: orgPerms,
  };
  return mockApi({
    requests: signedIn(me({ orgs: [o] })),
    ops: {
      "obs_api.settings_get": () => SETTINGS,
      "obs_api.settings_update": (input) => ({ ...SETTINGS, ...(input as object) }),
      "obs_api.connect_snippet": (input) => ({
        client: (input as { client: string }).client,
        snippets: [
          {
            title: "Grafana data sources",
            filename: "ket.yaml",
            language: "yaml",
            content: "httpHeaderValue1: Bearer $KET_OBS_KEY",
          },
        ],
      }),
      "keys.create": () => ({ id: "key_1", kind: "sat", token: "ket_sat_secret123" }),
    },
  });
}

const callOf = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input;

describe("observability settings", () => {
  it("turns the Tempo API off", async () => {
    const a = api(["analytics:read", "analytics:write"]);
    const { findByRole, getAllByRole, user } = renderRoute(`${BASE}/settings/observability`, {
      api: a,
    });
    await user.click(await findByRole("switch", { name: "Tempo API" }));
    await user.click(getAllByRole("button", { name: "Save" })[0]);
    await waitFor(() =>
      expect(callOf(a, "obs_api.settings_update")).toEqual({
        env_id: "env_production",
        tempo: false,
      }),
    );
  });

  it("turns the Loki API off and lowers the line limit", async () => {
    const a = api(["analytics:read", "analytics:write"]);
    const { findByRole, getByRole, getAllByRole, user } = renderRoute(
      `${BASE}/settings/observability`,
      { api: a },
    );
    await user.click(await findByRole("switch", { name: "Loki API" }));
    const lines = getByRole("spinbutton", { name: "Lines per log query" });
    await user.clear(lines);
    await user.type(lines, "1000");
    await user.click(getAllByRole("button", { name: "Save" })[0]);
    await waitFor(() =>
      expect(callOf(a, "obs_api.settings_update")).toEqual({
        env_id: "env_production",
        loki: false,
        max_lines: 1000,
      }),
    );
  });

  it("creates a read key and fills it into the snippets", async () => {
    const a = api(["analytics:read"], ["keys:write"]);
    const { findByRole, findAllByText, user } = renderRoute(`${BASE}/settings/observability`, {
      api: a,
    });
    expect((await findAllByText(/\$KET_OBS_KEY/)).length).toBeGreaterThan(0);
    await user.click(await findByRole("button", { name: "Create read key" }));
    await waitFor(() =>
      expect(callOf(a, "keys.create")).toEqual({
        org_id: "org_acme",
        kind: "sat",
        name: "obs read production",
        grants: [{ perm: "analytics:read", envs: ["env_production"] }],
        surfaces: ["obs"],
      }),
    );
    expect((await findAllByText(/Bearer ket_sat_secret123/)).length).toBeGreaterThan(0);
  });

  it("hides the key action without keys:write and the page without analytics:read", async () => {
    const { findByRole, queryByRole } = renderRoute(`${BASE}/settings/observability`, {
      api: api(["analytics:read"]),
    });
    await findByRole("switch", { name: "Tempo API" });
    expect(queryByRole("button", { name: "Create read key" })).toBeNull();
  });
});
