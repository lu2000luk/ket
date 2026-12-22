# Troubleshooting product features

Start with the request id. Every answer from Ket carries a `ket-request-id` header, and every error body has a
`request_id` field. Search Ket's logs for it, or open its trace under [**Requests**](request-analysis.md) when it was kept. The
[error reference](../reference/errors.md) says what each code means. For a first event or flag that never shows
up, see [getting started troubleshooting](../get-started/troubleshooting.md).

## Events

| Symptom | Cause and fix |
|---|---|
| Nothing in **Live events** | The wrong environment is selected, or the key belongs to another one. Each environment has its own data. |
| The batch answered `200`, but events are missing | Open **Ingestion warnings**. The bot policy (`drop`), the block list, missing consent or a send permission drop events without failing the batch. An event or property allowlist stores only the names it lists. |
| `401 unauthenticated` from `/i/v1` | The key is missing or revoked, or it is not a `ket_pk_` or `ket_sk_` key. |
| `403 forbidden` from a browser | The public key has allowed origins, and the page's origin is not one of them. |
| `413 payload_too_large` | The body is over 1 MiB, or over 4 MiB after decompression. Send smaller batches. |
| `400 batch_too_large` | A batch holds at most 1000 events. |
| Events land at odd times | The device clock is wrong. Send `ts` in epoch milliseconds and `sent_at` with the batch: Ket corrects the skew. |
| One person shows up as two users | They did not sign in on one device. Merge the two with [`users.merge`](../reference/api/users/users.merge.md). |
| Two people merged into one | A shared device without `reset()` on sign-out (the warning `identify_conflict`). Split them with [`users.unmerge`](../reference/api/users/users.unmerge.md). |
| A property shows `[pii]` | It is tagged as personal data and you do not hold `pii:read`. |

See [how analytics data works](analytics.md).

## Insights

| Symptom | Cause and fix |
|---|---|
| No data | The environment, the date range, the event name (case matters) or a filter that matches nothing. Remove filters one at a time. |
| Lower counts than another tool | Ket leaves bots out (`exclude_bots: false` brings them back), counts merged users once, and with imports counts only the primary source. |
| Daily buckets look shifted | Buckets follow the project's time zone. Set `date_range.timezone` to compare with a tool that uses UTC. |
| An old number | Results are cached. Refresh the insight (`refresh: true`). |
| The result says it is sampled | A large query may read a 10 % sample. Set `auto_sampling: false`. |
| `400 invalid_input` | `details.errors` lists each wrong field as `{path, message}`, for example a `math` the kind does not take. |
| A tile is missing from a dashboard | You may not read its data. SQL tiles need `sql:read` and `pii:read`. Hidden tiles keep their place for others. |

See [insights](insights.md), the [query builder](query-builder.md) and [custom views](custom-views.md).

## Flags

| Symptom | Cause and fix |
|---|---|
| The SDK returns the default | The flag is off in this environment, or the key is misspelled. A browser key reads only `client_visible` flags. Wait for `flags.ready()` before the first read. |
| `NEEDS_REMOTE` in a server SDK | The flag uses data only Ket has: geo, User Store keys, event counts, behavioral cohorts, overrides, large target lists or a hook. Use `evaluateAsync`, or take that data out of its rules. |
| A rule never matches | Run **Explain** for the user. A run-time error, such as `null < 5`, makes a rule not match. |
| A change does not apply | The environment requires approval for flag changes, and the change waits for a second member. Turning a flag off never waits. |
| A rule fails to save | Check it with [`flags.validate_expression`](../reference/api/flags/flags.validate_expression.md). The [KEX reference](../reference/kex.md) lists the limits. |

See [feature flags](feature-flags.md#troubleshooting).

## Experiments

| Symptom | Cause and fix |
|---|---|
| `no_data` for days | Exposures come from SDK reads of the flag. Check that the rule matches users and that the flag is on. |
| `untrustworthy` | Sample ratio mismatch: something drops or assigns users unevenly (a redirect, a cache, bots). Fix it, then restart the experiment. |
| The rule cannot be changed | A running experiment freezes its rule's condition and split. Stop or conclude the experiment first. |

See [experiments](experiments.md#troubleshooting).

## AI gateway

| Symptom | Cause and fix |
|---|---|
| `404 unknown_model` | The alias has no targets in this environment. `GET /ai/v1/models` with the same key lists what it may call. |
| `502 provider_auth_failed` | The provider rejected the stored key. Update it on the provider page. |
| `503 no_healthy_target` | Every target is failing or cooling down. **AI → Status** shows which and why. |
| `402 budget_exceeded` | A blocking budget is used up. [`ai_budgets.status`](../reference/api/ai/ai_budgets.status.md) shows the counters. |
| `401 unauthenticated` with a virtual key | The key needs a valid `ket-user-token` from your backend. |
| No bodies under **AI → Requests** | The log level is `metadata`. Set `full` for the environment, or send `ket-log: full` with a secret key. An end user who opted out of AI logging is always capped at `metadata`. |

See [AI gateway](ai-gateway.md#troubleshooting).

## Crashes

| Symptom | Cause and fix |
|---|---|
| Minified stack traces | Upload source maps for the crash's release, or inject debug ids with `ket sourcemaps upload --inject`. |
| No alerts | The issue is ignored, the rule's filters do not match, or a `crash.report` script called `skipAlerts()`. |
| A resolved issue reopened | A crash came from a release newer than the one the issue was resolved in. That is a regression. |

See [crash reporting](crashes.md#troubleshooting).

## Exports and reports

| Symptom | Cause and fix |
|---|---|
| `unavailable` for PNG or PDF | The server cannot draw these formats yet. Use the PNG download in the browser (theme Current, size As shown), or SVG. |
| `429 render_busy` | Every render slot of the node is busy. Retry shortly, or raise `KET_RENDER_MAX_CONCURRENCY` (default 2). |
| `422 render_failed` | The chart could not be drawn. The request id leads to the server log. |
| The file says `truncated` | An insight export stops at 100 000 rows. Use a raw data export for more. |
| Labels read `[pii 1]`, `[pii 2]` | The breakdown is on a PII-tagged property and the person exporting lacks `pii:read`. Share links always mask. |

See [exporting](exporting.md).

## OpenTelemetry

| Symptom | Cause and fix |
|---|---|
| `403` on `/otlp/v1/metrics` | Metrics need a secret key. |
| `partial_success` in the answer | Some items broke a limit and were rejected. Its `error_message` says why. |
| `429` or `503` with `Retry-After` | A rate limit, or ingest shedding load. OTLP exporters retry both. |

See [OpenTelemetry](opentelemetry.md).

## Imports

| Symptom | Cause and fix |
|---|---|
| Insights count only SDK events | With imports, insights count the environment's primary source (`sdk` by default). Set it to `all` under **Settings > Ingest**, or pass `source` per insight. |
| "not available for aggregate-only sources" | The source is Plausible, or Matomo with its Visits Log off: it gives totals, not events. Pick another source, or see [what works](ket-as-non-collector.md#aggregate-only-sources). |
| A Matomo import is `degraded`: Visits Log off | Turn on Matomo's Visits Log (**Administration > Privacy**). Until then Ket imports totals; it goes back to visits by itself. |
| An import run says "Rate limited" | It continues by itself when the tool allows it. For Plausible, choose fewer `breakdowns` or a longer `poll_interval_s`. |
| Worry about duplicates after a backfill | An imported event's `uuid` comes from the source's id, so a repeated backfill stores it once. |

See [Ket as a non-collector](ket-as-non-collector.md).

## Permissions

`403 forbidden` names the missing permission in `details.permission`. [Permissions](../reference/permissions.md)
lists which roles grant it. Data you may not read is left out (hidden tiles) or masked (`[pii]`). It never shows
up as an empty result.
