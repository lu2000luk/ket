# Attribution models

Someone finds you through a search, comes back from an email, and buys after clicking an ad. Which of the three gets the
sale? An attribution model is the rule that decides. Ket has six, and can show them side by side.

A **touch** is a web session of the person who converted. Its channel, source and campaign come from the UTM parameters,
click id and referrer it started with ([growth](growth.md#attribution)). A **conversion** is a goal event.

## The six models

A person buys for 100 on day 10. Their touches: **Organic Search** on day 0, **Email** on day 4, **Paid Search** on day 7.

| Model | Rule | Organic Search | Email | Paid Search |
|---|---|---|---|---|
| First touch (`first_touch`) | the earliest touch gets everything | 100 | | |
| Last touch (`last_touch`) | the latest touch gets everything | | | 100 |
| Last non-direct (`last_non_direct`) | the latest touch that is not Direct | | | 100 |
| Linear (`linear`) | equal parts | 33.33 | 33.33 | 33.33 |
| Time decay (`time_decay`) | half the weight for every 7 days before the conversion | 22.29 | 33.12 | 44.58 |
| Position based (`position_based`) | 40 % to the first, 40 % to the last, 20 % shared between | 40 | 20 | 40 |

**Direct** is a session with no referrer and no tags, for example a typed address. If this person had also come back Direct on
day 9, last touch would credit Direct with 100, and last non-direct would still credit Paid Search.

The arithmetic for time decay: the touches are 10, 6 and 3 days old, so their weights are 2^(−10/7) = 0.371,
2^(−6/7) = 0.552 and 2^(−3/7) = 0.743. Each is divided by their sum, 1.667. `half_life_days` changes the 7.

With two touches, position based gives each half. With one touch every model gives it everything.

Credits always add up to the number of conversions, so a row can show 6.5 conversions.

### Which one to use

| Question | Model |
|---|---|
| What brings new people in? | First touch |
| What closes the sale? | Last non-direct. The default for ROAS, and close to what ad platforms report |
| What helps along the way? | Linear or position based |
| Which touches matter in a long decision? | Time decay |

No model knows what caused a sale. If a channel's credit hardly changes between models, trust it; if it swings, look at the
paths, or measure the effect with an [experiment](experiments.md) or a [broadcast holdout](broadcasts.md#holdout).

## Lookback window

Only touches in the window before a conversion count: 30 days unless you choose otherwise. `attribution.report` takes 1 to 90
days; the explorer takes 7, 14, 30, 60, 90 or 180. Pick about as long as your customers take to decide. The explorer's
paths show the median time.

Ket reads the newest 500 touches and 500 conversions of a person. `truncated` in the answer counts the rest.

## Explorer

`/attribution/explorer` has two views.

**Models** puts all six next to each other per channel, source or campaign, with the conversion rate and value.
**Influenced** counts the conversions a row took part in at all, whatever its credit: rows overlap, so they add up to more than
the total.

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/attribution/compare" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"date_range": {"from": "-30d"}, "goal": {"event": "purchase", "name": "Purchase"}, "group_by": "channel"}'
```

**Paths** lists the most common orders of touches, such as Organic Search → Email → Paid Search, with conversions, value and
the median time from the first touch. Repeats in a row count once. Filter by length to see how many touches people need.

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/attribution/paths" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"date_range": {"from": "-30d"}, "goal": {"event": "purchase", "name": "Purchase"}, "lengths": [2, 3]}'
```

| Option | Default | |
|---|---|---|
| `exclude_direct` | on | Direct sessions are not touches |
| `include_unattributed` | off | adds the conversions without any touch as their own row |
| `repeat_conversions` | off | counts every conversion; otherwise the first per person in the range |
| `filter_test_accounts` | the ad spend setting | leaves out your own team |

## Numbers that differ

| Compared with | Why |
|---|---|
| the ad platform's own conversions | it counts views and uses its own window, and every platform claims the same sale. Ket gives a sale away once |
| `attribution.report` | it counts every conversion and Direct as a touch; the explorer by default counts the first conversion and ignores Direct |
| your revenue total | a conversion without a touch is not in the rows; turn on `include_unattributed` |

## Related

- [Ad spend and ROAS](ad-spend-and-roas.md): the same models with cost
- [Offers, referrals and tracked links](growth.md)
