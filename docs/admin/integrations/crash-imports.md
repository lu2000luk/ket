<!-- ket: aliases=guides/integrations/crash-imports.md -->
# Sentry and GlitchTip crash import

The `sentry` and `glitchtip` kinds bring crashes from a Sentry (sentry.io or self-hosted) or GlitchTip
organization into Ket's crash pipeline. Imported events go through the same path as events sent by an SDK:
consent, PII scrubbing, dedupe, grouping, users and `$crash` events. Each source issue becomes one Ket issue
(its fingerprint is `["$import", <install id>, <source issue id>]`), with a link back to the source.

Install them per environment (the environment receives the crashes).

## Settings

| Setting | Meaning |
|---|---|
| `base_url` | `https://sentry.io`, your self-hosted Sentry or your GlitchTip URL |
| `organization` | Organization slug |
| `projects` | Project slugs or ids to import; empty means every project |
| `events_per_issue` | Newest events imported per issue (default 100, `0` = all) |
| `history_days` | How far back the first sync reads (default 7) |
| `poll` | Sync every 2 minutes (default on) |
| `write_back` | Send status changes made in Ket back to the source (default on) |
| `token` (credential) | API auth token with `event:read`, `project:read` and, for write-back, `event:write` |
| `dsn` (credential) | Optional DSN: lets Ket forward alerts and crashes to the source as events |

## History and sync

`integrations.backfill` with `from`/`to` imports a time window; `integrations.sync_now` and the 2-minute poll read
from the install's cursor (the end of the last sync). Issues are paged with the `Link` header cursor. GlitchTip's
`Link` header is sometimes malformed: Ket then pages by time instead (the next page ends at the oldest `lastSeen`
of the page). Events already imported are skipped by event id, so overlapping windows are safe. A 429 or an
exhausted `X-Sentry-Rate-Limit-Remaining` makes the run wait (at most a minute) and continue.

Imported events do not count against the crash rate limit or the new-issue storm guard.

## State both ways

The source status (`unresolved`, `resolved`, `ignored`) is applied to the Ket issue, unless someone changed the
status in Ket after the source change. A status change in Ket (by a person, a script or the API) is sent back with
`PUT .../issues/<id>/` when `write_back` is on. Changes made by the import itself are not sent back, so the
webhook echo of Ket's own write-back does nothing.

## Webhooks

**Sentry**: create an internal integration in Sentry with the webhook URL from the install's "Inbound" section
and the `issue` and `error` resources (and alert rule actions for `event_alert`). Set the install's inbound secret
to the integration's client secret with `integrations.rotate_inbound_secret` (`secret`), so Ket verifies
`Sentry-Hook-Signature` (HMAC-SHA256 of the body). `issue` webhooks update state; `error.created` and
`event_alert` webhooks import their event at once.

**GlitchTip** alerts carry no event and no signature: point a GlitchTip webhook alert at the inbound URL and each
alert starts a sync.

## Forwarding out

With a `dsn`, the install is also a notification channel: alert rules and `utils.notify` send to it as Sentry
events (an alert about a Ket crash forwards that crash's stored event, tagged `forwarded_from: ket`). Resolves send
nothing.
