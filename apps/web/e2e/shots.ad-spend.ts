// Screenshot fixtures of the ad spend sources page, its "From template" dialog (22 §9.7), the sheet URL source with
// its mapping preview and a mapping sheet (#542), and the ad spend insight builder (#423); area `ad-spend`.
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
  "ad_spend_sources.test_mapping": {
    input: "sheet",
    file: null,
    rows_read: 62,
    valid: 60,
    rejected: 2,
    rows: [
      {
        date: "2026-12-01",
        platform: "linkedin_ads",
        campaign_name: "Q4 retargeting",
        spend: 412.5,
        clicks: 310,
      },
      {
        date: "2026-12-02",
        platform: "linkedin_ads",
        campaign_name: "Q4 retargeting",
        spend: 398.2,
        clicks: 287,
      },
    ],
    errors: [{ field: "spend", count: 2, samples: [{ line: 41, reason: 'not a number: "n/a"' }] }],
    date_range: { from: "2026-11-01", to: "2026-12-07" },
    currencies: ["EUR"],
    totals: [{ currency: "EUR", spend: 12_840.75 }],
    blocking: false,
    error: null,
  },
  "ad_spend.query": {
    rows: Array.from({ length: 6 }, (_, i) => ({
      date: `2026-12-0${i + 1}`,
      platform: i % 2 ? "meta_ads" : "google_ads",
      spend: 1200 + i * 87.5,
      clicks: 3400 + i * 120,
      impressions: 182_000 + i * 4100,
      platform_conversions: 96 + i,
    })),
  },
};

const insights = "/acme/app/production/insights/new?kind=ad_spend";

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
  {
    name: "sheet-source",
    area: "ad-spend",
    route: ROUTE,
    ops,
    play: async (page) => {
      await page.getByRole("button", { name: "Add source" }).first().click();
      await page.getByRole("menuitem", { name: "Sheet URL" }).click();
      await page.getByLabel("Name").fill("linkedin-export");
      await page.getByLabel("Sheet URL").fill("https://docs.example.com/spend/linkedin.csv");
      await page.getByRole("button", { name: "Create source", disabled: false }).waitFor();
    },
  },
  { name: "insight", area: "ad-spend", route: insights, ops, waitFor: "google_ads" },
];
