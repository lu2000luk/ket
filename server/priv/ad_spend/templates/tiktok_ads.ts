// Ket ad spend template (22 §9.7): TikTok Ads daily spend by campaign into the spend source "tiktok_ads".
// A plain script: edit it freely. A newer Ket version shows its template as a diff and never overwrites an edited copy.
// @template tiktok_ads
// @version 1
// @title TikTok Ads
// @api Business API v2.0 (config TIKTOK_ADS_API_VERSION, v1.3 the fallback)
// @secrets TIKTOK_ADS_ACCESS_TOKEN TIKTOK_ADS_ADVERTISER_IDS
// @hosts business-api.tiktok.com
// @config TIKTOK_ADS_API_BASE TIKTOK_ADS_API_VERSION AD_SPEND_RESTATEMENT_DAYS AD_SPEND_FIRST_RUN_DAYS AD_SPEND_BACKOFF_MS
//
// TIKTOK_ADS_ACCESS_TOKEN: a long-lived advertiser access token of your TikTok for Business app.
// TIKTOK_ADS_ADVERTISER_IDS: advertiser ids, comma separated.
capabilities({ adSpend: "write" });

const SOURCE = "tiktok_ads";
const METRICS = [
  "campaign_name",
  "currency",
  "spend",
  "impressions",
  "clicks",
  "conversion",
  "total_complete_payment_rate",
];

/*@common*/

async function tiktokPage(url: string, token: string): Promise<Json> {
  // TikTok answers HTTP 200 with code 40100 when rate limited
  for (let attempt = 0; ; attempt++) {
    const r = await getJson(url, { headers: { "Access-Token": token } });
    if (r.code === 40100 && attempt < 4) {
      await sleep(backoffMs * 2 ** attempt);
      continue;
    }
    if (r.code !== 0) throw new Error(`TikTok error ${r.code}: ${r.message}`);
    return r.data;
  }
}

schedules.cron("adSpend", "7 */6 * * *").run = (ctx) =>
  sync(ctx, async (_state, from, to) => {
    const base = setting(ctx, "TIKTOK_ADS_API_BASE", "https://business-api.tiktok.com");
    const version = setting(ctx, "TIKTOK_ADS_API_VERSION", "v2.0");
    const token = await secrets.get("TIKTOK_ADS_ACCESS_TOKEN");
    const rows: Row[] = [];
    for (const advertiser of ids(await secrets.get("TIKTOK_ADS_ADVERTISER_IDS"))) {
      for (const [a, b] of windows(from, to, 29)) {
        for (let page = 1; ; page++) {
          const q = query({
            advertiser_id: advertiser,
            report_type: "BASIC",
            data_level: "AUCTION_CAMPAIGN",
            dimensions: JSON.stringify(["campaign_id", "stat_time_day"]),
            metrics: JSON.stringify(METRICS),
            start_date: a,
            end_date: b,
            page,
            page_size: 1000,
          });
          const data = await tiktokPage(
            `${base}/open_api/${version}/report/integrated/get/?${q}`,
            token,
          );
          for (const it of data.list ?? []) {
            const m = it.metrics ?? {};
            rows.push({
              date: String(it.dimensions.stat_time_day).slice(0, 10),
              spend: num(m.spend),
              currency: m.currency || undefined,
              platform: SOURCE,
              accountId: advertiser,
              campaignId: String(it.dimensions.campaign_id),
              campaignName: m.campaign_name,
              impressions: num(m.impressions),
              clicks: num(m.clicks),
              platformConversions: num(m.conversion),
              platformConversionValue: num(m.total_complete_payment_rate),
            });
          }
          if (page >= num(data.page_info?.total_page)) break;
        }
      }
    }
    return rows;
  });
