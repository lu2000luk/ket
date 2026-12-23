# Cloudflare Workers

Cloudflare can export the traces and logs of your Workers over OTLP. Ket takes them on its normal OTLP receiver, so
they show up in Traces and Logs next to your own services, with the Worker as the service.

Two parts, usable on their own:

- **Destinations**: Ket gives you a URL and a key per signal, you enter them at Cloudflare. No Cloudflare token.
- **A connection**: a Cloudflare API token stored in Ket, which checks what the token can reach, watches its health
  and reads the [metrics of your Workers](#worker-metrics).

Requirements: Ket reachable from the internet over https (`KET_PUBLIC_URL`), and a Cloudflare plan with Workers
Observability export. Cloudflare prices exported events; see its
[observability pricing](https://developers.cloudflare.com/observability/pricing/).

## Send traces and logs

Create the destinations of an environment. Each signal gets its own, with its own key, and the answer shows each key
once. `KET_PAT` is a [personal token](../admin/access.md):

```sh
curl -X POST "https://ket.example.com/api/v1/environments/$ENV_ID/cloudflare/destinations" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"signals": ["traces", "logs"]}'
```

Then, at Cloudflare, open
[Observability > Destinations](https://dash.cloudflare.com/?to=/:account/observability/destinations), choose **Add
destination** and enter one per signal:

| Field | Traces | Logs |
|---|---|---|
| Destination name | `ket-prod-traces` | `ket-prod-logs` |
| Destination type | Traces | Logs |
| OTLP endpoint | `https://ket.example.com/otlp/v1/traces` | `https://ket.example.com/otlp/v1/logs` |
| Custom header | `Authorization`: `Bearer ket_sk_...` | `Authorization`: `Bearer ket_sk_...` |

Cloudflare sends an empty test request when you save. Ket answers it and sets the destination's `verified_at`, so you
know Cloudflare reaches Ket before any Worker runs.

Last, name the destinations in each Worker's Wrangler config and deploy it:

```toml
[observability]
enabled = true

[observability.traces]
enabled = true
destinations = ["ket-prod-traces"]
head_sampling_rate = 1
persist = false

[observability.logs]
enabled = true
destinations = ["ket-prod-logs"]
head_sampling_rate = 1
persist = false
invocation_logs = true
```

`persist = true` keeps the data at Cloudflare too. `cloudflare_destinations.guide` returns these values and the
snippet as TOML and JSONC with your names filled in; it never contains a key.

## What Ket does with the data

Attributes stay as Cloudflare sends them. Ket adds or sets:

| Field | Value |
|---|---|
| Service | `service_map[<script>]` of the destination, else `service.name`, else `cloudflare.script_name`, else `faas.name`, else the script another span of the same invocation names, else `cloudflare-worker` |
| Source | `cloudflare` |
| Ray id | `cloudflare.ray_id` is copied to every span and log of the same invocation in the request |
| Status | `ERROR` when the outcome is `exception`, `exceededCpu` or `exceededMemory` and Cloudflare left the status unset |
| Resource | `ket.cf.destination`, and `cloud.account.id` when the connection uses one account |

Set `user.id` on a span and it links to that user, as with any other
[OpenTelemetry data](opentelemetry.md#linking-to-users-sessions-crashes-and-ai-calls).

Cloudflare may send the same request twice. Ket remembers each stored request for 15 minutes
(`KET_CLOUDFLARE_DEDUPE_S`) and drops the repeat, per node, or across nodes with Valkey.

## Sampling and limits

- Cloudflare samples first, with `head_sampling_rate` per Worker and signal.
- `sample_ratio` on a destination samples again in Ket, by trace id, so a trace stays whole. `ERROR` spans and logs at
  `ERROR` or above are always kept.
- A destination takes 200,000 items per minute (`KET_CLOUDFLARE_ITEMS_PER_MIN`, or `items_per_min` on the
  destination). Above that Ket answers 429 with `Retry-After`. Items Ket could not store (503) do not count.
- The [OTLP limits](opentelemetry.md) and the environment's OpenTelemetry settings apply as well.

```sh
curl -X PATCH "https://ket.example.com/api/v1/environments/$ENV_ID/cloudflare/destinations/$DESTINATION_ID" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"sample_ratio": 0.2, "service_map": {"shop-api": "checkout"}}'
```

## Keys

A destination's key works only for its own signal's OTLP path. Every other endpoint refuses it: event ingest, the app
API, MCP and the other signal. A leaked key can write that one signal into that one environment and nothing else.

- **Rotate**: `cloudflare_destinations.rotate_key` returns a new key. The old one works 24 more hours by default
  (`grace_s`), so enter the new header at Cloudflare in that time.
- **Revoke**: `cloudflare_destinations.delete` stops the key at once, a key still in its grace period too. Delete the
  destination at Cloudflare as well, or it keeps getting 401.

## Connect an account

`cloudflare.connect` stores an API token as an [integration](../admin/integrations/README.md) of kind `cloudflare`.
`cloudflare.token_check` runs the same check without storing anything:

```sh
curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/cloudflare/token-check" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d "{\"token\": \"$CLOUDFLARE_API_TOKEN\"}"
```

It lists the accounts and zones the token reaches and tries one read per feature. `missing` names each permission to
add:

| Feature | Permission at Cloudflare |
|---|---|
| Destinations | Account · Workers Observability · Read or Edit |
| Workers | Account · Workers Scripts · Read or Edit |
| Logpush jobs | Account · Logs · Read or Edit |
| Zone Logpush jobs | Zone · Logs · Read or Edit |
| Worker metrics | Account · Account Analytics · Read |
| Zone traffic | Zone · Analytics · Read, and Zone · Zone · Read for its name |

Ket never tests a write by writing, so an Edit permission shows as unknown (`null`) when its read works. User tokens
and account-owned tokens both work; pass `account_id` for an account-owned token that cannot list its account. The
Global API Key is refused, because it cannot be limited.

The whole check takes at most 30 seconds (`KET_CLOUDFLARE_TOKEN_CHECK_TIMEOUT_MS`). Reads that got no answer show as
`null` and are listed in `not_checked` with the reason: run it again when Cloudflare is slow. One connection uses up to
20 accounts (`KET_CLOUDFLARE_MAX_ACCOUNTS`).

Ket checks the token every 5 minutes. Three failures in a row mark the connection failing, and it shows as degraded
in the 7 days before the token expires (`KET_CLOUDFLARE_TOKEN_WARN_DAYS`). To replace the token, call `cloudflare.connect` with the connection's `id`: the
new token must reach the same accounts.

## Worker metrics

Ket reads requests by status, errors, subrequests, CPU time and wall time of the Workers you track from Cloudflare's
analytics. Every tracked Worker is a monitor on the Nodes page (`cf.<script>`), next to your machines, with its
metrics in charts, boards, alerts and Grafana. This needs the connection above; the Worker itself needs no change.

```sh
curl -X POST "https://ket.example.com/api/v1/orgs/$ORG_ID/integrations/cloudflare/cloudflare/workers" \
  -H "Authorization: Bearer $KET_PAT" -H "Content-Type: application/json" \
  -d '{"script": "shop-api"}'
```

`cloudflare_workers.track` takes:

| Input | Default | |
|---|---|---|
| `account_id` | the connection's only account | needed when it uses several |
| `env_id` | the connection's `env_id` | the environment that gets the metrics |
| `error_ratio` | 0.05 | above this share of failed requests in 15 minutes the monitor is degraded |
| `backfill_days` | 7 | history to read, up to 31 days; 0 reads none |

Track it again to change `env_id` or `error_ratio`. `cloudflare_workers.untrack` stops reading and keeps what is
stored.

- **How fresh**: Ket reads every 5 minutes and leaves out the last 2, which Cloudflare still fills. Each read goes
  back 10 minutes further and replaces the minutes Cloudflare corrected.
- **History**: `cloudflare_metrics.backfill` reads up to 31 days again, a day at a time, into the hourly and daily
  charts. After Ket was down it reads the last 24 hours by itself (`KET_CLOUDFLARE_METRICS_CATCHUP_H`).
- **Progress**: `cloudflare_metrics.streams` shows each Worker with its state and the time up to which its metrics are
  stored, the reads with their last error, and a backfill in progress.

[Platform monitors](../hosting/krm/platform-monitors.md#cloudflare-workers) lists the metrics, their labels and the
monitor states. [Alerts](../admin/alerts.md#cloudflare-metrics) has the rules that ship with it: Worker errors over 2 %
and more than 10 exceptions a minute, both off until you enable them.

### Zones

End-user requests of a zone per status class are off by default. List the zone ids in `traffic_zones` of the
connection (`integrations.update`); each zone costs one query per read. When a Logpush job sends the zone's firewall
events to Ket, they become the metric `cloudflare.security.events`.

### Cloudflare's query limit

Cloudflare allows 300 analytics queries per 5 minutes and user. Ket uses at most 30 % of it: one account with up to 100
Workers takes 2 queries per read, a zone takes 1. When that is not enough, zones are read less often first, then
Workers. Two settings of the connection change this: `budget_share` (0.05 to 0.9) and `metrics_every_s` (300 to 3600).
One connection tracks up to 200 Workers (`KET_CLOUDFLARE_MAX_WORKERS`) and 50 zones
(`KET_CLOUDFLARE_MAX_TRAFFIC_ZONES`). Ket lists the account's Workers every 15 minutes
(`KET_CLOUDFLARE_SCRIPTS_EVERY_S`) to see which ones were removed.

## Troubleshooting

| Symptom | Cause |
|---|---|
| `verified_at` stays empty | Cloudflare does not reach Ket. Check that `KET_PUBLIC_URL` is an https address reachable from the internet with a public certificate. |
| 401 at Cloudflare | The key was rotated and its grace is over, or the destination was deleted in Ket. Issue a key with `cloudflare_destinations.rotate_key`. |
| 403, "takes traces only" | The endpoint belongs to the other signal. Each destination has its own URL. |
| Verified, but no data | The Worker does not name the destination in its Wrangler config, or was not deployed since. |
| The service is `cloudflare-worker` | No item of the invocation in that request named its script, a known gap in Cloudflare's export. The spans keep their other attributes. |
| 429 | The destination is over its limit; see [Sampling and limits](#sampling-and-limits). |
| A tracked Worker has no monitor | Ket has not seen it yet: it had no requests and the token cannot list Workers (Workers Scripts · Read). `cloudflare_metrics.streams` shows the error of the last read. |
| Metrics stop, `paused_until` is set | Cloudflare's query limit was reached, by Ket or by another tool with a token of the same user. Ket goes on after 5 minutes; a smaller `budget_share` leaves more for others. |
| `throttled` is true | The reads need more than their share of the limit. Raise `budget_share`, or list fewer zones. |

`last_error` on the destination holds the last refusal.
