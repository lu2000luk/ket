# Cloudflare Workers

Cloudflare can export the traces and logs of your Workers over OTLP. Ket takes them on its normal OTLP receiver, so
they show up in Traces and Logs next to your own services, with the Worker as the service.

Two parts, usable on their own:

- **Destinations**: Ket gives you a URL and a key per signal, you enter them at Cloudflare. No Cloudflare token.
- **A connection**: a Cloudflare API token stored in Ket, which checks what the token can reach and watches its
  health.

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

Ket never tests a write by writing, so an Edit permission shows as unknown (`null`) when its read works. User tokens
and account-owned tokens both work; pass `account_id` for an account-owned token that cannot list its account. The
Global API Key is refused, because it cannot be limited.

The whole check takes at most 30 seconds (`KET_CLOUDFLARE_TOKEN_CHECK_TIMEOUT_MS`). Reads that got no answer show as
`null` and are listed in `not_checked` with the reason: run it again when Cloudflare is slow. One connection uses up to
20 accounts (`KET_CLOUDFLARE_MAX_ACCOUNTS`).

Ket checks the token every 5 minutes. Three failures in a row mark the connection failing, and it shows as degraded
in the 7 days before the token expires (`KET_CLOUDFLARE_TOKEN_WARN_DAYS`). To replace the token, call `cloudflare.connect` with the connection's `id`: the
new token must reach the same accounts.

## Troubleshooting

| Symptom | Cause |
|---|---|
| `verified_at` stays empty | Cloudflare does not reach Ket. Check that `KET_PUBLIC_URL` is an https address reachable from the internet with a public certificate. |
| 401 at Cloudflare | The key was rotated and its grace is over, or the destination was deleted in Ket. Issue a key with `cloudflare_destinations.rotate_key`. |
| 403, "takes traces only" | The endpoint belongs to the other signal. Each destination has its own URL. |
| Verified, but no data | The Worker does not name the destination in its Wrangler config, or was not deployed since. |
| The service is `cloudflare-worker` | No item of the invocation in that request named its script, a known gap in Cloudflare's export. The spans keep their other attributes. |
| 429 | The destination is over its limit; see [Sampling and limits](#sampling-and-limits). |

`last_error` on the destination holds the last refusal.
