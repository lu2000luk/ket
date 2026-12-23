# Ad spend and ROAS

Ket imports what you spend on ads each day and joins it with its own attribution, so you see the revenue, conversions and
new customers each campaign brought for its cost. Three steps:

1. [Connect a spend source](#spend-sources).
2. [Tag your ads](#tag-your-ads) so a visit names its campaign.
3. [Set your goals](#goals) and open the [ROAS report](#the-roas-report) at `/attribution/spend`.

The checklist on that page says which step is missing.

## The ROAS report

ROAS is the revenue Ket credits to a campaign divided by its spend: 3.0 means 3 back for every 1 spent.

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/ad-spend/report" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"date_range": {"from": "-30d"}, "group_by": "campaign",
       "goals": [{"event": "purchase", "name": "Purchase", "revenue": true}]}'
```

| Column | |
|---|---|
| Spend, impressions, clicks | from the platform, in your reporting currency |
| Conversions and cost per conversion | per goal, credited by the model |
| Revenue and ROAS | of the goal marked revenue |
| Cost per customer | of the goal marked customer |
| Reported conversions, value and ROAS | the platform's own claim, for comparison |

Rows can be channels, platforms, sources, campaigns, ad groups, ads or single UTM values. The model is
[last non-direct](attribution-models.md) with a 30-day lookback unless you change it. `compare: "previous"` adds the period
before.

Two rows keep the totals honest. **Unattributed** is spend that no visit could be matched to; it still counts in the total
ROAS. **Unpaid** is conversions that no ad brought.

### Goals

A goal is what you count as a result. Set the default ones under `/attribution/spend/settings`, or pass `goals` to a report
(up to 10):

| Kind | Counts |
|---|---|
| `event` | an event with optional filters. `count: "unique"` counts people instead of events |
| `saved` | one of the default goals, by key |
| `table` | rows of a table the SQL editor can read, for example orders from your warehouse |

Mark one goal `revenue: true` and one `customer: true`: they fill ROAS and cost per customer. `value_property` names the event
property that holds the amount and `currency_property` its currency.

### Tag your ads

Put the platform's campaign id in `utm_id`. Ids survive renaming a campaign, names do not. Set this once per account, where the
platform asks for a tracking template, URL suffix or URL parameters:

| Platform | Parameters |
|---|---|
| Google Ads | `utm_source=google&utm_medium=cpc&utm_id={campaignid}&utm_term={adgroupid}&utm_content={creative}` |
| Meta Ads | `utm_source=facebook&utm_medium=paid_social&utm_id={{campaign.id}}&utm_term={{adset.id}}&utm_content={{ad.id}}` |
| LinkedIn Ads | `utm_source=linkedin&utm_medium=paid_social&utm_id={{CAMPAIGN_ID}}&utm_content={{CREATIVE_ID}}` |
| Microsoft Ads | `utm_source=bing&utm_medium=cpc&utm_id={CampaignId}&utm_term={AdGroupId}&utm_content={AdId}` |
| TikTok Ads | `utm_source=tiktok&utm_medium=paid_social&utm_id=__CAMPAIGN_ID__&utm_term=__AID__&utm_content=__CID__` |
| Pinterest Ads | `utm_source=pinterest&utm_medium=paid_social&utm_id={campaignid}&utm_term={adgroupid}&utm_content={adid}` |
| Snapchat Ads | `utm_source=snapchat&utm_medium=paid_social&utm_id={{campaign.id}}&utm_term={{adSet.id}}&utm_content={{ad.id}}` |
| Reddit Ads | `utm_source=reddit&utm_medium=paid_social&utm_id={{CAMPAIGN_ID}}&utm_content={{AD_ID}}` |
| X Ads | write the campaign's id or name yourself: `utm_source=x&utm_medium=paid_social&utm_campaign=<name>` |

Platforms change these placeholders. Preview an ad, click it, and check that the address has numbers and not the
placeholder's name.

### How spend finds its visits

The first rule that fits decides:

1. a manual map you made
2. `utm_id` equal to a campaign id (`utm_term` and `utm_content` then give the ad group and the ad)
3. `utm_campaign` equal to a campaign's name. Case, spaces, `-` and `_` do not matter
4. the platform, by click id or `utm_source`: the visit counts for the platform's "(other)" row

Make a map when old links have other names. It connects spend, by platform, source, campaign id or name pattern, with visits, by
UTM patterns:

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/ad-spend/maps" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"name": "Brand search", "platform": "google_ads", "campaign_id": "1234567890",
       "utm_source": "google", "utm_campaign": "brand*"}'
```

`ad_campaign_maps.suggest` proposes maps and `ad_campaign_maps.preview` shows what one would match.

Source aliases say which `utm_source` values belong to a platform:

| Platform | Default aliases |
|---|---|
| Google Ads | `google`, `adwords`, `youtube`, `display`, `gmail`, `google_maps`, `google_discover` |
| Meta Ads | `facebook`, `fb`, `instagram`, `ig`, `messenger`, `whatsapp`, `audience_network`, `threads` |
| LinkedIn Ads | `linkedin`, `li` |
| Microsoft Ads | `bing`, `microsoft`, `msads` |
| TikTok, Reddit, Pinterest Ads | `tiktok`; `reddit`; `pinterest` |
| Snapchat, X Ads | `snapchat`, `snap`; `x`, `twitter` |

Click ids name the platform without any tags. Meta adds `fbclid` to ordinary posts as well, so it counts as an ad only when
`utm_medium` is a paid one (`cpc`, `ppc`, `paid…`, `retargeting`).

### Find what is wrong

`/attribution/spend/audit` lists tagging problems, each with a fix you can apply and undo:

| Issue | Means |
|---|---|
| Not linked | a campaign costs money and no visit was matched to it |
| Name collision | two campaigns have the same name once case and separators are ignored |
| Missing `utm_source` | visits with a campaign but no source |
| Unknown `utm_source` | paid visits from a source no alias knows |
| Source mismatch | one platform's campaign name with another platform's source |
| Untagged spend | a platform has spend and no visits at all |

The checklist on `/attribution/spend` covers six points: a spend source, a goal, a revenue goal, a customer goal, enough
spend matched to visits (80 % at first) and API versions that are not about to end.
[`ad_spend.diagnose`](../reference/api/insights/ad_spend.diagnose.md) returns the checklist, the state of every source and the
fixes in one answer, for agents and monitoring.

The settings (`ad_spend_settings.update`) hold the aliases, the default goals, the numbers at the top of the page, the coverage
target and which accounts are tests and left out.

## Spend sources

Spend comes from the spend sources of an environment. Besides the report, it can be read with the SQL editor (`ad_spend`
view), `ad_spend.query` and scripts.

| Kind | Where the rows come from |
|---|---|
| `integration` | the Google Ads, Meta Ads or LinkedIn Ads API, through an integration install with your own developer app |
| `upload` | CSV or XLSX files you upload (`ad_spend.upload`), with presets for the platforms' own exports |
| `sheet` | an HTTPS CSV or XLSX URL (a Google Sheets "publish to web" CSV link works), fetched on a schedule |
| `object_store` | CSV, XLSX, JSON or NDJSON files in S3, R2, GCS or Azure Blob, listed on a schedule |
| `table` | a table or view of your analytics backend that the SQL editor reads, queried on a schedule |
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
`{"const": "<value>"}` (table sources also take `{"expr": "<SQL>"}`). The header row may sit below a title and a date range, as platform exports have it;
`Total` rows are skipped. Presets (`ad_spend_sources.presets`): `google_ads`, `meta_ads`, `linkedin_ads`,
`tiktok_ads`, `microsoft_ads`, `reddit_ads`.

An upload replaces the source's rows of the dates in the file (`replace_dates: false` adds instead). The upload
run lists rejected rows with their file line and reason. Sheet sources use the same map; unchanged files are
skipped (ETag, Last-Modified and a content hash).

## Object-store sources

An `object_store` source lists a bucket prefix on its schedule (`schedule_hours`, default 6) and imports the
matching files with its column map:

```json
{
  "kind": "object_store",
  "name": "exports",
  "file": {"provider": "s3", "bucket": "acme-spend", "prefix": "ads/", "glob": "*.csv", "pick": "latest"},
  "credentials": {"access_key_id": "AKIA...", "secret_access_key": "..."},
  "column_map": {"preset": "tiktok_ads"}
}
```

- `provider`: `s3` (AWS, or any S3-compatible `endpoint` such as MinIO), `r2` (`account_id` or `endpoint`), `gcs`
  (HMAC keys from the bucket's interoperability settings) or `azure` (`bucket` is the container; credentials are
  the storage `account` and its base64 `key`). Credentials are sealed in the vault and never returned.
- `glob` matches the key below the prefix: `*` any characters but `/`, `**` anything, `?` one character.
- `format`: `csv`, `xlsx`, `json` (an array of objects, or one under `data`, `rows`, `items`, `results` or
  `records`) or `ndjson`; by default each file's extension decides. JSON keys of nested objects become dotted
  columns: map `{"column": "metrics.spend"}`.
- `pick: "latest"` imports the newest matching file and replaces the dates it holds; `pick: "all"` imports every
  new or changed file, oldest first. Files already imported with the same ETag are skipped; files over 200 MiB are
  skipped and listed on the run.

## Table sources

A `table` source reads spend that already sits in your warehouse: a table or view the SQL editor can read (an
imported or ELT table, or a saved SQL view of the project). Each field maps to a column, a constant or a SQL
expression in the editor's dialect:

```json
{
  "kind": "table",
  "name": "warehouse",
  "table": {"table": "ad_costs"},
  "column_map": {"fields": {
    "date": {"column": "day"},
    "campaign_name": {"column": "campaign"},
    "spend": {"expr": "cost_micros / 1e6"},
    "currency": {"const": "USD"}
  }}
}
```

Each run selects the restatement window (every row on the first run) as the environment's own SQL user, so it can
read only what the SQL editor shows for that environment, and replaces the source's rows of the window. A run
reads at most 99 999 rows: aggregate by day and campaign in a view when the raw table is larger. Creating or
testing a table source needs `sql:read` and `pii:read` as well, since it copies raw values.

## Testing a column map

`ad_spend_sources.test_mapping` runs a map without writing: against a file (`content`, base64), a sheet URL, the
newest matching object-store file or a table's last 90 days. Pass `source` for a saved source (its map and
settings, overridden by what you give) or `kind` with its settings for a new one. It returns the rows read, valid
and rejected, the first 20 normalized rows, the errors per field with counts and samples, the date range, the
currencies and the spend total per currency. `blocking` is true while a required field (date, spend, the
campaign, currency) has errors or the map cannot read the input; the source form does not save then.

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

### The template pack

Ket ships a finished script for six more platforms. **From template** on `/attribution/spend/sources` commits it to your
repository as `scripts/ad-spend-<platform>/index.ts`, asks for its secrets and creates the source. It syncs every 6 hours.

| Platform | You need | Secrets |
|---|---|---|
| TikTok (`tiktok_ads`) | a TikTok for Business app and a long-lived advertiser token | `TIKTOK_ADS_ACCESS_TOKEN`, `TIKTOK_ADS_ADVERTISER_IDS` |
| Microsoft (`microsoft_ads`) | an app on the Microsoft identity platform, consent with the scopes `https://ads.microsoft.com/msads.manage offline_access`, a developer token | `MICROSOFT_ADS_CLIENT_ID`, `MICROSOFT_ADS_CLIENT_SECRET`, `MICROSOFT_ADS_REFRESH_TOKEN`, `MICROSOFT_ADS_DEVELOPER_TOKEN`, `MICROSOFT_ADS_CUSTOMER_ID`, `MICROSOFT_ADS_ACCOUNT_IDS` |
| Reddit (`reddit_ads`) | a Reddit app, consent with `duration=permanent` and the scope `adsread` | `REDDIT_ADS_CLIENT_ID`, `REDDIT_ADS_CLIENT_SECRET`, `REDDIT_ADS_REFRESH_TOKEN`, `REDDIT_ADS_ACCOUNT_IDS` |
| Snapchat (`snapchat_ads`) | a Snap Business app, consent with the scope `snapchat-marketing-api` | `SNAPCHAT_ADS_CLIENT_ID`, `SNAPCHAT_ADS_CLIENT_SECRET`, `SNAPCHAT_ADS_REFRESH_TOKEN`, `SNAPCHAT_ADS_ACCOUNT_IDS` |
| Pinterest (`pinterest_ads`) | a Pinterest app, consent with the scopes `ads:read,user_accounts:read` | `PINTEREST_ADS_CLIENT_ID`, `PINTEREST_ADS_CLIENT_SECRET`, `PINTEREST_ADS_REFRESH_TOKEN`, `PINTEREST_ADS_ACCOUNT_IDS` |
| X (`x_ads`) | an X app with Ads API access and the tokens of an account user | `X_ADS_CONSUMER_KEY`, `X_ADS_CONSUMER_SECRET`, `X_ADS_ACCESS_TOKEN`, `X_ADS_ACCESS_TOKEN_SECRET`, `X_ADS_ACCOUNT_IDS` |

Account ids are comma separated. Three config values tune every template: `AD_SPEND_RESTATEMENT_DAYS` (7, how many past days
each run reads again), `AD_SPEND_FIRST_RUN_DAYS` (30) and `AD_SPEND_BACKOFF_MS` (1000).

The script is yours to edit. When a new Ket version ships a newer template, an unchanged copy can be updated and an edited one
is never overwritten: you see the difference.

## Monitoring

Sources show `status` (`new`, `ok`, `degraded`, `failing` after 3 failed syncs in a row), `freshness_hours` and
the last error. Webhooks: `ad_spend.sync_failed` (once per source and day), `ad_spend.source_degraded`,
`ad_spend.api_version_sunsetting` and the org event `ad_spend.token_refresh_failed`. Alert rules can watch the
metric `ad_spend.freshness_hours` (per source and platform) and the event `ad_spend.sync_failed`.

## Permissions

`ad_spend:read` lists sources and queries spend; the report, the audit and the diagnosis need `insights:read` as well; `ad_spend:write` creates, syncs, uploads and upserts;
`ad_spend:delete` runs `ad_spend.delete_range`. Analysts and viewers read, developers read and write.

An environment has at most 50 sources. `ad_spend.upsert` takes up to 10 000 rows a call.
