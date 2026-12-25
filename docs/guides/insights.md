# Insights

An insight is a saved question about your events: how many, in what order, who comes back, which path they took.
Open **Insights → New**, pick a kind, pick events, and the chart updates as you edit. Every insight is the same
JSON spec in the dashboard, the API, MCP and scripts:

```json
{
  "kind": "trends",
  "series": [{"event": "signup", "math": "unique_users"}],
  "date_range": {"from": "-30d"},
  "interval": "day",
  "breakdown": {"scope": "user", "prop": "plan"}
}
```

```tryit op=insights.query
{"env_id": "env_01h455vb4pex5vsknk084sn02q", "kind": "trends", "date_range": {"from": "-30d"}, "interval": "day",
 "series": [{"event": "view", "math": "unique_users"}]}
```

Run a spec with [`insights.query`](../reference/api/insights/insights.query.md) (MCP `insights_query`), save it with
[`insights.create`](../reference/api/insights/insights.create.md), run a saved one with
[`insights.run`](../reference/api/insights/insights.run.md).

## Kinds

| Kind | Answers | Example question |
|---|---|---|
| `trends` | a measure per time bucket | How many people signed up each day? |
| `funnel` | how many users completed steps in order | Of those who viewed pricing, how many paid within 7 days? |
| `funnel_correlation` | which events or properties go with converting | What do users who finish checkout do that others do not? |
| `retention` | who came back in the following periods | Do this month's signups still use the app 8 weeks later? |
| `stickiness` | users by how many periods they were active | How many users were active 5 days out of 7? |
| `lifecycle` | new, returning, resurrecting and dormant users | Is growth from new users or from people coming back? |
| `paths` | the routes users take through events or pages | Where do people go after the pricing page? |
| `time_heatmap` | when things happen (weekday × hour and more) | When is support busiest? See [time heatmaps](time-heatmaps.md). |
| `sql` | anything else, in KetQL or SQL | See the [query builder and SQL editor](query-builder.md). |

## Series and measures

A series is an event plus a measure (`math`). The event `$any` stands for every event.

| `math` | Counts |
|---|---|
| `total` (default) | events |
| `unique_users`, `unique_sessions` | distinct users or sessions in the bucket |
| `dau`, `wau`, `mau` | users active in the day, the 7 days or the 30 days ending at each bucket |
| `sum`, `avg`, `min`, `max`, `median`, `p75`, `p90`, `p95`, `p99` | a numeric event property (`prop`) |
| `per_user_avg`, `per_user_min`, `per_user_max`, `per_user_median`, `per_user_p90`, `per_user_p95`, `per_user_p99` | the per-user count (or the per-user sum of `prop`), then the statistic across users |
| `first_time` | users doing the event for the first time ever |

Each series takes its own `filters` and a `label`. A `formula` combines series by letter: `"A / B"` divides the first
series by the second, for conversion rates and ratios.

## Filters and breakdowns

A filter is `{scope, prop, op, value}`:

| `scope` | Filters on |
|---|---|
| `event` | an event property: `{"scope": "event", "prop": "$browser", "op": "eq", "value": "Chrome"}` |
| `user` | a user property: `{"scope": "user", "prop": "plan", "op": "in", "value": ["pro", "team"]}` |
| `session` | a session column, such as `duration` or `bounce` |
| `group` | a group property, with `group_type` |
| `cohort` | membership: `{"scope": "cohort", "op": "in", "value": "coh_…"}` |
| `kv` | a key of the user's User Store |

Operators: `eq`, `neq`, `in`, `nin`, `contains`, `not_contains`, `regex`, `gt`, `gte`, `lt`, `lte`, `between`,
`before`, `after`, `is_set`, `is_not_set`. Top-level `filters` apply to every series; series filters add to them.

`breakdown` splits each series by an event, user or group property (`limit` caps the values; the rest is
`$other`). Bots are left out unless you set `exclude_bots: false`; `exclude_test_accounts: true` also drops test
accounts.

## Sources

`source` picks whose events count: `sdk`, `all`, one analytics import (`import:umami`), or an environment another Ket
instance shares with you (`peer:<int_id>/<env_id>`, [asked live](ket-to-ket.md#query-shared-data)). Without it the
environment's primary source is used. `insights.sources` lists them, and the insight editor shows a picker when there is
more than one.

## Time

- `date_range.from` and `to` take relative values (`-30d`, `-12w`, `-6M`, `-1y`; units `m h d w M y`), dates
  (`2026-03-01`, local midnight), local datetimes or ISO instants. `to: null` means now.
- Times are in the project's time zone unless `date_range.timezone` names another IANA zone.
- `interval` is `minute`, `hour`, `day`, `week`, `month` or `year`.
- `compare: "previous_period"` adds the period before; `compare_to: "-1y"` compares with the same range a year
  earlier.

## Funnels

The steps are the `series`, in order. Funnel options:

| Option | Values |
|---|---|
| `order` | `ordered` (other events may happen in between, default), `strict` (each step is the user's next event) or `unordered` |
| `window` | the time from the first step to complete, e.g. `{"value": 7, "unit": "day"}` |
| `exclusions` | an event that breaks an attempt between two steps |
| `viz` | `steps` (users per step), `time_to_convert` (a histogram) or `trends` (conversion per bucket) |
| `breakdown_attribution` | which event a breakdown value comes from: `first_touch`, `last_touch` or `step` |

```json
{"kind": "funnel", "date_range": {"from": "-30d"},
 "series": [{"event": "pricing_viewed"}, {"event": "checkout_started"}, {"event": "checkout_completed"}],
 "funnel": {"order": "ordered", "window": {"value": 7, "unit": "day"}}}
```

`funnel_correlation` takes the same funnel and a `correlation` block: it ranks events (or event and user
properties) by how strongly they go with converting, with odds ratios and p-values.

## Retention

`retention.type` is `first_time` (a cohort per first occurrence, default) or `recurring`. `periods` sets the
number of columns (default 8); `brackets` groups later periods (`[1, 2, 4]` = period 1, periods 2-3, periods 4-7);
`cumulative` counts a return in a later period for every earlier one too. The first series is the starting event,
the second the returning event (default: the starting event again). `interval` is the period.

## Paths

Paths take no series. Per session, Ket lines up events (`event`), pages (`page`, `$pageview` by pathname) or
screens (`screen`), collapsing repeats. `start` and `end` anchor the paths, `steps` (2 to 20) sets their length,
`cleaning` rewrites node names with regexes (turn `/users/123` into `/users/:id`), and `exclude` drops nodes.

## Groups instead of users

`aggregation_group_type: "company"` counts companies instead of users in trends, funnels, retention and stickiness.
Events without that group are left out. See [groups](analytics.md#groups).

## Speed, caching and sampling

- Results are cached. `meta.cached` and `meta.computed_at` say when a result was computed; `refresh: true`
  recomputes it.
- Above a size threshold Ket may read a 10 % sample for `total` and `sum` maths and scale it up; `meta` says so.
  `auto_sampling: false` turns that off; `sampling: 0.2` asks for a fixed fraction.
- `async: true` returns a `query_id` when the query runs longer than `wait_ms`: poll
  [`insights.query_result`](../reference/api/insights/insights.query_result.md) or cancel it.
- `meta` also reports query time, rows read and the plan.

## Saving and sharing

| To | Use |
|---|---|
| Keep an insight | **Save** ([`insights.create`](../reference/api/insights/insights.create.md)); it keeps its spec, so it reruns on fresh data |
| Put it next to others | a dashboard tile ([`dashboards.add_tile`](../reference/api/insights/dashboards.add_tile.md)); see [custom views](custom-views.md) |
| Send it on a schedule | a report ([`reports.create`](../reference/api/insights/reports.create.md)) by email, Slack or webhook |
| Show it to people without an account | a public link or an embed ([`shares.create`](../reference/api/insights/shares.create.md)) |
| Download it | CSV, XLSX, SVG or JSON: see [exporting](exporting.md) |
| Mark a deploy or an incident on every chart | an [annotation](annotations.md) ([`annotations.create`](../reference/api/insights/annotations.create.md), or `ket annotate` from CI) |
| Use the users behind a number | **Save as cohort** ([`cohorts.create_from_insight`](../reference/api/cohorts/cohorts.create_from_insight.md)) |

## Asking in plain language

Type a question in the **Ask** box: "signups per week by plan, last quarter". Ket turns it into an insight spec
with one fast model call through its own AI proxy, checks the event and property names against your catalog and
runs it ([`insights.ask`](../reference/api/insights/insights.ask.md)). The result is an ordinary editable insight.
Questions that need SQL or a clarification go to the Ket agent. **Explain this chart**
([`insights.summarize`](../reference/api/insights/insights.summarize.md)) writes a short summary of a result.

## Findings and digests

Ket watches some numbers for you every hour: event volume of the top 50 events, daily active users, crashes per
issue and new issues, AI spend and AI errors per alias, script errors per deployment and experiment sample-ratio
mismatches. A value far from the same hour of the week over the last 6 weeks becomes a finding with its top
contributors (country, OS, client, app version or release) and a summary:
[`findings.list`](../reference/api/insights/findings.list.md). Findings are sent nowhere until you turn on
notifications with [`findings.settings_update`](../reference/api/insights/findings.settings_update.md).

The weekly digest (Mondays) sums up the project for every member in the dashboard, and optionally by email,
webhook, Slack, Discord or Teams ([`digests.settings_update`](../reference/api/insights/digests.settings_update.md)).

## Web analytics

**Web analytics** is a ready-made dashboard over `$pageview` and friends: visitors, pageviews, sessions, bounce
rate and session duration; top pages, entry and exit pages, referrers, channels, UTM tags, devices, browsers,
countries; web vitals (LCP, INP, CLS, FCP, TTFB) and engagement. `goals` (an event or a path glob) add conversions.
The same data comes from [`insights.web`](../reference/api/insights/insights.web.md).

## Permissions

Running insights needs `insights:read`; saving needs `insights:write`. SQL insights also need `sql:read`.
Without `pii:read`, breakdown values of PII-tagged properties show as `[pii 1]`, `[pii 2]`, … in every chart,
table and export. Public links need `dashboards:share`.

## When a chart looks wrong

| Symptom | Check |
|---|---|
| No data | The environment switcher: each environment has its own events. Then the date range and the time zone. |
| Fewer users than expected | Bots and test accounts are excluded; `unique_users` counts merged users once. |
| Numbers differ from another tool | Ket counts merged users, drops bots by default and uses the project time zone for buckets. |
| A funnel stops at step 1 | The step events' names (case matters) and the `window`. A `strict` order needs each step to be the next event. |
| An old result | `meta.cached`: run with **Refresh** (`refresh: true`). |
| "Sampled" in the meta | The query was large: turn off `auto_sampling` for exact numbers. |

More in [troubleshooting](troubleshooting.md).
