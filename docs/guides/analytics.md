# How analytics data works

Ket's analytics is built from events. An event is one thing a user did, with a name, a time, the user's ids and
properties:

```json
{
  "event": "checkout_completed",
  "ts": 1765540800000,
  "app_user_id": "u_42",
  "anonymous_id": "3f6c1d2e-7a41-4c1b-9d0e-5b7f8e2a6c90",
  "properties": {"plan": "pro", "amount": 49.0, "currency": "EUR"},
  "set": {"plan": "pro"}
}
```

Everything else is derived from events: users and their properties, sessions, groups, insights, cohorts, flag
exposures and experiment results. This page explains those pieces. [Insights](insights.md) shows how to query them.

## Where events come from

| Source | Sends to | Trust |
|---|---|---|
| Browser and mobile SDKs, with a public key `ket_pk_` | `/i/v1` | the user's claims: ids can be anything the device sends |
| Server SDKs and plain HTTP, with a secret key `ket_sk_` | `/i/v1` | trusted: identity counts as verified |
| [`events.capture`](../reference/api/events/events.capture.md) and scripts | the app API | trusted; `historical: true` backfills old data |
| PostHog and Segment clients | `/i/v1/compat/posthog/…`, `/i/v1/compat/segment/…` | as their key |
| Imports and live PostHog destinations | [Ket as a non-collector](ket-as-non-collector.md) | tagged with their source |

Ket answers a batch only after it is written to the node's write-ahead log on disk, so an acknowledged event
survives a crash. A batch sent again with the same `batch_id` within 5 minutes is answered as a duplicate and not
stored twice. Events reach the analytics backend (ClickHouse, DuckDB or Doris) within seconds; **Live events**
shows them as they arrive.

## Events

- **Names** are free text up to 200 bytes. Names starting with `$` belong to Ket: `$pageview`, `$pageleave`,
  `$screen`, `$identify`, `$create_alias`, `$groupidentify`, `$set`, `$autocapture`, `$rageclick`, `$web_vitals`,
  `$app_opened`, `$crash`, `$feedback`, `$ai_interaction`, `$survey_response`, `$consent` and others.
- **Properties** are a JSON object: up to 512 keys, nested up to 8 levels, string values up to 64 KiB, the whole
  event up to 256 KiB. Ket keeps the event and records a warning when a limit is hit: extra keys are dropped,
  long strings cut, deeper levels turned into a string. An event over 256 KiB is rejected.
- **Time** is the device's clock in epoch milliseconds. Ket corrects device clock skew from the batch's `sent_at`.
  An event more than an hour in the future is stored at the time Ket received it. Events older than the
  environment's retention are dropped.
- **Batches** hold up to 1 000 events.

Enrichment adds what the device does not send: country, region and city from the IP (the IP itself is not stored
unless the environment says so), browser, OS and device from the user agent, URL parts, UTM tags and click ids from
`$current_url`, the referring domain, and a bot score.

## Users and identity

Every event belongs to a user. A user is known by up to two ids you send:

- `anonymous_id`: a random id the SDK makes for a visitor or a device.
- `app_user_id`: your own id for a signed-in user.

Ket turns these into a stable `usr_` id without a lookup, so the same person gets the same id on every node.
When a visitor signs in, `identify` links the two:

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com" });
ket.track("pricing_viewed");         // an anonymous visitor
ket.identify("u_42", { plan: "pro" }); // signs in: earlier anonymous events now belong to u_42
ket.reset();                         // signs out: a new anonymous id, so the next person is not merged
```

| Situation | What Ket does |
|---|---|
| `identify` on a device whose anonymous id is new | merges the anonymous user into the identified one |
| `identify` on a device whose anonymous id already belongs to another identified user | no merge; the warning `identify_conflict` asks for `reset()` on sign-out |
| `alias(new, previous)` from a public key | allowed when `previous` is an anonymous id |
| Merging two identified users | only with a secret key, or [`users.merge`](../reference/api/users/users.merge.md) |
| A wrong merge | [`users.unmerge`](../reference/api/users/users.unmerge.md) splits the id off again |

Merges show up in queries within about 90 seconds. Unique-user counts, funnels and retention always count the
merged user once.

**Verified users.** With a public key, `app_user_id` is only a claim: anyone can send any id. Features that must
trust it (hooks reading `ctx.user.verified`, data requests, per-user computed values) need a user token minted by
your backend. Secret-key events count as verified.

## User properties

User properties live on the user, not on one event. Set them from any event:

| Field | Effect |
|---|---|
| `set` | sets the keys, newest value wins |
| `set_once` | sets only keys that have no value yet (first touch: `$initial_referrer`, `$initial_utm_source`, …) |
| `unset` | removes the keys |

`ket.identify(id, set, setOnce)`, `ket.setUserProperties(set, setOnce, unset)` and
[`users.set_properties`](../reference/api/users/users.set_properties.md) all write these fields. The user page
(**Users**) shows the current properties, devices, merged ids and the timeline.

## Sessions

The SDK owns the session id (`ses_…`). A new session starts after 30 minutes without an event (configurable from
5 to 240 minutes with `sessionIdleMinutes`), after 24 hours, or on `reset()`. All tabs of a site share one
session. Server SDKs send a session only when you pass one. To join backend events to the browser session, send
`ket.sessionHeaders()` (the `x-ket-session` header) with your API calls and pass its value as `sessionId` when your
server captures.

Session duration, entry and exit URL and bounce (one pageview, under 10 seconds) are computed at query time.

## Groups

A group is something users belong to: a company, a team, a workspace. Send it with `group(type, key, props)` or
the `groups` field of an event. Insights can then count groups instead of users (`aggregation_group_type`). A
project has at most 5 group types. Events from public keys only use types that exist, so define new types with
[`groups.update_type`](../reference/api/users/groups.update_type.md) first.

## Event and property definitions

Ket lists every event name and property key it has seen under **Event definitions** and **Properties**. Give
them descriptions, tags and icons so people (and the agent) know what they mean. Definitions also control data:

| Setting | Effect |
|---|---|
| `verified` on an event | with the environment's `strict_schema`, names that are not verified are stored marked `$unverified` |
| `hidden` | leaves pickers and lists; data stays |
| `pii: hash` on a property | the value is replaced by an HMAC-SHA256 digest before it is stored |
| `pii: drop` on a property | the value is removed before it is stored |

Ops: [`events.update_definition`](../reference/api/events/events.update_definition.md) and
[`events.update_property`](../reference/api/events/events.update_property.md). Changes apply to new events; stored
events are not rewritten.

## Environment settings

Each environment (`dev`, `prod`, …) has its own events and its own ingest settings
([`ingest.update_settings`](../reference/api/events/ingest.update_settings.md)):

| Setting | Values |
|---|---|
| `store_ip` | `none` (default), `truncated` (/24, /48) or `full` |
| `bot_policy` | `tag` (default: stored, left out of insights unless you include bots) or `drop` |
| `blocked_events` | names dropped at ingest |
| `event_allowlist`, `property_allowlist` | when set, only these names or keys are stored (built-in `$` names always are) |
| `pii_props` | per-environment `hash` or `drop` per property key |
| `strict_schema` | mark unverified event names `$unverified` |
| `key_settings` | per public key: allowed browser origins and an events-per-second rate |
| `primary_source` | what insights count by default while imports run: `sdk`, `all`, or one import |

Send permissions ([`event_permissions.set`](../reference/api/events/event_permissions.set.md)) go further: per event
name or glob, which senders may send it (client, server, scripts, dashboard, imports), a property schema and a rate
limit. A refused event is never stored.

## Ingestion warnings

A problem with one event never fails the batch. Ket stores what it can and counts a warning per code and event
name: **Ingestion warnings**, or [`ingest.list_warnings`](../reference/api/events/ingest.list_warnings.md).

| Code | Meaning |
|---|---|
| `future_timestamp`, `too_old`, `old_timestamp` | the event time was fixed, dropped or is old |
| `name_too_long`, `key_too_long`, `distinct_id_too_long` | a name, key or id over 200 bytes |
| `string_truncated`, `properties_truncated`, `depth_exceeded` | a value, the key count or the nesting was over its limit |
| `event_too_large` | the event was over 256 KiB and rejected |
| `missing_distinct_id` | neither `app_user_id` nor `anonymous_id` |
| `identify_conflict` | an identify on a device already linked to another user |
| `bot_dropped`, `blocked_event`, `consent_dropped` | dropped by the bot policy, the block list or missing consent |
| `event_forbidden`, `event_schema_violation`, `event_rate_limited` | refused by a send permission |
| `group_type_unknown`, `group_type_limit` | a group type that does not exist, or a sixth one |
| `pii_hashed` | a PII-tagged value was hashed |

## Where to look

| Question | Page |
|---|---|
| Did my event arrive? | **Live events**, then **Ingestion warnings** |
| What did this user do? | **Users** → the user → timeline |
| How many, how often, in what order? | [Insights](insights.md) |
| Who are these users? | [Cohorts](cohorts.md) |
| Anything the builders cannot say | the [query builder and SQL editor](query-builder.md) |
