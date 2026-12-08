// Screenshot fixtures of the ad spend sources page and its "From template" dialog (22 §9.7, area `ad-spend`).
import type { Shot } from "./shots.manifest";

const ROUTE = "/acme/app/production/attribution/spend/sources";
const SCRIPT = 'const SOURCE = "tiktok_ads";\nconst VERSION = "v2.0";\nexport {};\n';

const template = (id: string, title: string, over: Record<string, unknown> = {}) => ({
  id,
  title,
  version: 1,
  api: "Business API v2.0 (config TIKTOK_ADS_API_VERSION, v1.3 the fallback)",
  path: `scripts/ad-spend-${id.replace(/_ads$/, "")}/index.ts`,
  script: `ad-spend-${id.replace(/_ads$/, "")}`,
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
  content: SCRIPT,
  repo_content: null,
  ...over,
});

const templates = {
  ref: "env/production",
  templates: [
    template("tiktok_ads", "TikTok Ads", {
      status: "edited",
      source_id: "ads_1",
      repo_content:
        'const SOURCE = "tiktok_ads";\nconst VERSION = "v1.3"; // pinned by us\nexport {};\n',
    }),
    template("microsoft_ads", "Microsoft Ads", { status: "update_available", source_id: "ads_2" }),
    template("reddit_ads", "Reddit Ads"),
    template("snapchat_ads", "Snapchat Ads"),
    template("pinterest_ads", "Pinterest Ads", { status: "current", source_id: "ads_3" }),
    template("x_ads", "X Ads"),
  ],
};

const source = (id: string, name: string, over: Record<string, unknown> = {}) => ({
  id,
  env_id: "env_production",
  name,
  kind: "script",
  platform: name,
  template: name,
  status: "ok",
  last_sync_at: "2026-12-07T06:07:00Z",
  ...over,
});

const ops = {
  "ad_spend_sources.list": {
    sources: [
      source("ads_1", "tiktok_ads"),
      source("ads_2", "microsoft_ads", {
        status: "degraded",
        last_sync_at: "2026-12-06T18:13:00Z",
      }),
      source("ads_3", "pinterest_ads"),
      source("ads_4", "google-main", {
        kind: "integration",
        platform: "google_ads",
        template: null,
        last_sync_at: "2026-12-07T09:00:00Z",
      }),
    ],
    next: null,
  },
  "ad_spend_sources.templates": templates,
};

export const AD_SPEND_SHOTS: Shot[] = [
  { name: "sources", area: "ad-spend", route: ROUTE, ops },
  {
    name: "sources-empty",
    area: "ad-spend",
    route: ROUTE,
    ops: { ...ops, "ad_spend_sources.list": { sources: [], next: null } },
  },
  {
    name: "from-template",
    area: "ad-spend",
    route: ROUTE,
    ops,
    play: async (page) => {
      await page.getByRole("button", { name: "Add source" }).first().click();
      await page.getByRole("menuitem", { name: "From template" }).click();
      await page.getByRole("group").getByText("TikTok Ads", { exact: true }).click();
    },
  },
];
