# Cohorts

A cohort is a named group of your app's users: "power users", "trial ending this week", "churned customers". Define
it once and use it everywhere: as an insight filter, in flag rules, in AI routing and budgets, in journeys and in
scripts.

```json
{
  "name": "Power users",
  "kind": "dynamic",
  "definition": {"match": "all", "rules": [
    {"scope": "behavior", "event": "report_run", "op": "gte", "value": 5, "days": 30},
    {"scope": "user", "prop": "plan", "op": "in", "value": ["pro", "team"]}
  ]}
}
```

```tryit op=cohorts.create
{"project_id": "prj_01h455vb4pex5vsknk084sn02q", "name": "Power users",
 "definition": {"match": "all", "rules": [{"scope": "behavior", "event": "report_run", "op": "gte", "value": 5, "days": 30}]}}
```

Create one under **Cohorts → New**, or with [`cohorts.create`](../reference/api/cohorts/cohorts.create.md). A cohort
belongs to the project; its members are computed per environment.

Cohorts are also the usual audience of a [broadcast](broadcasts.md).

## Dynamic and static

| Kind | Members | Refreshed |
|---|---|---|
| `dynamic` | users matching the rules now | every 15 minutes in every environment, or now with [`cohorts.materialize`](../reference/api/cohorts/cohorts.materialize.md) |
| `static` | a fixed list of ids (`app_user_id` or `distinct_id`, up to 100 000) | when you change the list |

A static cohort also comes from a CSV upload ([`cohorts.import_csv`](../reference/api/cohorts/cohorts.import_csv.md):
one id per row, at most 100 000 ids and 8 MiB; bad rows are reported by line) or from the users behind one number of
an insight: a trends point, a funnel step (or the users who dropped off before it) or a retention cell
([`cohorts.create_from_insight`](../reference/api/cohorts/cohorts.create_from_insight.md), **Save as cohort** in the
chart's menu).

## Rules

A dynamic cohort's rules are combined with `match: "all"` or `"any"`.

| Rule | Matches users who |
|---|---|
| `{"scope": "user", "prop": "plan", "op": "eq", "value": "pro"}` | have a user property value (any insight filter operator) |
| `{"scope": "behavior", "event": "purchase", "op": "gte", "value": 3, "days": 30}` | did an event at least, at most or exactly N times in the last D days (1 to 1100) |
| `{"scope": "behavior", "event": "purchase", "op": "lt", "value": 1, "days": 90}` | did not do it in the last D days |
| `{"scope": "behavior", "event": "signup", "op": "first", "days": 7}` | did it for the first time in the last D days |
| `{"scope": "activity", "op": "gte", "value": 10, "days": 30}` | were active on at least N distinct days in the last D days |
| `{"scope": "activity", "op": "first", "days": 14}` | were first seen in the last D days |
| `{"scope": "cohort", "op": "in", "value": "coh_…"}` | are in (or, with `nin`, not in) another cohort, up to 3 levels deep |

## Built-in lifecycle cohorts

Every project has seven cohorts that keep the `$lifecycle` user property up to date: `$new`, `$activated`,
`$engaged`, `$at_risk`, `$dormant`, `$resurrected` and `$churned`. Use them like any other cohort, or filter on
`$lifecycle` directly.

## Using a cohort

| Where | How |
|---|---|
| Insights | the filter `{"scope": "cohort", "op": "in", "value": "coh_…"}`; the builder's "in cohort" |
| Flag rules | `inCohort("power-users")` in a [KEX](../reference/kex.md) rule (by the cohort's `key`) |
| AI gateway | routing rules read `user.cohorts` and `inCohort()`; budgets take `scope: "cohort"` |
| Journeys | with `emit_events: true`, users entering or leaving get `$cohort_entered` / `$cohort_exited` events that start journeys |
| Scripts | `cohorts.cohort("power-users").entered` and `.left` run a hook for each user entering or leaving (cohorts with a `key`) |
| Ad platforms and CRMs | audience syncs push members out (`audiences:sync`) |
| Files | [`cohorts.export`](../reference/api/cohorts/cohorts.export.md): members with up to 20 user properties, as JSON or CSV |

A cohort's `key` is what flag rules, hooks and events name; give one to cohorts you use outside insights.

## Watching a cohort

The cohort page shows its size over time ([`cohorts.size_history`](../reference/api/cohorts/cohorts.size_history.md)),
its members per environment ([`cohorts.members`](../reference/api/cohorts/cohorts.members.md)) and when it was last
computed. [`cohorts.member_of`](../reference/api/cohorts/cohorts.member_of.md) lists the cohorts one user is in.

## Troubleshooting

| Symptom | Cause |
|---|---|
| A new cohort is empty | Members are computed in the background: check `materialized_at` and `last_error` on [`cohorts.get`](../reference/api/cohorts/cohorts.get.md), or run `cohorts.materialize`. |
| A user is missing | Dynamic cohorts lag up to 15 minutes. A static cohort lists `app_user_id`s: an anonymous user is not one until it is identified. |
| Different sizes per environment | Each environment has its own users and its own members. |
| A flag rule ignores the cohort | `inCohort()` takes the cohort's `key`, not its name or `coh_` id. Behavioral cohorts make the flag evaluated by Ket, not in server SDKs. |
