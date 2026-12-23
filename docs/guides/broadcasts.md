# Broadcasts

A broadcast sends one message to many users: a newsletter, a launch, a reminder. You choose an audience, write one or more
variants, pick a time, and read what it did. It can test variants on a few people and send the best one to the rest.

You need a messaging connection for the channel (**Channels**, or [`channels.connect`](../reference/api/messaging/channels.connect.md)) and a template.
Broadcasts live under `/messaging/broadcasts`.

## Send one

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/broadcasts" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"key": "december-newsletter", "name": "December newsletter",
       "cohort": "newsletter-readers", "template": "newsletter", "topic": "product_updates"}'

curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/broadcasts/december-newsletter/schedule" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"at": "2027-01-10T09:00:00Z", "dry_run": true}'
```

Creating a broadcast sends nothing. The dry run checks the draft and says how many people it reaches; without `dry_run` the
second call publishes and schedules. Scheduling needs `messaging:send`, and agents always ask before it.

Consent, topics, unsubscribes, suppressions, frequency caps and quiet hours apply to every message, as for any other send.

## Audience

Combine up to 20 parts in **Include** and **Exclude**, for at most 10 million people:

| Part | Example |
|---|---|
| [cohort](cohorts.md) | `{"cohort": "newsletter-readers"}` |
| [audience list](#audience-lists) | `{"list": "aul_…"}` |
| filter on user properties | `{"filter": [{"prop": "plan", "op": "eq", "value": "pro"}]}` |

`match` is `any` or `all` of the include parts. `where` is a [KEX](../reference/kex.md) condition checked for each person at
the moment of sending. `limit` takes a random sample; the same `sample_seed` picks the same people again.

**Reachable** estimates, from a sample, how many have an address and may be written to, and names the main reasons for the
rest. [`broadcasts.estimate`](../reference/api/messaging/broadcasts.estimate.md) returns the same numbers.

### Audience lists

A list holds people from outside Ket, such as webinar attendees. Upload a CSV or XLSX (up to 200 MB and 2 000 000 rows), or
give the URL of a CSV or of a Google Sheet published to the web, which Ket fetches again every hour or less often.

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/audience-lists" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"name": "Webinar attendees", "id_column": "Email", "id_kind": "email", "columns": ["First name"]}'

curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/audience-lists/$LIST_ID/upload" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"content": "Email,First name\nada@example.com,Ada\n"}'
```

- `id_kind` says what the column holds: `email`, `phone`, `app_user_id`, `anonymous_id` or `user_id`.
- `columns` are kept per person and are available in templates as `list.<column>`.
- A new upload replaces the list when it has finished; until then the old rows are used.
- Rows that match nobody are skipped, and you can download them. `unmatched_policy: create_profiles` creates a user for each
  instead. It needs `consent_basis: attested`: you state that these people agreed to marketing, and that is recorded on their
  profile.

## Channels and variants

A broadcast goes out by email, webhook, Slack, Discord or in-app message. With several channels, `first_reachable` uses the
first one that works for a person, in your order, and `all` uses every one.

Up to 8 variants each have their own content per channel and a weight. Weights add up to 100 000, so `50000` is half. Which
person gets which variant is fixed for a run.

## A/B tests

| Mode | What happens |
|---|---|
| Off | everyone gets the one variant |
| Split | everyone gets a variant, by weight; you compare afterwards |
| Test, then winner | a test group gets the variants, then the rest gets the best one |

For **Test, then winner**:

| Setting | Default | |
|---|---|---|
| Test group (`test_fraction`) | 20 % | share of the audience in the test |
| Winning metric (`metric`) | click rate | click rate, open rate, goal rate or revenue per recipient |
| Decide after (`decide_after_ms`) | 4 hours | counted from the last test message; at least 1 hour |
| Minimum per variant (`min_per_variant`) | 500 delivered | below it the decision waits, up to three times as long |
| Confidence (`threshold`) | 0.95 | the probability to be best a winner needs |
| Guardrails (`guardrails`) | unsubscribes, complaints | a variant clearly worse here than the first variant cannot win |
| Without a clear winner (`fallback`) | the best observed | or the first variant, or wait for you |

You can pick the winner yourself at any time before the rest is sent
([`broadcasts.select_winner`](../reference/api/messaging/broadcasts.select_winner.md)). A recurring broadcast can reuse the
last winner instead of testing each time.

Prefer the click rate to the open rate. Mail programs that load images on their own make opens unreliable
([below](#opens-by-machines)).

### Holdout

A holdout gets nothing. Comparing it with the people who got the message shows what the broadcast caused, not just what
happened after it. Set `holdout.fraction` (5 % is `5000`) and a goal.

## When it is sent

| Send time | Each person gets it |
|---|---|
| Same time for everyone | at the scheduled time |
| Recipient's local time | when their clock shows that time. Their time zone comes from the `$timezone` property, else their last device, else the project |
| Best time per recipient | at the hour they usually engage, within a window of 1 hour to 7 days (24 hours by default) |

The best time comes from a person's last 90 days in the environment: opens and clicks count three times as much as a
session, and recent weeks more than old ones. Someone with fewer than 3 signals gets the audience's best hour, or the scheduled
time (`fallback: at`). `messaging_settings.update` changes which events count.

`throttle_per_min` limits the speed. `recurrence` repeats a broadcast at the same UTC time, for example
`rrule:FREQ=WEEKLY;BYDAY=TU`; every run looks up its audience again.

## A complete example

Two subject lines, a 10 % holdout, and a goal of a purchase within a week:

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/broadcasts" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" -d @- <<'JSON'
{
  "key": "spring-launch",
  "name": "Spring launch",
  "broadcast": {
    "audience": {"include": [{"cohort": "active-users"}], "exclude": [{"cohort": "churned"}]},
    "channels": [{"channel": "email", "topic": "product_updates"}],
    "variants": [
      {"key": "a", "weight": 50000, "content": {"email": {"template": "spring-a"}}},
      {"key": "b", "weight": 50000, "content": {"email": {"template": "spring-b"}}}
    ],
    "ab": {"mode": "test_then_winner", "test_fraction": 20000, "metric": "click_rate"},
    "holdout": {"fraction": 10000},
    "schedule": {"time": "recipient_local"},
    "goal": {"event": "purchase", "within_ms": 604800000, "revenue": "revenue_table"}
  }
}
JSON
```

## Results

The run page and [`broadcasts.stats`](../reference/api/messaging/broadcasts.stats.md) show, per variant or channel:

| Number | Means |
|---|---|
| Delivered | the provider accepted it and it did not bounce |
| Open rate, click rate | people who opened or clicked at least once ÷ delivered |
| Goal rate, revenue per recipient | people who reached the goal in its window, and their revenue less refunds ÷ recipients |
| Probability to be best | per variant, on the winning metric |
| Lift | how much higher the goal rate is than the holdout's, with a 95 % range |
| Incremental conversions and revenue | what the lift is worth in total |

Below are clicks per link, reasons for messages not sent, unsubscribes by topic, and the course over time: hourly for three
days, then daily. A range that includes 0 means the effect may be chance. Runs are kept 400 days.
**Export** writes CSV or XLSX.

### Opens by machines

Apple Mail and some image proxies open messages themselves. Ket counts those opens separately and leaves them out of the open
rate; a switch adds them back.

### React to a run

Webhooks: `broadcast.run_planned`, `broadcast.run_started`, `broadcast.winner_selected`, `broadcast.run_completed` and
`broadcast.run_failed` ([payloads](../reference/webhook-events.md)).

## When something is off

| You see | Do |
|---|---|
| far fewer sent than in the audience | open the reasons on the run: no address, no consent, unsubscribed, suppressed or over the frequency cap |
| the run waits for a winner | no variant was clear enough and the fallback is manual: pick one on the run page |
| people get it hours later | quiet hours or the best time per recipient moved it |
| "weights must add up to 100000" | the variants' weights are parts of 100 000 |
| a wrong message is going out | **Pause** stops further messages at once; **Cancel** ends the run. What was sent stays sent |

## Related

- [Cohorts](cohorts.md), [React emails](ui-kit/react-emails.md), [Consent](../admin/consent.md)
- [Attribution models](attribution-models.md): credit a broadcast's links for conversions
