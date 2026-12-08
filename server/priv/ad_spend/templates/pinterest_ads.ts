// Ket ad spend template (22 §9.7): Pinterest Ads daily spend by campaign into the spend source "pinterest_ads".
// A plain script: edit it freely. A newer Ket version shows its template as a diff and never overwrites an edited copy.
// @template pinterest_ads
// @version 1
// @title Pinterest Ads
// @api API v5 (campaign analytics)
// @secrets PINTEREST_ADS_CLIENT_ID PINTEREST_ADS_CLIENT_SECRET PINTEREST_ADS_REFRESH_TOKEN PINTEREST_ADS_ACCOUNT_IDS
// @hosts api.pinterest.com
// @config PINTEREST_ADS_API_BASE AD_SPEND_RESTATEMENT_DAYS AD_SPEND_FIRST_RUN_DAYS AD_SPEND_BACKOFF_MS
//
// PINTEREST_ADS_CLIENT_ID / _CLIENT_SECRET: your Pinterest app; PINTEREST_ADS_REFRESH_TOKEN from its consent
// (scopes ads:read,user_accounts:read; refresh tokens rotate, the newest is kept in the source's state);
// PINTEREST_ADS_ACCOUNT_IDS: ad account ids, comma separated.
capabilities({ adSpend: "write" });

const SOURCE = "pinterest_ads";
const COLUMNS = [
  "SPEND_IN_MICRO_DOLLAR",
  "IMPRESSION_1",
  "CLICKTHROUGH_1",
  "TOTAL_CONVERSIONS",
  "TOTAL_CONVERSIONS_VALUE_IN_MICRO_DOLLAR",
].join(",");

/*@common*/

schedules.cron("adSpend", "29 */6 * * *").run = (ctx) =>
  sync(ctx, async (state, from, to) => {
    const base = setting(ctx, "PINTEREST_ADS_API_BASE", "https://api.pinterest.com");
    const access = await refreshAccess(
      state,
      `${base}/v5/oauth/token`,
      "PINTEREST_ADS_REFRESH_TOKEN",
      {},
      {
        authorization: basic(
          await secrets.get("PINTEREST_ADS_CLIENT_ID"),
          await secrets.get("PINTEREST_ADS_CLIENT_SECRET"),
        ),
      },
    );
    const headers = { authorization: `Bearer ${access}` };
    const rows: Row[] = [];
    for (const account of ids(await secrets.get("PINTEREST_ADS_ACCOUNT_IDS"))) {
      const acct = await getJson(`${base}/v5/ad_accounts/${account}`, { headers });
      const currency = acct.currency || undefined;
      const names = new Map<string, string>();
      let bookmark: string | undefined;
      do {
        const q = query({ page_size: 250, bookmark });
        const page = await getJson(`${base}/v5/ad_accounts/${account}/campaigns?${q}`, { headers });
        for (const c of page.items ?? []) names.set(String(c.id), c.name);
        bookmark = page.bookmark || undefined;
      } while (bookmark);

      const all = [...names.keys()];
      for (let i = 0; i < all.length; i += 250)
        for (const [a, b] of windows(from, to, 90)) {
          const q = query({
            start_date: a,
            end_date: b,
            campaign_ids: all.slice(i, i + 250).join(","),
            columns: COLUMNS,
            granularity: "DAY",
          });
          const stats = await getJson(
            `${base}/v5/ad_accounts/${account}/campaigns/analytics?${q}`,
            {
              headers,
            },
          );
          for (const s of stats ?? []) {
            const id = String(s.CAMPAIGN_ID);
            rows.push({
              date: String(s.DATE).slice(0, 10),
              spend: fromMicros(s.SPEND_IN_MICRO_DOLLAR),
              currency,
              platform: SOURCE,
              accountId: account,
              campaignId: id,
              campaignName: names.get(id),
              impressions: num(s.IMPRESSION_1),
              clicks: num(s.CLICKTHROUGH_1),
              platformConversions: num(s.TOTAL_CONVERSIONS),
              platformConversionValue: fromMicros(s.TOTAL_CONVERSIONS_VALUE_IN_MICRO_DOLLAR),
            });
          }
        }
    }
    return rows;
  });
