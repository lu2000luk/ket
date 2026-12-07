// Ket ad spend template (22 §9.7): Snapchat Ads daily spend by campaign into the spend source "snapchat_ads".
// A plain script: edit it freely. A newer Ket version shows its template as a diff and never overwrites an edited copy.
// @template snapchat_ads
// @version 1
// @title Snapchat Ads
// @api Marketing API v1 (campaign stats)
// @secrets SNAPCHAT_ADS_CLIENT_ID SNAPCHAT_ADS_CLIENT_SECRET SNAPCHAT_ADS_REFRESH_TOKEN SNAPCHAT_ADS_ACCOUNT_IDS
// @hosts accounts.snapchat.com adsapi.snapchat.com
// @config SNAPCHAT_ADS_API_BASE SNAPCHAT_ADS_AUTH_BASE AD_SPEND_RESTATEMENT_DAYS AD_SPEND_FIRST_RUN_DAYS AD_SPEND_BACKOFF_MS
//
// SNAPCHAT_ADS_CLIENT_ID / _CLIENT_SECRET: your Snap Business app; SNAPCHAT_ADS_REFRESH_TOKEN from its consent
// (scope snapchat-marketing-api); SNAPCHAT_ADS_ACCOUNT_IDS: ad account ids, comma separated.
capabilities({ adSpend: "write" });

const SOURCE = "snapchat_ads";
const FIELDS = "impressions,swipes,spend,conversion_purchases,conversion_purchases_value";

/*@common*/

schedules.cron("adSpend", "23 */6 * * *").run = (ctx) =>
  sync(ctx, async (state, from, to) => {
    const base = setting(ctx, "SNAPCHAT_ADS_API_BASE", "https://adsapi.snapchat.com");
    const auth = setting(ctx, "SNAPCHAT_ADS_AUTH_BASE", "https://accounts.snapchat.com");
    const access = await refreshAccess(
      state,
      `${auth}/login/oauth2/access_token`,
      "SNAPCHAT_ADS_REFRESH_TOKEN",
      {
        client_id: await secrets.get("SNAPCHAT_ADS_CLIENT_ID"),
        client_secret: await secrets.get("SNAPCHAT_ADS_CLIENT_SECRET"),
      },
    );
    const headers = { authorization: `Bearer ${access}` };
    const rows: Row[] = [];
    for (const account of ids(await secrets.get("SNAPCHAT_ADS_ACCOUNT_IDS"))) {
      const acct = await getJson(`${base}/v1/adaccounts/${account}`, { headers });
      const currency = acct.adaccounts?.[0]?.adaccount?.currency || undefined;
      const campaigns: Array<{ id: string; name: string }> = [];
      for (let url: string | null = `${base}/v1/adaccounts/${account}/campaigns`; url; ) {
        const page = await getJson(url, { headers });
        for (const c of page.campaigns ?? []) campaigns.push(c.campaign);
        url = page.paging?.next_link ?? null;
      }
      for (const c of campaigns)
        for (const [a, b] of windows(from, to, 31)) {
          const q = query({
            granularity: "DAY",
            fields: FIELDS,
            start_time: `${a}T00:00:00.000Z`,
            end_time: `${addDays(b, 1)}T00:00:00.000Z`,
          });
          const stats = await getJson(`${base}/v1/campaigns/${c.id}/stats?${q}`, { headers });
          for (const ts of stats.timeseries_stats ?? [])
            for (const day of ts.timeseries_stat?.timeseries ?? []) {
              const s = day.stats ?? {};
              rows.push({
                date: String(day.start_time).slice(0, 10),
                spend: fromMicros(s.spend),
                currency,
                platform: SOURCE,
                accountId: account,
                campaignId: c.id,
                campaignName: c.name,
                impressions: num(s.impressions),
                clicks: num(s.swipes),
                platformConversions: num(s.conversion_purchases),
                platformConversionValue: fromMicros(s.conversion_purchases_value),
              });
            }
        }
    }
    return rows;
  });
