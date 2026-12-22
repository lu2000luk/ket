# Ket as a non-collector

You can keep PostHog, Umami, Matomo or Plausible as the collector in your apps and not install a Ket SDK at all. Ket
then receives their data continuously:

| Source | What Ket gets | How | How fresh |
|---|---|---|---|
| [PostHog](#setting-up-posthog) | every event, users | PostHog pushes to Ket | seconds |
| [Umami](#setting-up-umami) | every event, sessions, identified users | Ket polls every minute | 1 to 2 minutes |
| [Matomo](#setting-up-matomo) | every action of a visit, users | Ket polls every minute | 1 to 2 minutes |
| [Plausible](#setting-up-plausible) | totals by hour and day, **no events and no users** | Ket polls every 15 minutes | 15 to 20 minutes |

Imported events work wherever their detail allows:

- users, profiles, the user store and identity merges (`$identify` with `$anon_distinct_id`);
- cohorts, flag targeting on user properties and cohorts, and `ctx.user` in scripts, including the AI router hooks
  (`ai.onRequest.initialPickModel`, `ai.conversation.newMessage`);
- trends, funnels, retention, paths, stickiness, lifecycle, web analytics, dashboards, alert rules and reports;
- event hooks: a live import fires `events.trigger:<name>` (and its `.background` variant) like an SDK event, so a
  script can react to a PostHog event or a Matomo goal.

Ket's server-side features need no browser SDK either: the AI proxy, flags evaluated server-side, scripts, crashes
through a Sentry SDK pointed at Ket, and feedback.

Plausible has no events to import, so it feeds web analytics and trends only: see
[Aggregate-only sources](#aggregate-only-sources).

## How imported events are stored

Imported events go through the same pipeline as SDK events (limits, PII policy, governance, enrichment) into the
same tables, marked so they never blur with what Ket collected itself:

| Field | Value |
|---|---|
| `events.source` | `import:posthog`, `import:umami` or `import:matomo` (Ket's own events have `sdk`) |
| `properties.$import_integration` | the integration's `int_...` id |
| `properties.$import_id` | the source's own id of the event |
| `uuid` | derived from the integration and that id, so a redelivery, an overlapping poll or a repeated backfill is stored once |

PostHog's event names stay as they are (`$pageview`, `$autocapture`, `$identify`, your own). A known user's `distinct_id`
becomes the app user id, an anonymous one the anonymous id; PostHog person properties become `$set`. If you
identify users with the same id in the source and in your backend, imported users are the same Ket users your server
SDK and the AI proxy see.

## Setting up PostHog

1. In Ket, **Settings > Integrations > Add > PostHog**, in the environment the events belong to (an organization
   or project install sets **Environment** instead). Saving shows the inbound URL and its secret once.
2. In PostHog, **Data pipelines > Destinations > New > HTTP Webhook**:
   - **Webhook URL**: the inbound URL;
   - **Headers**: `Authorization: Bearer <the secret>`;
   - **JSON body**: keep the default `{"event": "{event}", "person": "{person}"}`;
   - filters as you like (all events by default).
3. **Test** the integration in Ket, then enable the destination. Events show up in seconds; PostHog retries a
   failed delivery up to 3 times.

The inbound endpoint also accepts a list of payloads, raw PostHog events and `{"batch": [...]}` bodies.

### History

Start a backfill on the integration (**Backfill**, or `integrations.backfill` with `from` and `to`). It reads one of:

- **A batch export (recommended)**: create a PostHog S3 batch export (events model, JSON Lines, gzip or none;
  optionally a second one with the persons model) to any S3-compatible bucket and give Ket the bucket, prefix,
  endpoint (empty for AWS), region and a read-only access key. Ket reads the newest file first and records each
  finished file, so an interrupted backfill with the same window continues where it stopped. Persons rows become
  `$set` events. Parquet and Brotli files are skipped.
- **HogQL**: for small projects, a personal API key with `query:read` and the project id. Ket pages with
  `POST /api/projects/:id/query/` by `(timestamp, uuid)`, one request at a time, and waits out `429` answers.
  PostHog does not intend `/query` for exports, so prefer the batch export for large histories.

Backfills do not fire event hooks and keep PostHog's timestamps as they are.

**Sync now** pulls what is newer than the last HogQL cursor (the first time, the last hour), for example after the
destination was paused.

## Setting up Umami

Works with Umami 2 and 3, self-hosted, and Umami Cloud.

1. In Umami, copy the website's id (**Settings > Websites > Edit**). For Umami Cloud make an API key; for a
   self-hosted Umami use an API key or a user name and password (a view-only team member is enough).
2. In Ket, **Settings > Integrations > Add > Umami**: the website id and the key, and for a self-hosted Umami its URL.
3. **Test**, then save. Polls import from now on; [backfill](#backfills) the history.

The same with the API:

```bash
curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/integrations" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{
    "project_id": "prj_01h455vb4pex5vsknk084sn02q",
    "env_id": "env_01h455vb4pex5vsknk084sn02q",
    "kind": "umami",
    "name": "umami",
    "config": {"host": "https://umami.example.com", "website_id": "b59e9c65-ae32-47f1-8400-119fcf4861c4"},
    "credentials": {"username": "ket", "password": "https://ket-secret.invalid/UMAMI_PASSWORD"}
  }'
```

| Umami | Ket |
|---|---|
| page view | `$pageview` with URL, title, referrer and, with marketing consent (`consent_basis`), campaign tags |
| custom event | an event of the same name, with its event data as properties |
| session | a Ket session; `umami:<session id>` is the anonymous id |
| `umami.identify("user-1", {...})` | the app user id `user-1`, its data as user properties |

Each poll reads 5 minutes again (`overlap_s`) for events that arrive late; what Ket already has is not written twice.
Event data costs one request per event, so a window reads at most `max_detail_requests` (1000); events over it arrive
without properties, and the run says how many (**Without properties**). Ket sends one request per second
(`request_interval_ms`), below Umami Cloud's limit of 50 per 15 seconds, and waits when Umami answers `429`.

## Setting up Matomo

Works with Matomo On-Premise and Matomo Cloud.

1. In Matomo, make an auth token of a user with **view** access to the site
   (**Personal > Security > Auth tokens**), and note the site id.
2. In Ket, **Settings > Integrations > Add > Matomo**: Matomo's URL, the site id and the token.
3. **Test** (it says whether the Visits Log is on), then save.

| Matomo | Ket |
|---|---|
| page view | `$pageview` |
| event | `{category}/{action}` (change it with `event_name`), with `category`, `action`, `name` and `value` |
| goal | `$goal` with `goal`; its revenue as `revenue` |
| order, abandoned cart | `$purchase` and `$cart_updated`, with the items |
| download, outlink, site search | `$download`, `$outlink`, `$search` |
| visit | a Ket session; the visitor id is the anonymous id, the user id the app user id |
| custom dimensions | user or event properties, named in `custom_dimensions` (`{"1": "plan"}`) |

A visit grows while it lasts and Matomo answers it whole each time; Ket writes only its new actions.

**With the Visits Log off** (a privacy setting in Matomo) Matomo has no visits to give. The integration then shows
**degraded** with that reason, and Ket imports Matomo's reports as [totals](#aggregate-only-sources) every 15 minutes
(`aggregate_interval_s`). Turn the log on again and the next poll goes back to visits by itself.

## Setting up Plausible

Works with Plausible Cloud (the Stats API needs a plan that has it) and Community Edition.

1. In Plausible, make a **Stats API** key (**Account settings > API keys**).
2. In Ket, **Settings > Integrations > Add > Plausible**: the site's domain and the key; for Community Edition also
   its URL.
3. Set the environment's [primary analytics source](#the-primary-analytics-source) to Plausible, or pick it as the
   source in web analytics and insights.

Every 15 minutes Ket reads yesterday and today again, by hour and by day: the totals, then a breakdown each by page,
entry and exit page, hostname, goal, source, channel, UTM tag, device, browser, OS, country, region and city.

Plausible allows 600 requests per hour for a whole team. Ket stops at 540 (`requests_per_hour`) over all integrations
with the same key, keeps a fifth of that free from backfills, and continues in the next hour where it stopped. For
several sites on one key, choose fewer `breakdowns`, turn `hourly_breakdowns` off or raise `poll_interval_s`.

## Aggregate-only sources

Plausible, and Matomo while its Visits Log is off, give Ket totals, not events. With such a source selected:

| Works | Not available |
|---|---|
| web analytics: visitors, page views, visits, bounce rate, visit duration, top pages, sources, countries, devices | live visitors, web vitals, engagement |
| trends of `$pageview`, of the source's goals by name, and of any imported number as `$imported:<metric>` (`visitors`, `visits`, `bounces`, ...), with one breakdown | filters, funnels, retention, paths, stickiness, lifecycle |
| dashboards, scheduled reports | users, cohorts, sessions, flags on user properties, `ctx.user` |

When you leave the tool, disable its integration: its totals stay readable as a source. Deleting the integration keeps
them too, until you add another one of the same kind.

Where something is not available Ket says so, instead of an empty chart. The API answers `invalid_input` with
`details.reason: "aggregate_only"`. [`insights.sources`](../reference/api/insights/insights.sources.md) lists an
environment's sources and which are aggregate-only.

A trend of the last 30 days of Plausible page views by country:

```bash
curl -X POST "https://ket.example.com/api/v1/environments/$ENV_ID/insights/query" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{
    "query": {
      "kind": "trends",
      "date_range": {"from": "-30d"},
      "interval": "day",
      "series": [{"event": "$pageview", "math": "total"}],
      "breakdown": {"scope": "event", "prop": "$geo_country"},
      "source": "import:plausible"
    }
  }'
```

Visitors are counted per day by the source, so the visitors of a longer range are the sum of its days: someone who
came on two days counts twice. Plausible's own page shows a lower number there.

## Backfills

**Backfill** on the integration's page (or `integrations.backfill` with `from` and `to`) imports history, the newest
day first, while live data keeps arriving. It can be canceled; the same dates continue an unfinished one, and nothing
is stored twice. A long history takes a while, because Ket keeps to each tool's request limit: the run shows what it
has read so far.

```bash
curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/integrations/umami/backfill" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"project_id": "prj_01h455vb4pex5vsknk084sn02q", "env_id": "env_01h455vb4pex5vsknk084sn02q", "from": "2026-01-01T00:00:00Z"}'
```

Backfilled events do not fire event hooks.

## Is it up to date?

An integration whose last poll failed, or whose last complete poll is older than three times its interval, shows
**degraded** with the reason. Nothing is lost meanwhile: the next poll that works reads on from the last complete one.
Plausible, and Matomo while its Visits Log is off, go back at most `catch_up_days` (31); [backfill](#backfills) what
is older. A poll also waits, and says so, while the analytics database is down or writes far behind.
To be told, make an [alert rule](../admin/alerts.md) on the metric `import.lag`: the seconds since each polling
import last finished, by `kind` and `name`.

## Settings

Umami, Matomo and Plausible also have `poll_interval_s` (how often), `request_interval_ms` (the pause between
requests with the same credentials, on each Ket server), `timeout_s` and `max_body_mb` (128; the largest answer Ket
reads); the form explains the rest of their settings.

| Setting | Meaning |
|---|---|
| `overlap` | `separate` (default): if a Ket SDK also runs, both copies are kept and the primary analytics source decides what is counted. `prefer_sdk`: a live import drops an event when a Ket SDK event of the same user and name lies within 2 seconds (use it while migrating, when both run on the same pages). |
| `consent_basis` | `source_collected` (default): you attest that the source's collector obtained consent to analytics; campaign tags (`utm_*`) and click ids are dropped, as for any event without marketing consent. `source_collected_marketing`: consent to marketing too, so they are kept. `anonymize`: identities, sessions and person properties are dropped; events are kept for aggregates only. |
| `include`, `exclude`, `rename` | Only these event names, skip these, or rename them (`$identify`, `$create_alias` and `$set` always pass `include`). |
| `history`, `s3_*`, `project_id`, `personal_api_key`, `page_size` | Where history comes from (see above). |

## The primary analytics source

When an environment has an import, insights and web analytics count only Ket SDK events by default, so numbers never
double silently. Cohorts still count every source. Change it in **Settings > Ingest > Primary analytics source** (Op
`ingest.update_settings`, `primary_source`):

- `sdk` (default): Ket's own events;
- `all`: every event;
- `import:posthog`, `import:umami`, `import:matomo`, `import:plausible`: that tool's data (every integration of the
  kind);
- `int_...`: one integration's data.

Every insight and web analytics query can override it with `source`, and `$source` is an event property for
filters, breakdowns and KetQL (`properties.$source`). An environment without imports counts every event.

## Privacy and data requests

The environment's PII policy runs on imported properties as on SDK properties. No IP address is stored for
imported events; location, device and browser come from the source. Data subject erasure and export
cover imported events (they are in the same tables). Ket never deletes data in the source: erase the person there too.
