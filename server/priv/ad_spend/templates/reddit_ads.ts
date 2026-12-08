// Ket ad spend template (22 §9.7): Reddit Ads daily spend by campaign into the spend source "reddit_ads".
// A plain script: edit it freely. A newer Ket version shows its template as a diff and never overwrites an edited copy.
// @template reddit_ads
// @version 1
// @title Reddit Ads
// @api Ads API v3 (reports)
// @secrets REDDIT_ADS_CLIENT_ID REDDIT_ADS_CLIENT_SECRET REDDIT_ADS_REFRESH_TOKEN REDDIT_ADS_ACCOUNT_IDS
// @hosts www.reddit.com ads-api.reddit.com
// @config REDDIT_ADS_API_BASE REDDIT_ADS_AUTH_BASE AD_SPEND_RESTATEMENT_DAYS AD_SPEND_FIRST_RUN_DAYS AD_SPEND_BACKOFF_MS
//
// REDDIT_ADS_CLIENT_ID / _CLIENT_SECRET: your Reddit app; REDDIT_ADS_REFRESH_TOKEN from its consent
// (duration=permanent, scope adsread); REDDIT_ADS_ACCOUNT_IDS: ad account ids, comma separated.
capabilities({ adSpend: "write" });

const SOURCE = "reddit_ads";
const UA = "ket-ad-spend/1";

/*@common*/

/** Every page of a v3 list, following pagination.next_url. */
async function pages(first: string, init: FetchInit): Promise<Json[]> {
  const out: Json[] = [];
  for (let url: string | null = first; url; ) {
    const r = await getJson(url, init);
    out.push(r);
    url = r.pagination?.next_url ?? null;
  }
  return out;
}

schedules.cron("adSpend", "19 */6 * * *").run = (ctx) =>
  sync(ctx, async (state, from, to) => {
    const base = setting(ctx, "REDDIT_ADS_API_BASE", "https://ads-api.reddit.com");
    const auth = setting(ctx, "REDDIT_ADS_AUTH_BASE", "https://www.reddit.com");
    const access = await refreshAccess(
      state,
      `${auth}/api/v1/access_token`,
      "REDDIT_ADS_REFRESH_TOKEN",
      {},
      {
        authorization: basic(
          await secrets.get("REDDIT_ADS_CLIENT_ID"),
          await secrets.get("REDDIT_ADS_CLIENT_SECRET"),
        ),
        "user-agent": UA,
      },
    );
    const headers = { authorization: `Bearer ${access}`, "user-agent": UA };
    const rows: Row[] = [];
    for (const account of ids(await secrets.get("REDDIT_ADS_ACCOUNT_IDS"))) {
      const acct = await getJson(`${base}/api/v3/ad_accounts/${account}`, { headers });
      const currency = acct.data?.currency || undefined;
      const names = new Map<string, string>();
      for (const p of await pages(
        `${base}/api/v3/ad_accounts/${account}/campaigns?page.size=1000`,
        { headers },
      ))
        for (const c of p.data ?? []) names.set(String(c.id), c.name);

      for (const [a, b] of windows(from, to, 30)) {
        const reports = await pages(`${base}/api/v3/ad_accounts/${account}/reports`, {
          method: "POST",
          headers,
          json: {
            data: {
              starts_at: `${a}T00:00:00Z`,
              ends_at: `${addDays(b, 1)}T00:00:00Z`,
              breakdowns: ["DATE", "CAMPAIGN_ID"],
              fields: [
                "SPEND",
                "IMPRESSIONS",
                "CLICKS",
                "CONVERSION_PURCHASE_CLICKS",
                "CONVERSION_PURCHASE_TOTAL_VALUE",
              ],
            },
          },
        });
        for (const r of reports)
          for (const m of r.data?.metrics ?? []) {
            const id = String(m.campaign_id);
            rows.push({
              date: String(m.date).slice(0, 10),
              spend: fromMicros(m.spend),
              currency,
              platform: SOURCE,
              accountId: account,
              campaignId: id,
              campaignName: names.get(id),
              impressions: num(m.impressions),
              clicks: num(m.clicks),
              platformConversions: num(m.conversion_purchase_clicks),
              platformConversionValue: fromMicros(m.conversion_purchase_total_value),
            });
          }
      }
    }
    return rows;
  });
