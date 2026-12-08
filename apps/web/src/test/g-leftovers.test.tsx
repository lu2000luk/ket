// Milestone G leftovers against a mocked API: a sheet URL spend source with its mapping preview (#542), the ad spend
// insight builder (#423) and the preference-center branding form (#216).
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const PERMS = [
  "ad_spend:read",
  "ad_spend:write",
  "insights:read",
  "insights:write",
  "messaging:read",
  "messaging:admin",
];
const member = me({
  orgs: [org("acme", [project("app", [env("production", "production")], PERMS)], "owner")],
});
const apiWith = (ops: Partial<Record<OpName, (i: Record<string, unknown>) => unknown>>) =>
  mockApi({ requests: signedIn(member), ops });

const preview = {
  input: "sheet",
  file: null,
  rows_read: 2,
  valid: 2,
  rejected: 0,
  rows: [{ date: "2026-12-01", platform: "google_ads", spend: 10 }],
  errors: [],
  date_range: { from: "2026-12-01", to: "2026-12-02" },
  currencies: ["USD"],
  totals: [{ currency: "USD", spend: 10 }],
  blocking: false,
  error: null,
};

describe("ad spend sources: sheet URL (#542)", () => {
  it("previews the mapping and creates the source", async () => {
    const api = apiWith({
      "ad_spend_sources.list": () => ({ sources: [], next: null }),
      "ad_spend_sources.templates": () => ({ ref: "env/production", templates: [] }),
      "ad_spend_sources.test_mapping": () => preview,
      "ad_spend_sources.create": () => ({ id: "ads_1", name: "sheet", kind: "sheet" }),
    });
    const r = renderRoute("/acme/app/production/attribution/spend/sources", { api });
    await r.findByText("No ad spend sources");
    await r.user.click(r.getAllByRole("button", { name: "Add source" })[0]);
    await r.user.click(await r.findByRole("menuitem", { name: "Sheet URL" }));
    const sheet = await r.findByRole("dialog");
    const create = within(sheet).getByRole("button", { name: "Create source" });
    expect((create as HTMLButtonElement).disabled).toBe(true);

    await r.user.type(within(sheet).getByLabelText("Name"), "sheet");
    await r.user.type(within(sheet).getByLabelText("Sheet URL"), "https://example.com/spend.csv");
    await waitFor(() =>
      expect(
        api.calls.filter((c) => c.name === "ad_spend_sources.test_mapping").at(-1)?.input,
      ).toMatchObject({
        env_id: "env_production",
        kind: "sheet",
        url: "https://example.com/spend.csv",
      }),
    );
    await waitFor(() => expect((create as HTMLButtonElement).disabled).toBe(false));
    await r.user.click(create);
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "ad_spend_sources.create")?.input).toMatchObject({
        env_id: "env_production",
        name: "sheet",
        kind: "sheet",
        url: "https://example.com/spend.csv",
      }),
    );
  });
});

describe("ad spend insight builder (#423)", () => {
  it("queries by the picked dimensions and saves an ad_spend insight", async () => {
    const api = apiWith({
      "ad_spend_sources.list": () => ({
        sources: [{ id: "ads_1", name: "google", kind: "script" }],
        next: null,
      }),
      "ad_spend.query": () => ({
        rows: [{ date: "2026-12-01", platform: "google_ads", spend: 12.5, clicks: 3 }],
      }),
      "insights.create": () => ({
        id: "ins_1",
        project_id: "prj_app",
        name: "Spend",
        description: null,
        query: { kind: "ad_spend" },
        view_name: null,
        created_by: null,
        created_at: "2026-12-08T00:00:00Z",
        updated_at: "2026-12-08T00:00:00Z",
      }),
    });
    const r = renderRoute("/acme/app/production/insights/new?kind=ad_spend", { api });
    expect(await r.findByRole("table", { name: "New ad spend insight" })).toBeTruthy();
    expect(r.getByText("google_ads")).toBeTruthy();

    await r.user.click(r.getByRole("checkbox", { name: "Campaign" }));
    await r.user.click(r.getByRole("checkbox", { name: "google" }));
    await waitFor(() =>
      expect(api.calls.filter((c) => c.name === "ad_spend.query").at(-1)?.input).toMatchObject({
        env_id: "env_production",
        group_by: ["date", "platform", "campaign"],
        sources: ["ads_1"],
      }),
    );

    await r.user.click(r.getByRole("button", { name: "Save" }));
    const dialog = await r.findByRole("dialog");
    await r.user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "insights.create")?.input).toMatchObject({
        project_id: "prj_app",
        query: {
          kind: "ad_spend",
          group_by: ["date", "platform", "campaign"],
          sources: ["ads_1"],
          range: "30d",
        },
      }),
    );
  });
});

describe("preference-center branding (#216)", () => {
  it("saves the logo and accent color", async () => {
    const settings = {
      env_id: "env_production",
      caps: [],
      on_cap: "drop",
      quiet_hours: { channels: [], from: "21:00", to: "08:00", fallback_tz: null },
      opt_in_everywhere: false,
      postal_address: null,
      preference_center: { logo_url: null, accent_color: null },
    };
    const api = apiWith({
      "topics.list": () => ({ topics: [], next: null }),
      "messaging_settings.get": () => settings,
      "messaging_settings.update": (i) => ({ ...settings, ...i }),
    });
    const r = renderRoute("/acme/app/production/messaging/preferences", { api });
    const logo = await r.findByLabelText("Logo URL");
    await r.user.type(logo, "https://example.com/logo.png");
    await r.user.type(r.getByLabelText("Accent color"), "#4f46e5");
    const section = logo.closest("form") as HTMLFormElement;
    await r.user.click(within(section).getByRole("button", { name: /Save/ }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "messaging_settings.update")?.input).toEqual({
        env_id: "env_production",
        preference_center: {
          logo_url: "https://example.com/logo.png",
          accent_color: "#4f46e5",
        },
      }),
    );
  });
});
