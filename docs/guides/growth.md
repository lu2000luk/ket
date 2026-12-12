# Offers, referrals, tracked links and attribution

Four growth features share one idea: Ket stores and checks the data, and your app (or a script, or a journey)
decides what to do with it. Offers are per-user grants your checkout reads. Referral programs give each user a share
link and tell you when a referred user converts. Tracked links are short links with UTMs. The attribution reports say
which channels and campaigns brought the conversions.

Every feature here is an Op, so it works the same from the dashboard, the app API (`/api/v1`), MCP and scripts.

## Offers

An offer is a definition in the project (`offers.create`): a `key`, a `kind` and optional `constraints`.

| Kind | Value of a grant |
|---|---|
| `percent_off` | a number 0..100 |
| `amount_off_micros` | a whole number >= 0 (1 unit = 1,000,000 micros) |
| `trial_days` | a whole number 1..3650 |
| `custom` | a JSON object |

Constraints (all optional):

| Constraint | Meaning |
|---|---|
| `min`, `max` | bounds of a number value |
| `default_ttl_ms` | the expiry of a grant that names none (at most 3650 days) |
| `max_active_per_user` | at most this many active offers (of any key, this one included) per user |
| `eligible` | a KEX expression over the flag context; false makes a grant `ineligible` |

`client_visible: true` lets client SDKs read the grants of this offer.

### Granting

A grant gives one user an offer in one environment. It is stored in the user's User Store under the reserved key
`$offer.<key>`, which only these Ops can write.

```bash
curl -X POST https://ket.example.com/api/v1/environments/env_…/offers/winback/grants \
  -H "authorization: Bearer ket_sk_…" -H "content-type: application/json" \
  -d '{"app_user_id": "u_42", "value": 20, "ttl_ms": 604800000}'
```

The answer's `status` is `granted`, `exists` (an active grant of that key is kept; send `"replace": true` to
overwrite it) or `ineligible`. In a script:

```js
const status = await ctx.user.offers.grant("winback", { value: 20, ttlMs: utils.days(7) });
const active = await ctx.user.offers.active();
await ctx.user.offers.revoke("winback");
```

The script runs the same Ops (audited as the script, `source: "script:scv_…"`) and needs the `offers` capability.

### Reading and redeeming

- Server side: `offers.list_active` (one user's active grants).
- Client side: `POST /f/v1/evaluate` with `"include": ["offers"]` adds `offers`, the user's grants of client-visible
  offers. A public key gets them only for a verified user (a user token) or an anonymous-only context.
- Flag rules: `user.offers` is the user's unredeemed grants as `key => value`, e.g. `user.offers.winback >= 20`.
- Checkout: `offers.redeem` with the `order_id`. It is a compare-and-set, so a second redemption fails with
  `conflict` (`details.reason`: `already_redeemed`, `expired` or `not_granted`). Server keys only.

Each grant, redemption and revocation sends `$offer_granted`, `$offer_redeemed` or `$offer_revoked` (with `offer`,
`source` and `value`) when the user has an app user id. `offers.stats` reports grants, redemptions and the redeem rate
per offer and source.

Expired grants disappear with their User Store entry. Archiving an offer (`offers.archive`) stops new grants; existing
grants stay until they expire or are revoked.

## Referrals

A referral program (`referrals.create_program`) names a `destination_url` and a `conversion_event`:

```json
{"key": "friends", "destination_url": "https://example.com/signup", "conversion_event": "subscription_started",
 "rules": {"window_days": 30, "max_rewards_per_referrer": 10, "block_same_device": true}}
```

`referrals.code` returns the user's code (8 characters, the same on every call) and the share link
`<KET_PUBLIC_URL>/r/<code>`. Opening it redirects (302) to the destination with `ket_ref=<code>` added and records
`$referral_click`.

You do not need to store the code: Ket finds referred users by `ket_ref` in their page URLs (the browser SDK also sets
the person property `$referred_by` on the first pageview) or a `ket_ref` event property. Every 10 minutes Ket checks
the referred users' `conversion_event`s that happened within `window_days` of their first referred event:

| Outcome | When |
|---|---|
| `self_referral` | the referred user is the referrer (merged users count as one) |
| `same_device` | with `block_same_device`, both used the same device |
| `capped` | the referrer already has `max_rewards_per_referrer` converted referrals |
| `converted` | otherwise: Ket sends `$referral_converted` for the referred user |

Each referred user converts at most once per program. Ket does not hand out rewards: grant them from an
`events.trigger:$referral_converted` script hook or a journey started by that event, for example with
`offers.grant`. `$referral_converted` carries `program`, `code`, `referrer_usr`, `referrer_app_user_id` and
`referred_usr`.

`referrals.stats` shows codes issued, clicks, conversions, the blocked referrals per reason and the top referrers.
Pausing a program (`status: "paused"`) makes its links answer 404 and stops the checks.

## Tracked links

`links.create` makes a short link `<KET_PUBLIC_URL>/l/<slug>` (7 random characters, or your own `slug`) that
redirects to `destination_url` with your `utm` values added as `utm_source`, `utm_medium`, `utm_campaign`,
`utm_term`, `utm_content` and `utm_id`. Every click records `$link_click`; `links.stats` counts clicks and visitors per
day. After `expires_at` or `links.archive` the link answers 404.

Clicks on both kinds of link use a cookieless daily visitor id (a hash of IP, user agent and host with a daily salt),
so no cookie is set.

To serve both kinds of link from your own domain (a route in your server or edge function that calls the
`redirects.resolve` Op), see [Hosting short links on your own domain](self-hosted-redirects.md).

## Attribution

Ket classifies every web session into a channel (`$channel_type`: Direct, Organic Search, Paid Search, Email, AI
Assistant, Organic Social and so on) from its referrer, UTMs and click ids. AI Assistant covers chatgpt.com,
perplexity.ai, gemini.google.com, claude.ai, copilot.microsoft.com, deepseek.com, meta.ai, grok.com, you.com and
phind.com, by referring domain or `utm_source`.

Three reports take the same query: `date_range`, `goals` (an event name or a `$pageview` path glob each), optional
`filters` and `exclude_test_accounts`.

- `attribution.report` credits each conversion (a goal event in the range) to one touch per model. Touches are the
  user's sessions that started within `lookback_days` (default 30) before the conversion.
  - `first_touch`: the earliest touch.
  - `last_touch`: the latest touch, Direct included.
  - `last_non_direct`: the latest touch that is not Direct.

  A conversion with no touch counts as Direct. `group_by` picks the rows: `channel`, `campaign`, `source`,
  `source_medium` or `channel_campaign`. Revenue is the sum of the conversions' `revenue_property` (default
  `revenue`).
- `campaigns.report` shows, per UTM campaign and channel, the sessions that started in the range (visitors, sessions,
  bounce rate, sessions with a goal) and the conversions and revenue that `model` credits to them.
- `landing_pages.report` shows the same session numbers per entry page and channel.

Tag your links with UTMs (tracked links do it for you) so campaigns show up by name.
