# Experiments

An experiment tests whether a change moves a metric. In Ket it sits on a [feature flag](feature-flags.md): one rule
of the flag splits users between variants, the SDKs assign them as for any flag, and Ket compares the variants on
the metrics you chose.

```json
{
  "key": "checkout-v2",
  "name": "Checkout v2",
  "hypothesis": "A one-page checkout raises purchases",
  "flag": "new-checkout",
  "rule_id": "r0",
  "primary_metric": "purchase",
  "guardrail_metrics": ["checkout-latency"]
}
```

```tryit op=experiments.create
{"env_id": "env_01h455vb4pex5vsknk084sn02q", "flag": "new-checkout", "rule_id": "r0", "key": "checkout-v2",
 "name": "Checkout v2", "hypothesis": "A one-page checkout raises purchases", "primary_metric": "purchase"}
```

## The steps

1. **Define metrics** in the project ([`metrics.create`](../reference/api/experiments/metrics.create.md),
   **Flags & experiments → Metrics**).
2. **Prepare the flag**: a rule whose split serves the variants, for example 50 % `off` and 50 % `on`.
3. **Size it** with [`experiments.power`](../reference/api/experiments/experiments.power.md): how many users per
   variant you need to see the effect you care about.
4. **Create** the experiment as a draft ([`experiments.create`](../reference/api/experiments/experiments.create.md)).
5. **Start** it ([`experiments.start`](../reference/api/experiments/experiments.start.md)). The rule's condition and
   split freeze while it runs; exposures of that rule are tagged with the experiment.
6. **Read** the results as they come in. Ket analyzes hourly, daily after 14 days, or now with
   [`experiments.analyze`](../reference/api/experiments/experiments.analyze.md).
7. **Conclude** ([`experiments.conclude`](../reference/api/experiments/experiments.conclude.md)): record the decision
   and, by default, make the rule serve the winning variant to everyone it matches.

A flag has at most one running experiment.

## Metrics

| Kind | Measures per user | Example definition |
|---|---|---|
| `conversion` | did the user do the event | `{"event": "purchase", "window_hours": 168}` |
| `mean` | a count, sum or average of a property | `{"event": "purchase", "agg": "sum", "property": "amount"}` |
| `ratio` | Σ numerator / Σ denominator (delta method) | revenue per session |
| `funnel` | completed ordered steps within a window | signup → activation |
| `quantile` | a percentile of per-user values | p90 page load time |

Values count in a window after each user's first exposure. `direction` says which way is better (`decrease` for
latency, cost or churn). `winsorize_pct` caps outliers, for example at the 99th percentile.

An experiment has one **primary** metric (the decision), optional **secondary** metrics (exploratory, corrected for
multiple comparisons) and **guardrail** metrics (one-sided tests for harm). With `stop_on_guardrail` a breached
guardrail stops the experiment.

## Statistics

By default Ket runs a frequentist analysis with sequential testing and CUPED variance reduction; `analysis.engine:
"bayesian"` switches to chance-to-win and risk. Each result
([`experiments.results`](../reference/api/experiments/experiments.results.md)) holds:

- **Sample ratio mismatch (SRM).** If the observed split differs from the configured one beyond chance, the
  assignment is broken and the result is marked untrustworthy.
- **Per metric and variant**: means, the effect (relative lift by default), the confidence interval and p-value.
- **Sequential results**: an always-valid confidence sequence, so you may look every day without inflating false
  positives. Significance uses it, adjusted across variants (Holm for the primary metric, Benjamini-Hochberg for
  secondaries).
- **CUPED-adjusted means**, which narrow the intervals using each user's behavior before the experiment.
- **Bayesian** chance to win and expected loss, and guardrail harm tests.

[`experiments.readout`](../reference/api/experiments/experiments.readout.md) turns the latest analysis into a
verdict with a plain-text summary built from the same numbers:

| Verdict | Means |
|---|---|
| `no_data` | not enough exposures yet |
| `untrustworthy` | sample ratio mismatch: fix the assignment before reading anything |
| `guardrail_breached` | a guardrail got worse: keep control |
| `ship` | the primary metric has a significant winner |
| `keep_control` | every treatment loses |
| `inconclusive` | no significant difference yet |

Sequential analyses need about 20 to 30 % more users than a fixed-horizon test for the same power.

## Layers and holdouts

- A **layer** ([`layers.create`](../reference/api/experiments/layers.create.md), `kind: "layer"`) makes experiments
  mutually exclusive: each claims a disjoint range of the layer's buckets, so a user is in at most one of them.
- A **holdout** (`kind: "holdout"`) keeps a share of the environment's users out of every experiment, as a
  long-term control. Experiments can opt out with `holdout_opt_out`.

## Sizing an experiment

```tryit op=experiments.power
{"env_id": "env_01h455vb4pex5vsknk084sn02q", "metric": "purchase", "mde": 0.05, "power": 0.8, "alpha": 0.05}
```

Give a metric (Ket reads its baseline mean and spread from the last 30 days) or a `mean` and `sd`. With `mde` (the
smallest relative effect you care about, 0.05 = 5 %) you get the users needed per variant; with `n_per_arm` you get
the effect you can detect.

## Behavior policies

A rule can also hand its decision to a **behavior policy**: a model that picks a variant per user from their
behavior and keeps learning, with guardrails and a fallback variant. See the
[policy Ops](../reference/api/experiments/README.md) (`policies.*`, `behavior_spaces.*`).

## Troubleshooting

| Symptom | Check |
|---|---|
| `no_data` for days | The flag reads happen through an SDK (exposures), the rule matches users, and the flag is on. |
| `untrustworthy` | Something assigns or drops users unevenly: a redirect that loses one variant's exposures, a cache serving one variant, bots. Fix it, then [`experiments.restart`](../reference/api/experiments/experiments.restart.md). |
| Cannot change the rule | A running experiment freezes its rule's condition and split. Stop or conclude it first. |
| Conclude waits | The environment requires approval for `flags:write`: shipping the variant waits for a second member. |
