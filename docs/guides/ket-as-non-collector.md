# Ket as a non-collector

You can keep PostHog as the collector in your apps and not install a Ket SDK at all. Ket then receives PostHog's
events continuously, as a second destination, and uses them wherever their detail allows:

- users, profiles, the user store and identity merges (`$identify` with `$anon_distinct_id`);
- cohorts, flag targeting on user properties and cohorts, and `ctx.user` in scripts, including the AI router hooks
  (`ai.onRequest.initialPickModel`, `ai.conversation.newMessage`);
- trends, funnels, retention, paths, stickiness, lifecycle, web analytics, dashboards, alert rules and reports;
- event hooks: a live import fires `events.trigger:<name>` (and its `.background` variant) like an SDK event, so a
  script can react to a PostHog event.

Ket's server-side features need no browser SDK either: the AI proxy, flags evaluated server-side, scripts, crashes
through a Sentry SDK pointed at Ket, and feedback.

Umami, Matomo and Plausible imports use the same framework and arrive with their own integration kinds.

## How imported events are stored

Imported events go through the same pipeline as SDK events (limits, PII policy, governance, enrichment) into the
same tables, marked so they never blur with what Ket collected itself:

| Field | Value |
|---|---|
| `events.source` | `import:posthog` (Ket's own events have `sdk`) |
| `properties.$import_integration` | the integration's `int_...` id |
| `properties.$import_id` | PostHog's event uuid |
| `uuid` | derived from the integration and PostHog's uuid, so a redelivery, an overlapping poll or a repeated backfill is stored once |

Event names stay PostHog's (`$pageview`, `$autocapture`, `$identify`, your own). A known user's `distinct_id`
becomes the app user id, an anonymous one the anonymous id; PostHog person properties become `$set`. If you
identify users with the same id in PostHog and in your backend, imported users are the same Ket users your server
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

## Settings

| Setting | Meaning |
|---|---|
| `overlap` | `separate` (default): if a Ket SDK also runs, both copies are kept and the primary analytics source decides what is counted. `prefer_sdk`: a live import drops an event when a Ket SDK event of the same user and name lies within 2 seconds (use it while migrating, when both run on the same pages). |
| `consent_basis` | `source_collected` (default): you attest that PostHog's collector obtained consent. `anonymize`: identities, sessions and person properties are dropped; events are kept for aggregates only. |
| `include`, `exclude`, `rename` | Only these event names, skip these, or rename them (`$identify`, `$create_alias` and `$set` always pass `include`). |
| `history`, `s3_*`, `project_id`, `personal_api_key`, `page_size` | Where history comes from (see above). |

## The primary analytics source

When an environment has an import, insights and web analytics count only Ket SDK events by default, so numbers never
double silently. Cohorts still count every source. Change it in **Settings > Ingest > Primary analytics source** (Op
`ingest.update_settings`, `primary_source`):

- `sdk` (default): Ket's own events;
- `all`: every event;
- `import:posthog`: PostHog's events (any PostHog integration);
- `int_...`: one integration's events.

Every insight and web analytics query can override it with `source`, and `$source` is an event property for
filters, breakdowns and KetQL (`properties.$source`). An environment without imports counts every event.

## Privacy and data requests

The environment's PII policy runs on imported properties as on SDK properties. No IP address is stored for
imported events; location, device and browser come from PostHog's properties. Data subject erasure and export
cover imported events (they are in the same tables). Ket never deletes data in PostHog: erase the person there too.
