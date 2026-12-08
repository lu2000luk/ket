// Ket ad spend template (22 §9.7): X Ads daily spend by campaign into the spend source "x_ads".
// A plain script: edit it freely. A newer Ket version shows its template as a diff and never overwrites an edited copy.
// @template x_ads
// @version 1
// @title X Ads
// @api Ads API v12 (synchronous stats, OAuth 1.0a)
// @secrets X_ADS_CONSUMER_KEY X_ADS_CONSUMER_SECRET X_ADS_ACCESS_TOKEN X_ADS_ACCESS_TOKEN_SECRET X_ADS_ACCOUNT_IDS
// @hosts ads-api.x.com
// @config X_ADS_API_BASE AD_SPEND_RESTATEMENT_DAYS AD_SPEND_FIRST_RUN_DAYS AD_SPEND_BACKOFF_MS
//
// X_ADS_CONSUMER_KEY / _CONSUMER_SECRET: your X app (it needs Ads API access); X_ADS_ACCESS_TOKEN / _SECRET: the
// user context token of an account user; X_ADS_ACCOUNT_IDS: ads account ids, comma separated.
capabilities({ adSpend: "write" });

const SOURCE = "x_ads";
const VERSION = "12";

/*@common*/

/** RFC 3986 percent-encoding (OAuth 1.0a, RFC 5849 §3.6). */
const pct = (s: string) =>
  encodeURIComponent(s).replace(
    /[!'()*]/g,
    (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`,
  );

interface OAuth1 {
  consumerKey: string;
  consumerSecret: string;
  token: string;
  tokenSecret: string;
}

/** The Authorization header of a signed (HMAC-SHA1) OAuth 1.0a request (RFC 5849 §3.4). */
async function oauth1(method: string, url: string, k: OAuth1): Promise<string> {
  const u = new URL(url);
  const oauth: Record<string, string> = {
    oauth_consumer_key: k.consumerKey,
    oauth_nonce: crypto.randomUUID().replaceAll("-", ""),
    oauth_signature_method: "HMAC-SHA1",
    oauth_timestamp: String(Math.floor(Date.now() / 1000)),
    oauth_token: k.token,
    oauth_version: "1.0",
  };
  const params = [...u.searchParams.entries(), ...Object.entries(oauth)]
    .map(([a, b]) => [pct(a), pct(b)])
    .sort(([a1, b1], [a2, b2]) => (a1 < a2 ? -1 : a1 > a2 ? 1 : b1 < b2 ? -1 : b1 > b2 ? 1 : 0))
    .map(([a, b]) => `${a}=${b}`)
    .join("&");
  const baseUrl = `${u.protocol}//${u.host}${u.pathname}`;
  const text = `${method.toUpperCase()}&${pct(baseUrl)}&${pct(params)}`;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(`${pct(k.consumerSecret)}&${pct(k.tokenSecret)}`),
    { name: "HMAC", hash: "SHA-1" },
    false,
    ["sign"],
  );
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(text)));
  oauth.oauth_signature = btoa(String.fromCharCode(...sig));
  return `OAuth ${Object.entries(oauth)
    .map(([a, b]) => `${pct(a)}="${pct(b)}"`)
    .join(", ")}`;
}

const signedGet = async (url: string, k: OAuth1): Promise<Json> =>
  getJson(url, { headers: { authorization: await oauth1("GET", url, k) } });

const at = (a: unknown, i: number) => (Array.isArray(a) ? num(a[i]) : 0);

schedules.cron("adSpend", "37 */6 * * *").run = (ctx) =>
  sync(ctx, async (_state, from, to) => {
    const base = setting(ctx, "X_ADS_API_BASE", "https://ads-api.x.com");
    const k: OAuth1 = {
      consumerKey: await secrets.get("X_ADS_CONSUMER_KEY"),
      consumerSecret: await secrets.get("X_ADS_CONSUMER_SECRET"),
      token: await secrets.get("X_ADS_ACCESS_TOKEN"),
      tokenSecret: await secrets.get("X_ADS_ACCESS_TOKEN_SECRET"),
    };
    const rows: Row[] = [];
    for (const account of ids(await secrets.get("X_ADS_ACCOUNT_IDS"))) {
      const campaigns = new Map<string, { name: string; currency?: string }>();
      let cursor: string | undefined;
      do {
        const q = query({ count: 1000, cursor, with_deleted: "true" });
        const page = await signedGet(`${base}/${VERSION}/accounts/${account}/campaigns?${q}`, k);
        for (const c of page.data ?? [])
          campaigns.set(String(c.id), { name: c.name, currency: c.currency });
        cursor = page.next_cursor || undefined;
      } while (cursor);

      const all = [...campaigns.keys()];
      for (let i = 0; i < all.length; i += 20)
        for (const [a, b] of windows(from, to, 7)) {
          const q = query({
            entity: "CAMPAIGN",
            entity_ids: all.slice(i, i + 20).join(","),
            start_time: `${a}T00:00:00Z`,
            end_time: `${addDays(b, 1)}T00:00:00Z`,
            granularity: "DAY",
            metric_groups: "BILLING,ENGAGEMENT,WEB_CONVERSION",
            placement: "ALL_ON_TWITTER",
          });
          const stats = await signedGet(`${base}/${VERSION}/stats/accounts/${account}?${q}`, k);
          for (const e of stats.data ?? []) {
            const c = campaigns.get(String(e.id));
            const m = e.id_data?.[0]?.metrics ?? {};
            const days = Array.isArray(m.billed_charge_local_micro)
              ? m.billed_charge_local_micro.length
              : 0;
            for (let d = 0; d < days; d++) {
              if (m.billed_charge_local_micro[d] == null) continue; // no delivery that day
              rows.push({
                date: addDays(a, d),
                spend: at(m.billed_charge_local_micro, d) / 1_000_000,
                currency: c?.currency || undefined,
                platform: SOURCE,
                accountId: account,
                campaignId: String(e.id),
                campaignName: c?.name,
                impressions: at(m.impressions, d),
                clicks: at(m.clicks, d),
                platformConversions: at(m.conversion_purchases?.metric, d),
                platformConversionValue: at(m.conversion_purchases?.sale_amount, d) / 1_000_000,
              });
            }
          }
        }
    }
    return rows;
  });
