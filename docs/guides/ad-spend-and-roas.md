# Ad spend

Ket keeps your daily ad spend next to your analytics, so spend, clicks and platform-reported conversions can be
read with the SQL editor (`ad_spend` view), `ad_spend.query`, scripts and, with the ROAS report, joined with
Ket's own attribution. Spend comes from *spend sources* of an environment:

| Kind | Where the rows come from |
|---|---|
| `integration` | the Google Ads, Meta Ads or LinkedIn Ads API, through an integration install with your own developer app |
| `upload` | CSV or XLSX files you upload (`ad_spend.upload`), with presets for the platforms' own exports |
| `sheet` | an HTTPS CSV or XLSX URL (a Google Sheets "publish to web" CSV link works), fetched on a schedule |
| `script` | a script's cron job that calls `utils.adSpend.upsert` (TikTok, Microsoft, Reddit, X, Snapchat, Pinterest, anything else) |

Each row is one source, reporting day and object (campaign, ad group or ad, by the source's `level`). Money is
kept twice: in the ad account's currency and in the environment's reporting currency (the revenue FX table at
import time). After changing the FX table, run `ad_spend.recompute_fx`.

## Connecting an ad platform

Ket ships no shared app credentials: register your own app with the platform, then add an integration install.

1. **Google Ads** (`google_ads`): an OAuth client (web application) in Google Cloud with the Google Ads API
   enabled and a developer token from the Ads API Center. Set `client_id`, `client_secret`, `developer_token` and,
   for accounts under a manager account, `login_customer_id` (10 digits).
2. **Meta Ads** (`meta_ads`): a Meta app with Facebook Login and the Marketing API; set `app_id` and `app_secret`.
   A pasted system-user token (`access_token`) also works and never expires.
3. **LinkedIn Ads** (`linkedin_ads`): a LinkedIn app with Marketing Developer Platform access (scopes `r_ads`,
   `r_ads_reporting`); set `client_id` and `client_secret`.

Then connect it: `integrations.oauth_start` (with your `redirect_uri`, the one registered in the app) returns the
platform's consent URL and a signed `state`; after you approve, the platform redirects with `code` and `state`,
and `integrations.oauth_finish` stores the tokens in the vault. Tokens are never returned.

- Meta's long-lived user token lasts about 60 days: a daily job renews it in its last 7 days
  (`fb_exchange_token`). When renewal fails the install turns `degraded` and the org webhook
  `ad_spend.token_refresh_failed` fires; reconnect before the token lapses.
- LinkedIn refresh tokens last about a year: the install turns `degraded` (and the same webhook fires) 14 days
  before.

## Creating a source

```json
{"name": "google-main", "kind": "integration", "integration": "google-ads", "accounts": ["1234567890"],
 "level": "campaign", "restatement_days": 7, "schedule_hours": 6}
```

`ad_spend_sources.create` with an install syncs right away and every `schedule_hours` after that. Each sync reads
the window from `last_synced_day − restatement_days` to today (the last 30 days on the first sync), and the rows
of that window replace the earlier ones, so restated spend and late conversions are picked up and campaigns the
platform no longer reports for those days disappear. Nothing is written unless every account answered.
`ad_spend_sources.backfill` imports history in month windows (Google and Meta 37 months, LinkedIn 24); a failed
backfill resumes from its cursor with `resume` set to its run id. `ad_spend_sources.runs` shows every run.

Levels: `campaign` (default), `ad_group` or `ad`. On LinkedIn a campaign group is Ket's campaign, a LinkedIn
campaign is the ad group and a creative is the ad.

### Platform-reported conversions

Each row also stores the platform's own conversions and value (`platform_conversions`,
`platform_conversion_value_*`), for comparison only. `conversions` on the source chooses them:

- Meta: `action_types` (default: the first present of `omni_purchase`, `purchase`,
  `offsite_conversion.fb_pixel_purchase`, so pixel and Conversions API events are not counted twice),
  `action_attribution_windows` (default `["7d_click", "1d_view"]`), `use_unified_attribution_setting` (default
  true).
- Google: `metric` `conversions` (default) or `all_conversions`; `conversion_actions` (resource names) keeps only
  those actions.
- LinkedIn: external website conversions and their value.

### API versions

Every source pins its platform's API version (`api_version`, the kind's default at creation;
`ad_spend_sources.versions` lists them with known sunsets). 30 days before the pin's sunset the source turns
`degraded` and `ad_spend.api_version_sunsetting` fires. `ad_spend_sources.repin` tests the new version (the account
list) before switching and keeps the old pin when the test fails. A Ket release that drops a version moves its
sources to the new default and logs a `repin` run.

## Uploads and sheets

`ad_spend.upload` takes a CSV or XLSX file (base64, up to 50 MiB) and the source's column map, or one given with
the upload. A column map names a preset and/or maps fields:

```json
{"preset": "meta_ads", "fields": {"currency": {"const": "EUR"}}, "decimal": ",", "date_format": "DD/MM/YYYY"}
```

Fields: `date` and `spend` (required), `campaign_id` or `campaign_name` (required), `currency`, `platform`,
`account_id`, `ad_group_id`, `ad_group_name`, `ad_id`, `impressions`, `clicks`, `platform_conversions`,
`platform_conversion_value`, `utm_source`, `utm_medium`, `utm_campaign`, `utm_content`, `utm_term`. Each maps to
`{"column": "<header>"}` (case-insensitive; a trailing `*` matches by prefix, as in `Amount spent*`) or
`{"const": "<value>"}`. The header row may sit below a title and a date range, as platform exports have it;
`Total` rows are skipped. Presets (`ad_spend_sources.presets`): `google_ads`, `meta_ads`, `linkedin_ads`,
`tiktok_ads`, `microsoft_ads`, `reddit_ads`.

An upload replaces the source's rows of the dates in the file (`replace_dates: false` adds instead). The upload
run lists rejected rows with their file line and reason. Sheet sources use the same map; unchanged files are
skipped (ETag, Last-Modified and a content hash).

## Script sources

A script source names a script and one of its cron jobs:

```ts
capabilities({ adSpend: "write" });

schedules.cron("tiktokSpend", "0 */6 * * *").run = async () => {
  const state = (await utils.adSpend.state("tiktok")) as { refreshToken?: string } | null;
  const rows = [{ date: "2026-12-04", spend: 120.5, currency: "USD", campaignId: "1801", campaignName: "Winter" }];
  const { rejected } = await utils.adSpend.upsert("tiktok", rows);
  if (rejected.length > 0) console.warn(JSON.stringify(rejected));
  await utils.adSpend.setState("tiktok", { cursor: "2026-12-04", refreshToken: state?.refreshToken ?? null });
};
```

`utils.adSpend.upsert` validates each row, converts it to the reporting currency and replaces rows of the same
date, campaign, ad group and ad; `utils.adSpend.query` reads aggregates (`adSpend: "read"`).
`utils.adSpend.state` / `setState` keep up to 16 KiB of JSON per source, encrypted, for cursors and rotated
tokens. `ad_spend_sources.sync` on a script source runs its job now.

## Monitoring

Sources show `status` (`new`, `ok`, `degraded`, `failing` after 3 failed syncs in a row), `freshness_hours` and
the last error. Webhooks: `ad_spend.sync_failed` (once per source and day), `ad_spend.source_degraded`,
`ad_spend.api_version_sunsetting` and the org event `ad_spend.token_refresh_failed`. Alert rules can watch the
metric `ad_spend.freshness_hours` (per source and platform) and the event `ad_spend.sync_failed`.

## Permissions

`ad_spend:read` lists sources and queries spend; `ad_spend:write` creates, syncs, uploads and upserts;
`ad_spend:delete` runs `ad_spend.delete_range`. Analysts and viewers read, developers read and write.
