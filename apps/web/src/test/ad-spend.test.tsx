// The ad spend sources page and "Add source → From template" (22 §9.7) against a mocked API: a missing template is
// committed to the env branch, its unset secrets are set and the source is created; an edited copy shows the diff,
// is never overwritten, and the sources table marks a newer template.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError, type OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const PERMS = ["ad_spend:read", "ad_spend:write", "scripts:read", "scripts:write", "secrets:write"];
const member = me({
  orgs: [org("acme", [project("app", [env("production", "production")], PERMS)], "owner")],
});
const PATH = "/acme/app/production/attribution/spend/sources";

const tpl = (over: Record<string, unknown> = {}) => ({
  id: "tiktok_ads",
  title: "TikTok Ads",
  version: 1,
  api: "Business API v2.0",
  path: "scripts/ad-spend-tiktok/index.ts",
  script: "ad-spend-tiktok",
  job: "adSpend",
  cron: "7 */6 * * *",
  sha: "a".repeat(64),
  hosts: ["business-api.tiktok.com"],
  config: [],
  secrets: [
    { name: "TIKTOK_ADS_ACCESS_TOKEN", set: true },
    { name: "TIKTOK_ADS_ADVERTISER_IDS", set: false },
  ],
  status: "missing",
  repo_sha: null,
  source_id: null,
  content: 'const SOURCE = "tiktok_ads";\nexport {};\n',
  repo_content: null,
  ...over,
});

const source = (over: Record<string, unknown> = {}) => ({
  id: "ads_1",
  env_id: "env_production",
  name: "tiktok_ads",
  kind: "script",
  platform: "tiktok_ads",
  template: "tiktok_ads",
  status: "ok",
  last_sync_at: "2026-12-05T06:00:00Z",
  ...over,
});

const apiWith = (ops: Partial<Record<OpName, (i: Record<string, unknown>) => unknown>>) =>
  mockApi({ requests: signedIn(member), ops });

describe("/attribution/spend/sources", () => {
  it("adds a source from a template: commit, secrets, source", async () => {
    const api = apiWith({
      "ad_spend_sources.list": () => ({ sources: [], next: null }),
      "ad_spend_sources.templates": () => ({
        ref: "env/production",
        commit: "c".repeat(40),
        templates: [tpl(), tpl({ id: "x_ads", title: "X Ads", secrets: [] })],
      }),
      "git_commits.create": () => ({ branch: "refs/heads/env/production", messages: [] }),
      "secrets.rotate": () => {
        throw new ApiError(404, "not_found", "no secret");
      },
      "secrets.create": () => ({ id: "sec_1" }),
      "ad_spend_sources.create": () => source(),
    });
    const r = renderRoute(PATH, { api });
    await r.findByRole("heading", { level: 1, name: "Ad spend sources" });
    expect(await r.findByText("No spend sources yet.")).toBeTruthy();

    await r.user.click(r.getAllByRole("button", { name: "Add source" })[0]);
    await r.user.click(await r.findByRole("menuitem", { name: "From template" }));
    const dialog = await r.findByRole("dialog");
    await r.user.click(await within(dialog).findByRole("radio", { name: /TikTok Ads/ }));
    expect(
      within(dialog).getByText(/Commits scripts\/ad-spend-tiktok\/index.ts to env\/production/),
    ).toBeTruthy();
    // the set secret may stay empty; the unset one is required
    await r.user.type(within(dialog).getByLabelText("TIKTOK_ADS_ADVERTISER_IDS"), "7001");
    await r.user.click(within(dialog).getByRole("button", { name: "Add source" }));

    await waitFor(() =>
      expect(api.calls.some((c) => c.name === "ad_spend_sources.create")).toBe(true),
    );
    const names = api.calls.filter((c) => c.kind === "op").map((c) => c.name);
    expect(names.indexOf("git_commits.create")).toBeLessThan(names.indexOf("secrets.create"));
    expect(api.calls.find((c) => c.name === "git_commits.create")?.input).toMatchObject({
      project_id: "prj_app",
      branch: "env/production",
      parent: "c".repeat(40),
      files: [{ path: "scripts/ad-spend-tiktok/index.ts", content: tpl().content }],
    });
    expect(api.calls.find((c) => c.name === "secrets.create")?.input).toEqual({
      project_id: "prj_app",
      name: "TIKTOK_ADS_ADVERTISER_IDS",
      values: { env_production: "7001" },
    });
    expect(api.calls.find((c) => c.name === "ad_spend_sources.create")?.input).toEqual({
      env_id: "env_production",
      template: "tiktok_ads",
    });
  });

  it("shows an edited script's diff and never commits over it", async () => {
    const edited = tpl({
      status: "edited",
      source_id: "ads_1",
      secrets: [{ name: "TIKTOK_ADS_ACCESS_TOKEN", set: true }],
      repo_content: 'const SOURCE = "tiktok_ads";\n// mine\nexport {};\n',
    });
    const api = apiWith({
      "ad_spend_sources.list": () => ({ sources: [source()], next: null }),
      "ad_spend_sources.templates": () => ({ ref: "env/production", templates: [edited] }),
    });
    const r = renderRoute(PATH, { api });
    const table = await r.findByRole("table", { name: "Ad spend sources" });
    expect(await within(table).findByText("Edited script")).toBeTruthy();

    await r.user.click(r.getByRole("button", { name: "Add source" }));
    await r.user.click(await r.findByRole("menuitem", { name: "From template" }));
    const dialog = await r.findByRole("dialog");
    await r.user.click(await within(dialog).findByRole("radio", { name: /TikTok Ads/ }));
    expect(within(dialog).getByText(/Your edited script is kept/)).toBeTruthy();
    expect(within(dialog).getByText("-// mine")).toBeTruthy();
    // nothing to write, no source to create, no secret typed: nothing to submit
    expect(
      (within(dialog).getByRole("button", { name: "Save secrets" }) as HTMLButtonElement).disabled,
    ).toBe(true);
    expect(api.calls.some((c) => c.name === "git_commits.create")).toBe(false);
  });

  it("marks a source whose template has a newer version", async () => {
    const api = apiWith({
      "ad_spend_sources.list": () => ({ sources: [source()], next: null }),
      "ad_spend_sources.templates": () => ({
        ref: "env/production",
        templates: [tpl({ status: "update_available", source_id: "ads_1" })],
      }),
    });
    const r = renderRoute(PATH, { api });
    const table = await r.findByRole("table", { name: "Ad spend sources" });
    expect(await within(table).findByText("Template updated")).toBeTruthy();
  });
});
