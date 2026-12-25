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
day, plus the visits the [click filters](#click-filters) dropped. After `expires_at` or `links.archive` the link
answers 404.

Clicks on both kinds of link use a cookieless daily visitor id (a hash of IP, user agent and host with a daily salt),
so no cookie is set.

To serve both kinds of link from your own domain (a route in your server or edge function that calls the
`redirects.resolve` Op), see [Hosting short links on your own domain](self-hosted-redirects.md).

## Click filters

Click filters decide which visits of a short link or referral link count as clicks. Set them per environment in
**Links → Link settings → Click filters**, or with `links.settings_update` (`filters`). A filtered visit still
redirects: only the counting changes. It is recorded as `$link_click_filtered` or `$referral_click_filtered`, with the
link's usual properties plus `filter_type` (`ua` or `ip`), `filter_value` (the entry) and `filter_preset`.
`links.stats` reports them as `filtered` (per day too) and `referrals.stats` as `filtered_clicks`, next to the clicks.

The filters are six lists:

| List | Entries |
|---|---|
| `ua_block`, `ua_allow` | user-agent entries: a substring matched anywhere in any case (`curl/`), or `/regex/`, case-insensitive (`/^python-[a-z]+\//`) |
| `ip_block`, `ip_allow` | IPv4 or IPv6 addresses and CIDRs (`10.0.0.0/8`, `2001:db8::/32`); an IPv4-mapped IPv6 visitor matches IPv4 entries |
| `presets_block`, `presets_allow` | ids of the presets below |

Each list holds at most 200 entries of at most 256 bytes. Regexes must compile, and run with a backtracking budget on
the first 1024 bytes of the user agent. CIDRs are stored masked to their network.

**Precedence:** a visit that matches any allow entry (user agent, IP or preset) counts, even when a block entry also
matches. Otherwise a visit that matches a block entry is filtered. Otherwise it counts. An allowlist on its own changes
nothing: use it for exceptions, such as your office IP or your own monitor.

A preset is added by reference, so it follows Ket's updates; each has a `version`. `links.filter_presets` lists them
with their entries:

| Id | Name | Matches |
|---|---|---|
| `known_bots` | Known bots | every user agent on the device-detector bot list, the same list ingest uses for `is_bot` |
| `search_engines` | Search engines | Googlebot and the other Google crawlers, bingbot, BingPreview, DuckDuckBot, YandexBot, Baiduspider, Applebot, Yahoo! Slurp, Sogou, SeznamBot, Naver Yeti, Qwant, Mojeek, PetalBot, Coc Coc and others |
| `ai_crawlers` | AI crawlers | GPTBot, ChatGPT-User, OAI-SearchBot, ClaudeBot, Claude-User, Claude-SearchBot, anthropic-ai, PerplexityBot, Perplexity-User, Google-Extended, CCBot, Bytespider, Amazonbot, meta-externalagent, cohere-ai, Applebot-Extended, Diffbot, MistralAI-User, DuckAssistBot and others |
| `social_previews` | Social media embeds | facebookexternalhit, Twitterbot, LinkedInBot, Slackbot, Discordbot, TelegramBot, WhatsApp, Pinterestbot, redditbot, Embedly, SkypeUriPreview, Iframely, Bluesky, Mastodon and others |
| `non_browser` | Non-browser UAs | a missing or empty user agent, curl, Wget, python-requests, Go-http-client, okhttp, Java/, axios, node-fetch, libwww-perl, PostmanRuntime, HeadlessChrome, PhantomJS and others |
| `monitoring` | Uptime and monitoring | UptimeRobot, Pingdom, StatusCake, Site24x7, Better Uptime, Uptime Kuma, Checkly, Datadog, New Relic, GTmetrix, Lighthouse and others |
| `security_scanners` | Security scanners | zgrab, masscan, Nmap, Nuclei, sqlmap, Nikto, WPScan, Acunetix, Qualys, Nessus, OpenVAS, Censys and others |

`links.filter_test` answers whether a visit with a given `user_agent` and `ip` would count and which entry decided
it (`rule`, plus `overridden` when an allow entry beat a block entry), against the saved filters or a draft
`filters`; the settings sheet runs it as you type. A link with `click_filters: false` (`links.create`,
`links.update`, or **Apply click filters** in its sheet) counts every visit.

```json
{"env_id": "env_...", "filters": {"presets_block": ["search_engines", "ai_crawlers", "non_browser"], "ip_allow": ["203.0.113.7"]}}
```

The filters are compiled once per change and cached on each node with the redirects.

## Attribution

Ket classifies every web session into a channel (`$channel_type`: Direct, Organic Search, Paid Search, Email, AI
Assistant, Organic Social and so on) from its referrer, UTMs and click ids. AI Assistant covers chatgpt.com,
perplexity.ai, gemini.google.com, claude.ai, copilot.microsoft.com, deepseek.com, meta.ai, grok.com, you.com and
phind.com, by referring domain or `utm_source`.

Three reports take the same query: `date_range`, `goals` (an event name or a `$pageview` path glob each), optional
`filters` and `exclude_test_accounts`.

- `attribution.report` credits each conversion (a goal event in the range) to the user's sessions that started within
  `lookback_days` (default 30) before it, by up to six models: `first_touch`, `last_touch`, `last_non_direct`,
  `linear`, `time_decay` and `position_based`. [Attribution models](attribution-models.md) explains them with an
  example, and the explorer that compares them.

  A conversion with no touch counts as Direct. `group_by` picks the rows: `channel`, `campaign`, `source`,
  `source_medium` or `channel_campaign`. Revenue is the sum of the conversions' `revenue_property` (default
  `revenue`).
- `campaigns.report` shows, per UTM campaign and channel, the sessions that started in the range (visitors, sessions,
  bounce rate, sessions with a goal) and the conversions and revenue that `model` credits to them.
- `landing_pages.report` shows the same session numbers per entry page and channel.

Tag your links with UTMs (tracked links do it for you) so campaigns show up by name. To see campaigns next to what they
cost, connect your [ad spend](ad-spend-and-roas.md).
