# 22 — Broadcasts upgrade, ad spend and ROAS, legal documents, annotations

Status: v1 plan · 2026-12-04. Owner ruling R-41, extended for ad spend by R-41b (10-decisions Part 2). Roadmap tracks **G** (09, #417–#423 and #540–#544) and **H** (09, #424–#434). This file is binding for the broadcasts upgrade (audiences, every G channel, A/B tests with an automatic winner, send-time optimization, broadcast stats), marketing analytics (ad spend from Google Ads, Meta and LinkedIn, uploads and script sources, joined with attribution into cost per conversion and ROAS), legal documents (templates, auto-filled compliance documents, built-in e-signature, e-sign integrations, a public request page and an agent legal helper) and annotations (manual and automatic chart annotations with two-way Grafana sync).

Where it disagrees with 05 §11 (broadcasts as a one-node journey with enrollments; "send-time optimization: later"), 05 §13.3 and the 05 Later list ("ad spend/ROAS (OD-52)"), OD-52 (for spend and ROAS only; audience sync stays later), 06 §5.13 (DPA, RoPA and subprocessor list as repo templates only) and OD-24 (HIPAA/BAA dropped: dropped for Ket as a product, but a BAA template for the owner's own customers is added here), 07 §3.1 (the `annotations.*` Ops) and 12 §7.4 (annotations out only), this file wins; those sections point here. Plan/g (R-28/R-29, rows #211–#219, unmerged on 2026-12-04) owns templates, channels, the send pipeline, `messages.send`, script providers and the broadcast row #118; this file only extends them and repeats none of those rows.

Why one file: the four features are small next to plans 19–21 and share the same building blocks (the send pipeline, attribution, the integrations framework #230, the render worker #286, the public controller family of 14 §16.1, the outbound webhook event bus). Each Part stands alone; Part E holds what they share.

Vendor API facts below come from the vendors' public docs as known on 2026-12-04. Facts not re-checked against the current docs are marked **[verify]**; the build row of each kind confirms them and records fixtures before it lands. Nothing here is legal advice; every legal template, default and helper output says so (06 §5.13).

## 1. Goals and non-goals

Goals

- **G1 Broadcasts that marketers use.** One composer: an audience from cohorts, filters, CSV lists or a mix of them with a live count; content on every G channel; A/B tests that pick and send the winner by themselves; send-time optimization; a holdout; and a stats page with opens, clicks, bounces, complaints, unsubscribes, goal conversions and revenue per variant.
- **G2 What marketing costs.** Daily ad spend from Google Ads, Meta and LinkedIn through their APIs, from CSV/XLSX uploads, sheet URLs, object stores and analytics tables, and from scripts for any other platform (ready-made for TikTok, Microsoft, Reddit, Snapchat, Pinterest and X), joined with attribution (05 §13.2 plus the linear, time-decay and position-based models of §10.5, `Ket.Query.Channels`) into cost per conversion, cost per customer and ROAS by channel, source, campaign, ad and UTM value, next to the platforms' own reported numbers; a readiness checklist, a typed UTM audit and `ad_spend.diagnose` say what is missing (R-41b).
- **G3 Legal documents both ways.** The owner sends agreements to its customers (DPA with the SCC annex, BAA, custom agreements) and keeps its own compliance documents (sub-processor list, RoPA, privacy, cookie and terms policies), generated from what the install is configured to do and kept current when it changes.
- **G4 Signing.** Built-in e-signature with a verified signer, typed or drawn signatures, a hash-chained audit trail and a signed PDF whose hash is stored; or DocuSign, Dropbox Sign, Documenso or OpenSign through integration kinds.
- **G5 Self-serve for customers.** A public request page where the owner's customers request, fill and sign a DPA or BAA without an email thread, and subscribe to sub-processor changes.
- **G6 Annotations everywhere.** Notes on charts (project, dashboard or insight; a moment or a range), automatic annotations for deploys, releases, flags, experiments, incidents, broadcasts and script deploys, writable from the API, SDKs, scripts and the CLI, synced both ways with Grafana.
- **G7 Every feature is an Op** (R-3): REST, MCP, the agent and scripts use the one registry.

Non-goals

- No conversion upload back to ad platforms, no budget alerts and no ad platforms beyond the three APIs (owner: not picked); other platforms arrive through uploads, sheets, object stores, tables and script sources (§9.3–§9.4, §9.6–§9.7). Ad audience sync stays Later #130 (OD-52).
- No marketing metrics beyond cost per conversion and ROAS (owner): impressions and clicks are stored because the platforms report them and the tables show them as raw columns, but no CPC, CTR or CPM analysis, pacing or forecasts are built on them. R-41b adds only variants of the same two: cost per customer (cost per conversion of the goal flagged as customer) and the platform-reported ROAS and cost per conversion shown next to Ket's own (§9.8). No platform optimization recommendations.
- No qualified electronic signatures (eIDAS QES) and no identity proofing beyond email and step-up: the built-in signature is a simple (and, with the PAdES seal, advanced-evidence) electronic signature; owners that need QES use an e-sign kind that offers it.
- No legal advice: templates are starting points, the helper flags and drafts, counsel decides.
- No "joke formats" for legal documents (owner).
- No AI summaries of broadcasts and no per-recipient AI copy (not asked); AI helps draft content through the existing agent tools only.
- No live vendor accounts in tests: fake vendor servers only (R-1 build rules). No benchmarks run by agents (owner rule); budgets are design targets.

## 2. What exists today (or lands first)

| Piece | Where | Used here for |
|---|---|---|
| Broadcasts, topics, preference center, one-click unsubscribe | 05 §11.2, §11.8 and #118 (as rewritten by plan/g): broadcast journeys (`kind = 'broadcast'`) with a one-node shortcut, `BroadcastPlan`/`BroadcastChunk` jobs, `broadcasts.create/schedule/cancel/list` | extended into the composer of Part A |
| Send pipeline, channels, templates | 05 §11.3–§11.5, #116, plan/g #211–#214: `Send.deliver/2`, email providers (Swoosh and script providers), in-app, webhook, Slack/Discord; Liquid + MJML and React emails (#378) | every broadcast message goes through it unchanged |
| Deliveries | CH `deliveries` (05 §2.5, one row per status transition, `source`) | broadcast stats (§6) |
| Cohorts and lifecycle segments | 02 §9, `cohort_members`; plan/g #217 | audience parts (§4.1) |
| Experiments stats engine | 05 experiments, #68 (Bayesian and frequentist sufficient statistics) | A/B auto-winner (§5.2) |
| Attribution and channels | 05 §13, #119; `Ket.Query.Channels` (02 §3.3: channel rules after the GA4 default channel group, click ids); `attribution.report`, `campaigns.report` | conversions and revenue per channel, source and campaign (§10) |
| Revenue and FX | 02 §7.8: `revenue` table, per-env reporting currency and static FX table (`revenue_settings.update`) | ROAS revenue and spend currency conversion |
| Integrations framework | `Ket.Integrations` (12 §2, #230): kinds, installs, vault credentials, OAuth, runs `isr_`, health, inbound endpoints, `Ket.Webhooks.Verify` | ad platform kinds (§9.2), e-sign kinds (§15), Grafana (§19) |
| Analytics imports | 12 §9, #243: cursors, overlap windows, run stats, `imported_aggregates` | spend sync runs reuse cursors and runs |
| Analytics dialects | `Ket.Analytics` (11 §3, #191–#198) | every new analytics table and query runs on ClickHouse, DuckDB and Doris |
| Render worker | `runtime/render` on the sandbox pool, `pdf-lib` 1.17.1 + `@pdf-lib/fontkit` 1.1.1 (15 §6.3, #286) | legal PDFs, signature stamping, certificates (§14.5) |
| Compliance kit | 06 §5.13, #97: `compliance.subprocessors`, `compliance.privacy_notice`, `docs/compliance/*` templates, TOMs generated from controls | the generated legal documents of §13 |
| Consent config | 06 §5.3, #92: `consent_configs` (purposes, modes, regions, banner, `policyVersion`) | the cookie policy (§13.4) and re-prompting on policy changes |
| DSR form and public pages | 14 Part C, #274–#276: `KetWeb.Public` controller family, no-JS pages, email verification, Cap, status pages, three-input theme | the legal request page (§16) follows the same model |
| Ket.Storage, encryption | 01, 06 §5.8: object store, `Ket.Storage.Encrypted` | signed PDFs, signature images, uploads |
| Audit | 06 §5.9: hash-chained `audit_entries`, `audit.verify` | legal actions; the signing trail anchors into it (§14.4) |
| Outbound webhook bus | 08 §3.3, #107 | automatic annotations (§18.2), Grafana push, notifications |
| Grafana | 12 §7, #239/#240: `annotation_sink` push, Ket data source plugin | two-way annotation sync (§19) |
| Releases and deploy markers | 06, 14 §5.2: `releases.deploys` | `deploy` and `release` annotations |
| Script crons | 18, #367: `jobs.job(name).cron(...)` | script spend sources (§9.4, §9.7) |

# Part A — Broadcasts upgrade (G, feature 5)

## 3. Model

A broadcast stays a journey of `kind = 'broadcast'` (`jrn_`, 05 §11.1), so its id, versions, publish, pause, archive, test mode, ETA and the agent confirmations stay those of #118. R-41 adds a `broadcast` block to the draft and compiled graph, a run per send (`bcr_`), a recipient snapshot on the analytics backend, and per-run stats.

```json
{ "schema": 1,
  "trigger": { "type": "broadcast" },
  "broadcast": {
    "audience": {
      "include": [ { "cohort": "coh_…" }, { "list": "aul_…" },
                   { "filter": [ { "prop": "plan", "op": "eq", "value": "pro" }, { "prop": "$geoip_country_code", "op": "in", "value": ["DE", "AT"] } ] } ],
      "match": "any",                       // any = union | all = intersection of the include parts
      "exclude": [ { "cohort": "coh_…" }, { "list": "aul_…" } ],
      "where": "user.props.locale != 'fr'", // optional KEX, checked per recipient at send (server locality)
      "limit": null, "sample_seed": null    // optional cap: a deterministic random sample
    },
    "channels": [ { "channel": "email", "connection": "chn_…", "topic": "sub_…" },
                  { "channel": "in_app" } ],
    "delivery": "first_reachable",          // first_reachable (in list order) | all
    "variants": [
      { "key": "a", "name": "Short subject", "weight": 50000,
        "content": { "email": { "template": "tpl_…", "vars": { "subject": "…" } }, "in_app": { "template": "tpl_…" } } },
      { "key": "b", "name": "Long subject", "weight": 50000, "content": { "email": { "template": "tpl_…" } } } ],
    "ab": { "mode": "test_then_winner",     // off | split (all recipients, fixed weights) | test_then_winner
            "test_fraction": 20000,         // parts of 100 000 of the audience that get the test
            "metric": "click_rate",         // open_rate | click_rate | goal_rate | revenue_per_recipient
            "decide_after_ms": 14400000, "min_per_variant": 500, "threshold": 0.95,
            "guardrails": ["unsubscribe_rate", "complaint_rate"],
            "fallback": "best_observed" },  // best_observed | control | manual
    "holdout": { "fraction": 0 },           // parts of 100 000 that receive nothing (lift baseline)
    "schedule": { "at": "2026-12-10T09:00:00Z", "recurrence": null,
                  "time": "absolute",       // absolute | recipient_local (same wall-clock time per user) | sto
                  "sto": { "window_ms": 86400000, "min_signals": 3, "fallback": "audience_best" },
                  "throttle_per_min": null },
    "goal": { "event": "subscription_started", "where": null, "within_ms": 604800000,
              "revenue": "revenue_table" }  // none | revenue_table | an event property path
  },
  "start": "send", "nodes": { "send": { "type": "send_broadcast", "next": "end" }, "end": { "type": "exit" } } }
```

- **Shortcut and full graphs.** A broadcast whose graph is the `send_broadcast` shortcut is delivered by the run machinery of §7 without enrollment rows (one row per recipient in `broadcast_recipients` instead), which lifts the SQLite ceiling of 05 §11.2 risks for one-off sends. A broadcast that needs more steps (wait, branch, follow-up) stays a full journey whose trigger is `broadcast`; its first `send` node may still use variants, STO and the holdout, and its enrollments follow 05 §11.2.
- **Runs.** Every occurrence (one-off, or each recurrence) is a `broadcast_runs` row (`bcr_`) with its own audience snapshot, variant assignment, winner, status and stats. A run is immutable once planned except for its status, winner and counters.
- **Validation at publish** (`journeys.publish`, extended): the audience resolves (cohorts and lists exist in the env, filters compile on the env's backend), every variant has content for every channel listed, templates are pinned, weights sum to 100 000, `ab.test_fraction + holdout.fraction ≤ 100 000`, `decide_after_ms ≥ 1 h`, `schedule.at` is in the future (or `now`), STO windows ≤ 7 days, the goal event exists in the catalog (warning only).

## 4. Audience

### 4.1 Parts and combination

| Part | Resolved from | Notes |
|---|---|---|
| `cohort` | `cohort_members` (02 §9) at plan time | static and dynamic cohorts, lifecycle cohorts (#217); refreshed once before planning when older than 15 min |
| `filter` | person properties in `users` (the insight filter model, 02 §10, compiled through `Ket.Analytics`) | the same filter UI as cohorts and insights; no new language |
| `list` | `audience_list_members` (§4.2) | static uploads or URL-refreshed lists |
| `where` | KEX over the server context, per recipient at send | for rules filters cannot express (KV, counts); excluded recipients count as `suppressed:audience` |

`include` parts combine with `match` (`any` union, `all` intersection), then every `exclude` part is removed, then `limit` samples deterministically (`cityHash64(user_id, seed)` order) when set. Identity follows the canonical user (02 §5), so a merged user counts once. The whole resolution is one analytics query per run (§7.1).

### 4.2 Audience lists (CSV and URLs)

- `audience_lists` (`aul_`, app DB, env level): name, `source` (`upload` | `url`), identifier column and kind (`app_user_id`, `email`, `anonymous_id`, `phone` (E.164), or a group key of a chosen group type), extra columns kept as list attributes (usable as template variables `list.<column>` in broadcasts sent to that list), `refresh` (for `url`: cron or interval ≥ 1 h; Google Sheets "publish to web" CSV URLs and any HTTPS CSV), `unmatched_policy` (`skip` default | `create_profiles`), `consent_basis` for created profiles (`attested`, required with `create_profiles`), counts, last import.
- **Upload.** `audience_lists.upload` takes CSV or XLSX (≤ 200 MiB, ≤ 2 000 000 rows; streamed to `Ket.Storage`, parsed by a job): header detection, delimiter and encoding sniffing (UTF-8, UTF-16, Latin-1), a mapping step (the dashboard previews the first 20 rows), normalization (emails trimmed and lowercased, phones to E.164 with the project's default region), matching through `Ket.Users.resolve` in batches of 1 000. Result: matched, unmatched, duplicates, invalid rows; the unmatched file can be downloaded with `pii:read` for 7 days.
- **Created profiles.** With `create_profiles`, each unmatched email row creates a user with `$email` and the mapped columns as properties (`$set`, source `import:list`), with the marketing consent recorded as `consent_records` source `import` and the attested basis; the dashboard asks for the attestation in a confirmation. Off by default.
- **Storage.** Members live on the analytics backend (`audience_list_members`, §23.1), one immutable snapshot per import (`import_id`); the list points at its current import, older imports are deleted after 7 days. The source file is deleted after parsing (kept 7 days on failure for diagnosis).
- PII: the list rows hold user ids and a hash of the identifier, never the raw identifier; raw values exist only in the uploaded file during parsing and in the unmatched file.

### 4.3 Live count

`broadcasts.estimate` (also called on every audience edit, debounced 400 ms, cached 60 s per audience hash):

- **Audience** — exact count from the analytics backend (the §7.1 query with `count()`), with the count per include and exclude part.
- **Reachable per channel** — the send pipeline's checks 2–5 (address, consent, topic, suppression; 05 §11.3) run on a deterministic sample of ≤ 10 000 audience members and are scaled, shown with a ± interval and the top suppression reasons; exact numbers appear on the run once planned. `first_reachable` shows how many go to each channel.
- **Split** — test, winner, holdout and per-variant sizes; the ETA from the channel rate limits and the STO window.

The estimate never reads raw addresses into the response: counts only.

As built (Milestone G, #417): `Ket.Messaging.Audience` (check, the member SELECT, `count/3`, keyset `page/4`, `sample/4`), `Ket.Messaging.AudienceLists` (+ `Parse`, `Xlsx`, jobs `AudienceImport` and the 15-minute cron `Jobs.AudienceLists`), `Ket.Messaging.Broadcasts.Block` (the `broadcast` block, compiled by `journeys.validate`/`publish`) and `Ket.Messaging.Broadcasts.Estimate`. Decisions the plan left open or changed:

- **Sampling order.** `limit` orders by the lowercase hex MD5 of `"<sample_seed>:<user uuid>"` (new dialect callback `md5_hex/1`) instead of `cityHash64`, so ClickHouse, DuckDB and Doris pick the same users; the estimate's reachability sample uses the seed `estimate`.
- **Universe.** Every part is a predicate over `SELECT DISTINCT ket_canon(user_id) FROM users`; list rows of a merged-away id land on the canonical user. Cohorts are read as materialized (no refresh before planning yet).
- **Identifier kinds.** `app_user_id`, `email`, `anonymous_id`, `phone` and **added** `user_id` (a `usr_` id). The group-key kind is not built (a group is not a recipient; it waits for group sends). Email and phone match the `$email`/`email` and `$phone`/`phone` person properties; id kinds derive the `usr_` id and must be a known user.
- **Phones.** E.164 with a calling-code table of about 110 regions and the list's `default_region` (not the project's: there is no project region yet); a national number of another region needs `+` or `00`.
- **Lists.** `audience_list_members.id_hash` is the hex SHA-256 as a `String` (not `FixedString(32)`); a refresh is `refresh_s` (≥ 3 600 s), not a cron. Inline uploads (text, or base64 for XLSX) go through the Op; without content the Op returns a presigned `PUT` link (1 h) and the import waits for the file. An unclosed quote ends the file as one invalid row. **Added:** `audience_lists.preview` (the mapping step's parse of the first 20 rows with a suggested id column and kind) and `audience_lists.members` (attributes masked without `pii:read`); `audience_lists.unmatched` refuses agents as well as callers without `pii:read`. Files are sealed (`Ket.Storage` kind `audience-lists`).
- **Created profiles.** Each row becomes anonymous id `aul:<hash prefix>` with a `$consent` event (consent `PRESENT | analytics | marketing`, `source: import`, `policy_version: attested`) and a `$set` of `$email`/`$phone` and the mapped columns, through server ingest (`key_id` `import:list`); the new users are list members at once and join the `users` universe once ingested.
- **Estimate.** Default sample 1 000 (max 10 000); a 95 % Wilson interval; `where` failures are the `audience` reason. Shortcut: no 60 s result cache yet (the dashboard debounces). The ETA is the enroll rate, the throttle and the STO window, whichever is longest. `broadcasts.estimate` also estimates a #118 cohort broadcast (its send node as a one-channel block).
- **Sends.** `broadcasts.create` takes `audience` (with `template`) or a whole `broadcast` block and builds a `send_broadcast` node; the node picks one variant per recipient by the journey split hash and sends per `delivery`, with `list.<column>` template variables from the first included list holding the recipient.

## 5. Variants, A/B tests and the holdout

### 5.1 Assignment

At plan time each recipient gets `phase` and `variant` from `hash(ket1.<journey salt>.b.<bcr>.<usr_id>)` (the journey split hash, 05 §11.1): first the holdout (`phase = 'holdout'`, nothing sent; deliveries row status `suppressed`, reason `holdout`), then the test fraction split by variant weights (`phase = 'test'`), then the rest (`phase = 'remainder'`, `variant = ''`) for `test_then_winner`; with `split` every non-holdout recipient gets a variant; with `off` there is one variant. Assignment is deterministic for a run and stored in the snapshot.

### 5.2 Automatic winner

- **When.** After `decide_after_ms` from the end of the test sends (the last test slot), a `Ket.Messaging.Jobs.BroadcastDecide` job evaluates; if no variant has `min_per_variant` delivered recipients, it re-checks hourly up to 3 × `decide_after_ms`, then applies `fallback`.
- **Metric.** Rates per delivered recipient (unique opens, unique clicks, goal conversions within `goal.within_ms` measured so far, revenue per recipient). Opens exclude machine opens (§6.2) by default.
- **Decision.** The experiments engine (#68) computes, for rate metrics, the Beta-Binomial posterior probability that each variant is best (and for revenue the bootstrap on per-recipient revenue, the engine's continuous-metric path). The winner is the variant whose probability to be best ≥ `threshold`. A variant whose `guardrails` rates are worse than the control with ≥ 95 % probability is excluded first. No winner at the deadline → `fallback`: `best_observed` (highest observed rate), `control` (the first variant) or `manual` (the run waits for `broadcasts.select_winner`; a member is notified through the env's notification routes).
- **Send.** The winner is written on the run (`winner`, `winner_reason`: `auto` | `fallback` | `manual`, probabilities), the `broadcast.winner_selected` webhook event fires, and the remainder is sent through the same slots machinery (§7.2) with the winner's content. STO for the remainder starts at the decision time. A manual pick by a member or the API overrides at any time before the remainder starts.
- **Report.** The run shows each variant's rates with intervals, the probability to be best over time and the reason for the decision.

### 5.3 Holdout and lift

The holdout receives nothing. Its goal conversion rate over the same window is the baseline: the stats show `lift = (rate_sent − rate_holdout) / rate_holdout` with an interval from the same engine, and incremental conversions and revenue. A holdout of 0 hides lift.

## 6. Stats

### 6.1 Measures

Per run, per variant, per channel and over time (hourly for the first 72 h, then daily):

| Measure | Source |
|---|---|
| Recipients, holdout, suppressed by reason | `broadcast_recipients`, `deliveries` (`suppressed` rows) |
| Sent, delivered, failed | `deliveries` statuses |
| Opens (unique, total, machine) | `deliveries` `opened`; in-app `$message_shown` |
| Clicks (unique, total) and clicks per link | `deliveries` `clicked` with `link_index` (the signed click URL `/l/v1/c/<token>` already carries `{dlv, url_index}`, 05 §14.2); in-app `$message_clicked` |
| Bounces (hard, soft), complaints | provider callbacks (05 §11.4) |
| Unsubscribes (one-click, preference center, per topic) | the unsubscribe and preference tokens gain the `dlv` id, so each opt-out attributes to its delivery and run |
| Goal conversions and revenue | `events` (goal event, optional `where`) or the `revenue` table (net of refunds) per recipient within `goal.within_ms` after their delivery; holdout over the same window from the run's planned send time |
| Lift | §5.3 |

Rates divide by delivered recipients (opens, clicks) or by recipients in the phase (goal, revenue, holdout comparisons). The link table shows each URL of the template with unique clicks and click share, and the email preview can overlay click shares on links (a click map).

### 6.2 Machine opens

Opens from privacy proxies inflate open rates. A delivery's open is marked `machine` when the provider flags it, or when it arrives from Apple Mail Privacy Protection proxy ranges or within 2 s of delivery from a known image-proxy user agent **[verify the current Apple MPP proxy signals and Gmail image proxy behaviour at build time]**. Machine opens are counted separately and excluded from `open_rate` by default (a toggle on the stats page includes them).

### 6.3 Where stats appear

`broadcasts.stats` (runs, variants, channels, series, links), the broadcast page, the deliveries page filter by run, the user page (the user's broadcast deliveries), `$message_*` events for insights and funnels, and outbound webhook events `broadcast.run_planned`, `broadcast.run_started`, `broadcast.winner_selected`, `broadcast.run_completed`, `broadcast.run_failed`.

As built (Milestone G, #420): `Ket.Messaging.Broadcasts.Stats` (Ops `broadcasts.stats`, `broadcasts.export_stats`), `Ket.Messaging.MachineOpen`, analytics migration `0420_delivery_stats` (CH `ALTER … ADD COLUMN` plus a `bloom_filter` skip index on `run_id`; DuckDB and Doris carry the columns in their `0116` CREATE, Doris with `run_id` in `bloom_filter_columns` instead of a bitmap index). Decisions the plan left open or changed:

- **Rows.** `Ket.Messaging.Log` writes `run_id`, `variant`, `link_index` and `machine_open` on every `deliveries` row. A click through `/l/v1/c/<token>` logs `link_index` = the token's index + 1 (0 stays "none", provider-tracked clicks). A repeat open or click (the delivery already has that status, or an open after a click) is not applied to the app row but still logged, so totals count every open and click; unique counts are per recipient (per delivery for the series).
- **Machine opens.** Provider flag (SendGrid `sg_machine_open`, Postmark `MachineOpen`, Mailgun `machine-open`/`client-info.bot`), the bare `Mozilla/5.0` MPP user agent or an address in 17.0.0.0/8, or a known image proxy (`GoogleImageProxy`, `YahooMailProxy`, …) within 2 s of delivery. SES, Postmark, SendGrid and Mailgun opens carry user agent, address and time; Resend opens carry none.
- **Tokens.** Unsubscribe and preference tokens are `{env, usr, exp, topic, dlv}` when minted for a message (older 3- and 4-field tokens still verify). A one-click or page unsubscribe moves that delivery to `unsubscribed` (reason `one_click`), a preference save that opts out of the delivery's own topic and channel or of everything to `unsubscribed` (`preference_center`); provider unsubscribes keep no reason (`source: provider` in the stats).
- **Goals.** Per recipient, any goal event within `within_ms` after the slot counts once; revenue is the goal events' property sum in the window, or with `revenue_table` the recipient's net `revenue_events` amount in the window whatever the goal. The KEX `where` runs per candidate event (`Journeys.Engine.matches?/4` with `event.*`) for up to 20 000 events, else the SQL count is used and `where_applied` is false. Goal stats are per variant and in the totals; the channel grouping has delivery measures only.
- **Lift.** Delta-method 95 % interval on log(rate_sent / rate_holdout) (no interval with zero conversions on either side); `prob_positive` is the Beta posterior probability that sending beats the holdout.
- **Links.** Each variant's tracked hrefs are read from its pinned email template source in token order (`Links.tracked/1`; Liquid hrefs stay raw); clicks and unique clicks per link with the share of the variant's link clicks are the click-map data.
- **Not counted.** In-app `$message_shown`/`$message_clicked` (they name the message, not the delivery). The user page view of broadcast deliveries is #421's; `deliveries.list` gains `run_id` and `variant` filters and its rows `run_id` and `variant`.
- **Events.** `broadcast.run_planned` (also for an empty run, then `run_completed`), `run_started`, `winner_selected`, `run_completed` and `run_failed` (a plan or send job's last attempt failed: the run turns `failed` with `error`) carry `{broadcast_id, key, name, run}` with the run as `broadcasts.runs` shows it.
- **Export.** CSV is the variants table with a total row; XLSX has Variants, Channels, Links and Series sheets; the file is an ad-hoc export of kind `broadcast_file` (7 days, 24 h link).

## 7. Planning and sending

### 7.1 Plan

At `schedule.at` minus the planning lead (5 min; at once for `now`), `Ket.Messaging.Jobs.BroadcastPlan`:

1. creates the `bcr_` run (`planning`), refreshes stale cohorts and lists;
2. runs one `INSERT … SELECT` on the analytics backend that resolves the audience (§4.1), assigns phase and variant (§5.1) and the send slot (§7.3), and writes `broadcast_recipients` (CH and Doris: `INSERT INTO … SELECT`; DuckDB: the same statement in its own process);
3. counts per phase, variant and slot, stores them on the run and moves it to `scheduled`.

A run with 0 recipients completes with `empty`. Planning is idempotent per run (the insert carries the run id; a retried plan deletes the run's partial snapshot first, CH lightweight delete scoped by `run_id`).

### 7.2 Send

The per-minute scheduler (01 §7.5) finds due slots of `scheduled`/`sending` runs and inserts one `BroadcastChunk` job per 1 000 recipients of the slot (keyset over `broadcast_recipients` ordered by `(env_id, run_id, slot_at, user_id)`). Each chunk calls `Send.deliver/2` per recipient and channel with `idempotency_key = sha256(bcr, usr, channel)`, `source = broadcast`, `run_id`, `variant`, the template version pinned at publish, the `where` KEX check first. `first_reachable` tries the channels in order and stops at the first one whose checks 2–5 pass. Throttle: `throttle_per_min` and each connection's token bucket bound the rate. Pause stops new chunks; resume continues from the snapshot; cancel marks the rest `suppressed:cancelled`.

### 7.3 Send time

- `absolute`: every recipient's slot is `at` (spread by the throttle).
- `recipient_local`: the wall-clock time of `at` in each recipient's time zone (`$timezone` property → last device time zone → project time zone); recipients whose local time has already passed today get it tomorrow when the run's window allows, else now.
- `sto`: each recipient's slot is their best hour inside `[at, at + window_ms]`. **Model**: per user, an hour-of-week histogram (168 bins, in the user's time zone) of engagement over the last 90 days with a 30-day exponential half-life: `$message_opened` (non-machine) and `$message_clicked` weight 3, `$session_start` weight 1 (configurable event list per env, `messaging.sto`). The slot is the highest-scoring hour inside the window (ties: earliest). Users with fewer than `min_signals` signals get the audience's aggregate best hour (`audience_best`) or `at` (`fallback: at`). The model is computed inside the §7.1 query (one grouped subquery over `events` restricted to the audience), so nothing is stored per user beyond the slot. Slots are rounded to 15 minutes.
- Quiet hours (05 §12.2) and frequency caps still apply at send: a slot inside quiet hours defers like any send.
- The test phase of `test_then_winner` uses `absolute` or `recipient_local` (STO would stretch the test); STO applies to the remainder.

As built (Milestone G, #419): `Ket.Messaging.Broadcasts.SendTime`, called per planning page of `Runs` (the #418 paging replaces the single planning query, so the model is one grouped query per page of 1 000 users):

- **Zones.** `$timezone` user property → the last non-empty `events.timezone` of the last 90 days → the project's zone → UTC. `recipient_local` takes the wall-clock time of `at` in the project's zone; "the run's window" is `schedule.sto.window_ms` (default 24 h).
- **Model.** The SQL groups the env's `messaging.sto` events per canonical user and UTC hour (`sum(weight)`, `count`, bots excluded, `$message_opened` with a true `$machine` property excluded) on ClickHouse, DuckDB and Doris; binning into the user's local hour of week and the 30-day half-life decay run in Elixir, because ClickHouse takes a constant zone only (an hour bucket counts in the local hour of its start). Candidates are the 15-minute steps of `[start, start + window_ms]`, the first rounded up.
- **`audience_best`** is the summed histogram of a deterministic sample of 2 000 audience members (`Audience.sample/4`), computed by the first plan job and carried in its continuations; with no signals at all it falls to the first step.
- **Phases.** Holdout and test slots are `at` under `sto` (the test phase may use `recipient_local`); the remainder of `test_then_winner` starts at `at + decide_after_ms` (`at + window_ms + decide_after_ms` under `recipient_local`, whose test slots spread over the window and the decision waits for the last), so its slots fall after the decision. As built (#419 review): device zones are read only for users without a valid `$timezone`; the best-slot search does one zone lookup per UTC hour.
- **Setting.** `messaging_settings.get/update` gain `sto.events` (1–20 `{event, weight}`, weight > 0 and ≤ 100, replaced whole; default `$message_opened` 3, `$message_clicked` 3, `$session_start` 1).

### 7.4 Recurrence

`recurrence` (RRULE, 05 §11.1) creates a run per occurrence; each run snapshots its own audience. A recurring broadcast may reuse the last winner (`ab.reuse_winner: true`, default false) instead of testing again.

As built (Milestone G, #418): `Ket.Messaging.Broadcasts.Runs` (+ `Decide`, `Outcomes`; jobs `BroadcastRunPlan`, `BroadcastRunSend`, `BroadcastRunChunk`, `BroadcastDecide`), app table `broadcast_runs` and analytics table `broadcast_recipients` (CH, DuckDB, Doris; `0418`). Decisions the plan left open or changed:

- **Which broadcasts run this way.** A published graph whose start node is `send_broadcast` followed only by `exit` (the shortcut) is sent by runs; any other broadcast graph keeps journey enrollments (its `send_broadcast` node picks the variant by the journey split hash). The per-minute tick starts both kinds.
- **Planning.** The audience is paged in Elixir (`Audience.page/4`, 1 000 per page, 20 pages per job, then a continuation) and the phase and variant are assigned there with the canonical murmur3 split hash `ket1.<jrn>.b.<bcr>.<usr>` (holdout, then the test fraction, then the remainder; inside a phase the bucket is rescaled to the weights), then written with one insert per page; SQL has no murmur3 on all three backends, so this replaces the single `INSERT … SELECT`. A re-written row replaces itself (ReplacingMergeTree / Unique Key / `INSERT OR REPLACE`), so a retried plan needs no delete. Rows keep 400 days (`retention_days`).
- **Sending.** A self-rescheduling page job per phase (`test`, `remainder`, or `all`) reads the next 1 000 recipients (at most `throttle_per_min` when set) in `(slot_at, user_id)` order and queues one chunk job; the next page waits for the throttle and the next slot, whichever is later. The cursor and a send `epoch` live on the run (`progress`): pause stops between pages (queued chunks snooze), resume starts a new epoch from the cursor and older page jobs do nothing. Every send goes through the `send_broadcast` node and `Send.deliver/2` with `idempotency_key = sha256("<bcr>.<usr>.<channel>")`, `run_id` and `variant` (new `message_deliveries` columns). A run is `completed` once its last chunk is queued; a cancel after that still drops its queued chunks (the chunk checks the broadcast's `cancelled_run`). Slots come from #419 (§7.3); holdout recipients get no deliveries row and cancel writes no `suppressed:cancelled` rows (the snapshot answers both).
- **Decision.** `min_per_variant` must hold for every variant (not just one). Outcomes come from the run's deliveries (every status in a delivery's history; a recipient counts once across channels) and, for `goal_rate`/`revenue_per_recipient`, one analytics query: first goal event within `within_ms` of the slot, revenue from the goal events' property path or `revenue_events` reporting amounts in that same per-recipient window; the goal's KEX `where` is not applied there. Probability to be best integrates the Beta (rates) or normal (revenue) posteriors numerically (2 000 Simpson steps); guardrails compare each variant with the control the same way (`bounce_rate` per sent, the others per delivered). `manual` waits in `waiting_for_winner` (logged; notification routes are #420's webhook events). `winner_reason` gains `reused` for a recurring run that reuses the winner (its config becomes mode `off` with the winner only, holdout kept).
- **Ops.** `broadcasts.get/update/duplicate/preview/send_test/pause/resume/select_winner/runs/recipients`; `resume`, `select_winner` (and `schedule`) always confirm for agents and MCP. `update` turns a one-send shortcut into a `send_broadcast` graph; `duplicate` drops the schedule; `preview`/`send_test` render the draft's variant (in-app content has none); `recipients` lists deliveries per recipient (statuses, no addresses, so `messaging:read` alone; §8's `pii:read` applies once addresses are shown). Scripts reach these Ops through the bridge only once broadcasts join it (as #118's).

## 8. Ops (broadcasts)

Extends the plan/g rows of 05 §16 (`broadcasts.create`, `.schedule`, `.cancel`, `.list`).

| Op | Permission | Confirm (agent/MCP) | What |
|---|---|---|---|
| `broadcasts.get`, `broadcasts.runs`, `broadcasts.stats` | `messaging:read` | — | the definition, runs, §6 measures (`run`, `group_by: variant\|channel\|link`, `series`) |
| `broadcasts.update`, `broadcasts.duplicate` | `messaging:write` | — | the `broadcast` block of the draft |
| `broadcasts.estimate` | `messaging:read` | — | §4.3 |
| `broadcasts.preview`, `broadcasts.send_test` | `messaging:write` | — | render a variant for a chosen user; test send to the member only (05 §11.5) |
| `broadcasts.pause`, `broadcasts.resume` | `messaging:send` | resume: always | §7.2 |
| `broadcasts.select_winner` | `messaging:send` | always | manual winner (§5.2) |
| `broadcasts.recipients` | `messaging:read` (+ `pii:read` for addresses) | — | a run's recipients with phase, variant, slot and their delivery status, paged |
| `broadcasts.export_stats` | `messaging:read` | — | CSV/XLSX through the export engine (15 §6) |
| `audience_lists.list`, `.get`, `.members` | `messaging:read` (`members` raw identifiers: `pii:read`) | — | §4.2 |
| `audience_lists.create`, `.update`, `.upload`, `.refresh`, `.delete`, `.unmatched` | `messaging:write` (`unmatched`: + `pii:read`) | upload with `create_profiles`: always | §4.2 |

Scripts reach these through the `journeys`/`messaging` capabilities of plan/g (`messaging:send` for schedule, pause, resume and winner picks).

# Part B — Marketing analytics: ad spend and ROAS (G, feature 8)

This moves the spend and ROAS half of Later #130 / OD-52 into G. Ad audience sync (05 §14.3) stays Later #130.

## 9. Spend sources

### 9.1 Model

`ad_spend_sources` (`ads_`, app DB, env level): `kind` (`integration` | `upload` | `sheet` | `object_store` | `table` | `script`), `integration_id` (for API kinds), `platform` (`google_ads`, `meta_ads`, `linkedin_ads`, or a free label such as `tiktok_ads` for the other kinds), accounts (ids chosen from the install), `level` (`campaign` default | `ad_group` | `ad`), `restatement_days` (default 7, max 28), `schedule` (API, object store and table: every 6 h by default, ≥ 1 h), `api_version` (API kinds, §9.9), `conversions` (platform-reported conversion settings, §9.8), `column_map` (upload, sheet, object store and table kinds, §9.6), `file` (object store: provider, bucket, prefix, glob, format, pick), `table` (table kind), `template` (script sources made from the pack, §9.7), `script_state` (≤ 16 KiB JSON a script source keeps between runs, encrypted with `Ket.Storage.Encrypted`, never returned in clear by `get`), mapping defaults (§10.2), status, last sync, freshness. All spend lands in the `ad_spend` table (§23.1), one row per source, day and object, replaced by `version`.

As built (Milestone G, #422): `Ket.AdSpend` with `ad_spend_sources` (`ads_`) and its own run table `ad_spend_runs` (`isr_` ids; kind `sync`, `backfill`, `upload`, `repin` or `recompute_fx`; params, stats, cursor, error, job id), because #243's import framework is not built yet: the runs and cursors move there when it lands. `schedule` is `schedule_hours` (1 to 168, default 6) with `next_sync_at`; a 15-minute cron (`Ket.AdSpend.Jobs.Schedule`) starts due `integration` and `sheet` syncs on the `ad_spend` queue, and a daily job (`Jobs.Daily`) refreshes tokens, checks versions and drops runs older than 90 days. `status` is `new`, `ok`, `degraded` or `failing` (3 failed syncs in a row) with `status_reason`, `failures` and `last_error`. `script_state` is a `Ket.Vault` envelope (AAD `ad_spend_sources:script_state:<id>`, ≤ 16 KiB of JSON), not an object in `Ket.Storage`. Kinds `object_store` and `table` landed with #542 (§9.6). `platform` defaults to the install's kind, else the column map's preset, else `other`.

### 9.2 API kinds (on `Ket.Integrations`, capability `ad_spend`)

The owner registers its own developer apps (self-host): Ket stores the OAuth client and refresh tokens in the vault (12 §2.2) and never ships shared app credentials.

| Kind | Auth | Spend call | Notes |
|---|---|---|---|
| `google_ads` | OAuth 2.0 (scope `https://www.googleapis.com/auth/adwords`) + the `developer-token` header, `login-customer-id` for manager accounts | `POST https://googleads.googleapis.com/v{N}/customers/{customer_id}/googleAds:searchStream` with GAQL `SELECT segments.date, campaign.id, campaign.name, ad_group.id, ad_group.name, metrics.cost_micros, metrics.impressions, metrics.clicks, metrics.conversions, metrics.conversions_value, customer.currency_code, customer.time_zone FROM ad_group WHERE segments.date BETWEEN … ` **[verify the current API version N and its sunset date; versions sunset about yearly]** | cost already in micros of the account currency; dates in the account time zone; manager accounts list their clients through `customer_client` **[verify]** |
| `meta_ads` | **OAuth** with the owner's Meta app (Facebook Login dialog `https://www.facebook.com/v{N}/dialog/oauth`, scope `ads_read`): the code is exchanged for a short-lived user token, then for a long-lived one (`GET /v{N}/oauth/access_token?grant_type=fb_exchange_token`, about 60 days **[verify lifetime]**), refreshed by the same exchange by a daily job in the last 7 days of its life; a failed refresh turns the install `degraded` and notifies, and a lapsed token needs a reconnect. A pasted system-user token (no expiry **[verify]**) or long-lived user token stays the alternative | `GET https://graph.facebook.com/v{N}/act_{ad_account_id}/insights?level=campaign\|adset\|ad&fields=campaign_id,campaign_name,adset_id,adset_name,ad_id,spend,impressions,clicks,actions,action_values,account_currency&time_increment=1&time_range={"since":…,"until":…}`; ranges > 30 days as async report runs (`POST …/insights` → `report_run_id`, poll `async_status`, read `…/{report_run_id}/insights`) **[verify version N and async thresholds]** | `spend` is a decimal string in the account currency; paging by `paging.cursors.after`; rate-limit headers `X-Business-Use-Case-Usage` honoured **[verify header name]** |
| `linkedin_ads` | OAuth 2.0 (scopes `r_ads`, `r_ads_reporting`) | `GET https://api.linkedin.com/rest/adAnalytics?q=analytics&pivot=CAMPAIGN|CREATIVE&timeGranularity=DAILY&dateRange=(start:(year:…,month:…,day:…),end:(…))&accounts=List(urn%3Ali%3AsponsoredAccount%3A{id})&fields=dateRange,pivotValues,costInLocalCurrency,impressions,clicks,externalWebsiteConversions` with headers `LinkedIn-Version: YYYYMM` and `X-Restli-Protocol-Version: 2.0.0`; names and each campaign's `campaignGroup` URN from `GET /rest/adAccounts/{id}/adCampaigns?q=search`, group names from `GET /rest/adAccounts/{id}/adCampaignGroups?q=search` **[verify the version header value, the per-response element cap and both search finders]**; conversion value from `conversionValueInLocalCurrency` **[verify field]** | refresh tokens expire (about a year) **[verify]**: the install turns `degraded` 14 days before and notifies. **Levels:** LinkedIn's campaign group is Ket's `campaign`, its campaign is `ad_group` and its creative is `ad` (as PostHog maps them); the sync pivots on `CAMPAIGN` (or `CREATIVE` at level `ad`) and fills `campaign_id`/`campaign_name` from the group, so campaign-level spend sums the group's campaigns |

Each kind implements `test/2` (lists accessible accounts), `health/2` and `sync/3` (one run per source: the window `[last_synced_day − restatement_days, today]` in the account's time zone, so restated spend and late conversions replace earlier rows). Backfill (`ad_spend_sources.backfill`, ≤ 37 months for Google **[verify]**, ≤ 37 months for Meta **[verify]**, ≤ 2 years for LinkedIn **[verify]**) runs month windows through `isr_` runs with resume. Platform-reported conversions and values are stored for comparison (§9.8); Ket's own attribution decides the ROAS (§10), and the reported numbers sit next to it.

As built (Milestone G, #422): the kinds live in `Ket.Integrations.Kinds.AdSpend.{Google, Meta, LinkedIn}` with the behaviour `Ket.Integrations.AdSpend` (`accounts/2`, also `test/2`; `fetch/3` per account and window; optional `oauth_url/3`, `oauth_exchange/3`, `refresh/2`); the sync itself is `Ket.AdSpend.Sync` (one run per source, every account fetched before anything is written, the whole window replaced), not a kind `sync/3`. The owner-app OAuth is two new Ops, `integrations.oauth_start` (the vendor's consent URL and a signed 15-minute `state`) and `integrations.oauth_finish` (exchanges the code; tokens merged into the install's vault credentials, the token expiry in its cursor). The daily refresh renews Meta's long-lived token in its last 7 days and warns 14 days before a LinkedIn refresh token lapses; a failure turns the install `degraded` and sends the org webhook `ad_spend.token_refresh_failed`. Google's GAQL reads `FROM campaign`, `ad_group` or `ad_group_ad` by level, and a batch carrying `error` fails the fetch. LinkedIn splits a window whose answer reaches the element cap (15 000, config `linkedin_cap`) in halves; a capped single day is an error. Proven against `Ket.Test.FakeAds` (hand-built from the vendors' docs). **Kept [verify]** (no live vendor call in the build, fakes only): Google's version and sunset, `customer_client` for manager accounts; Meta's token lifetime, system-user expiry, async threshold and the `X-Business-Use-Case-Usage` header name; LinkedIn's version value, element cap, both search finders, `conversionValueInLocalCurrency` and the refresh-token lifetime; the backfill limits (37, 37 and 24 months as written). Each is one constant or one fixture to change when checked.

### 9.3 Uploads and sheets

- **Upload** (`ad_spend.upload`): CSV or XLSX, ≤ 50 MiB. Required columns `date` and `spend` (plus `currency` or a source default); optional `platform`, `account_id`, `campaign_id`, `campaign_name`, `ad_group_id`, `ad_group_name`, `ad_id`, `impressions`, `clicks`, `utm_source`, `utm_medium`, `utm_campaign`. A column mapping step with presets for the platforms' own export formats (Google Ads, Meta Ads Manager, LinkedIn Campaign Manager, TikTok Ads, Microsoft Ads, Reddit Ads CSV exports **[verify current export headers]**). Rows replace earlier rows of the same source for the dates in the file (`replace_dates: true`, default) or add to them.
- **Sheet** (`kind = 'sheet'`): a Google Sheets "publish to web" CSV URL or any HTTPS CSV/XLSX URL, fetched on the source's schedule with the same mapping; ETag/Last-Modified skip unchanged files.
- Both use the column map of §9.6 (columns or constants) and its test-mapping preview before the first import.

As built (Milestone G, #422): `ad_spend.upload` takes the file base64 in JSON (≤ 50 MiB) and the source's or a given `column_map`; `replace_dates` (default true) replaces the source's rows of the file's dates. Presets (`ad_spend_sources.presets`): `google_ads`, `meta_ads`, `linkedin_ads`, `tiktok_ads`, `microsoft_ads`, `reddit_ads`; a header ending in `*` matches by prefix (`Amount spent (EUR)`), the header row is found in the first 20 rows and `Total` rows are skipped. The preset headers stay **[verify]** (no fresh exports; fixtures hand-built). A sheet sync is a conditional GET (ETag, Last-Modified) and also skips a body with the same SHA-256. `test_mapping` is not built (#542).

### 9.4 Script sources

`kind = 'script'` names a script and job; the job (a cron of 18, #367, e.g. `jobs.job("tiktokSpend").cron("0 */6 * * *")`) fetches any platform and writes rows with `utils.adSpend.upsert(source, rows)` (bridge Op `ad_spend.upsert`, capability `adSpend: "write"`), which validates rows, converts currency and replaces by `(source, date, campaign_id, ad_group_id, ad_id)`. `utils.adSpend.query` reads spend aggregates (`adSpend: "read"`). This is the path for TikTok, Microsoft, Reddit, X, Snapchat, Pinterest and anything else (owner: no more API kinds); §9.7 ships ready-made scripts for those six. `utils.adSpend.state(source)` reads and `utils.adSpend.setState(source, value)` writes the source's `script_state` (bridge Ops `ad_spend_sources.get_state`/`.set_state`), for cursors and rotated refresh tokens.

As built (Milestone G, #422): #367's `jobs.job(...)` is not built, so a script source names a `schedules.cron` job of the script (`Ket.Scripts.Schedules`); `ad_spend_sources.sync` on it runs the job now (`Schedules.run_now/3`). The script capability is `adSpend: "read" | "write"` (granting `ad_spend:read` / `ad_spend:write`); bridge ops `ad_spend.upsert`, `ad_spend.query`, `ad_spend_sources.get_state` and `.set_state`. `utils.adSpend` has `upsert`, `query`, `state` and `setState` (camelCase rows sent snake_case); `upsert` without `replaceDates` adds (replacing same-key rows only).

### 9.5 Currency and time zone

Every row keeps the account currency (`spend_micros`) and the env reporting currency (`spend_reporting_micros`) converted with the env's static FX table (02 §7.8) at import; changing the FX table offers "Recompute spend" (`ad_spend.recompute_fx`). Dates are the platform's reporting days in the account time zone; reports in another zone show a note when they mix zones (no hourly reallocation).

### 9.6 Object-store and table sources, column maps and test mapping (R-41b)

- **Object store** (`kind = 'object_store'`): files in S3, R2, GCS or Azure Blob. `file` = `{provider: "s3" | "r2" | "gcs" | "azure", endpoint?, region?, bucket, prefix, glob (default `*`), format: "csv" | "xlsx" | "json" | "ndjson", pick: "latest" | "all"}`; credentials (access key and secret, GCS HMAC keys, Azure account name and key) live in the vault under the source, as the export destinations of 02 §12.1 keep theirs. S3, R2 and GCS (S3 interop with HMAC keys) use `Ket.ObjectStore.S3` (13 §6.2, #252); Azure uses List Blobs and Get Blob with Shared Key **[verify the current `x-ms-version`]**. Each scheduled run lists the prefix, skips files whose ETag it already imported (kept in the source's run cursor), and imports new or changed files (`latest`: the newest matching file replaces the source's dates; `all`: every new file, each replacing the dates it holds). Files ≤ 200 MiB each.
- **Analytics table** (`kind = 'table'`): a table or view on the env's analytics backend that the SQL editor can read (`sql_exposed`, an imported or ELT table, or a view the owner made), so spend that already sits in the warehouse needs no copy step outside Ket. Each run is one `Ket.Query` template per dialect, `INSERT INTO ad_spend SELECT <mapped expressions> FROM <table> WHERE <date> BETWEEN …` over `[last_synced_day − restatement_days, today]` (the first run reads every row), with the env scope enforced as in the SQL editor (02, OD-42).
- **Column map** (`column_map`, shared by upload, sheet, object store and table): each `ad_spend` field (required `date`, `spend` and `campaign_name` or `campaign_id`; optional `currency`, `platform`, `account_id`, `campaign_id`, `ad_group_id`, `ad_group_name`, `ad_id`, `impressions`, `clicks`, `platform_conversions`, `platform_conversion_value`, `utm_source`, `utm_medium`, `utm_campaign`, `utm_content`, `utm_term`) maps to `{column: "<name>"}`, `{const: "<value>"}` (for example `currency` `USD`, `platform` `tiktok_ads`) or, for table sources only, `{expr: "<SQL>"}` (an expression in the SQL editor's dialect, validated by `Ket.Query` like a custom insight). File formats parse numbers with a per-map `decimal` (`.` or `,`) and dates with `date_format` (ISO by default). The upload presets of §9.3 are column maps.
- **Test mapping** (`ad_spend_sources.test_mapping`): runs the map against an uploaded file, the sheet URL, the newest object-store file or the table without writing: row count, the first 20 normalized rows, per-field errors with counts and samples, date range, currencies found, and the spend total per currency. The source form runs it on every map change and saving is blocked while a required field has errors.

As built (Milestone G, #542): `Ket.AdSpend.Bucket` (object stores), `Ket.AdSpend.Table` (tables) and `Ket.AdSpend.MappingPreview` (the preview). Object store: `file` takes `provider`, `bucket` (the Azure container), `prefix`, `glob` (below the prefix: `*` not across `/`, `**` anything, `?` one character; default `*`), `format` (default by extension, then sniffed), `pick` and the optional `endpoint`, `region` and R2 `account_id`; GCS uses `https://storage.googleapis.com` with region `auto`. Credentials are a Ket.Vault envelope in the new column `credentials_enc` (AAD `ad_spend_sources:credentials:<id>`, `has_credentials` in the view), required on create and replaced when given. `cursor.etags` maps key to ETag of the files imported (pruned to the keys still listed) and is saved after each file, so a failed `all` run resumes; files over 200 MiB are skipped and listed in the run's `too_large`; a run with nothing new still counts as a successful sync (freshness). Azure uses `x-ms-version` 2021-08-06 (**[verify]**) and `Ket.ObjectStore.Azure` (List Blobs with `NextMarker`, Get Blob), signed by `Ket.Pipelines.Sign.azure/4`, which now canonicalizes the query lines. JSON files are an array of objects or an object holding one under `data`, `rows`, `items`, `results` or `records`; nested objects flatten to dotted columns (`metrics.spend`). Table: `table` is `{table: name}` (`name` or `database.name`, plain identifiers, also a saved SQL view of the project); `{column}` values are plain identifiers, `{expr}` (≤ 1000 bytes) is refused with `;`, comments or unbalanced parentheses or quotes, and constants are applied after the query. The statement runs through `Ket.Insights.SQL.download/3` as the env's SQL user (the editor's env scope), and the rows come back through `Ket.AdSpend.Rows` (FX, merge by key) and `Store.write/4` instead of a server-side `INSERT … SELECT`, so FX and the replace by `version` stay one code path; shortcut: at most 99 999 rows per run (the editor's download cap), a larger window fails with a hint to aggregate in a view. Creating, updating or testing a table source needs `sql:read` and `pii:read` too (it copies raw values, like the editor). `test_mapping` reads a table's last 90 days and takes either `source` (a saved source, overridden by what is given) or `kind` with its settings for an unsaved one; `blocking` is true while `date`, `spend`, the campaign or `currency` has errors or the map cannot read the input. The column-map editor is the component `ColumnMapEditor` (`apps/web/src/components/ad-spend/`); it mounts on `/attribution/spend/sources` with the sources page.

### 9.7 Script source pack (R-41b)

Ready-made script sources for six platforms, so none of them needs an API kind. The dashboard's "Add source → From template" writes `scripts/ad-spend/<platform>.ts` into the project repo through the script editor's save path, creates the `script` source (`template` set) and asks for the secrets the template's header names (`secrets.<NAME>`, project secrets). Each template declares `capabilities({ adSpend: "write", net: [...] })` with the platform hosts, runs as a cron job every 6 h, reads `[last day − restatement_days, today]`, pages and retries with backoff, converts the platform's money units to major units, writes with `utils.adSpend.upsert` (spend, impressions, clicks, platform conversions and value) and keeps cursors and rotated refresh tokens in `utils.adSpend.setState`. Templates are plain scripts the owner may edit; a newer Ket version shows "template updated" with a diff and never overwrites an edited copy.

| Template | Auth (owner's own app or token) | Report call (pinned version) |
|---|---|---|
| `tiktok_ads` | long-lived advertiser access token (`Access-Token` header) | Business API **v2.0** (PostHog's default; v1.3 the fallback) `GET https://business-api.tiktok.com/open_api/{version}/report/integrated/get/` (`report_type=BASIC`, `data_level=AUCTION_CAMPAIGN`, `dimensions=["campaign_id","stat_time_day"]`), ≤ 29-day windows **[verify version path and window]** |
| `microsoft_ads` | OAuth 2.0 refresh token (Microsoft identity platform, scope `https://ads.microsoft.com/msads.manage offline_access`) + `DeveloperToken` | Reporting API **v13**: `SubmitGenerateReport` with `CampaignPerformanceReportRequest` (daily, `TimePeriod`, `Spend`, `Impressions`, `Clicks`, `Conversions`, `Revenue`, `CurrencyCode`), poll `PollGenerateReport`, download the CSV zip **[verify REST vs SOAP endpoint]** |
| `reddit_ads` | OAuth 2.0 refresh token (`duration=permanent`, scopes `adsread`) | Ads API **v3** reports (`POST https://ads-api.reddit.com/api/v3/ad_accounts/{id}/reports`, `fields` spend, impressions, clicks, `breakdowns` date and campaign); spend in micros **[verify]** |
| `snapchat_ads` | OAuth 2.0 refresh token (scope `snapchat-marketing-api`) | Marketing API **v1** `GET https://adsapi.snapchat.com/v1/campaigns/{id}/stats?granularity=DAY&fields=spend,impressions,swipes` per campaign, ≤ 31-day windows; spend in micros **[verify]** |
| `pinterest_ads` | OAuth 2.0 refresh token (scopes `ads:read,user_accounts:read`); refresh tokens rotate **[verify]** | API **v5** `GET https://api.pinterest.com/v5/ad_accounts/{id}/campaigns/analytics` (`granularity=DAY`, `columns=SPEND_IN_MICRO_DOLLAR,IMPRESSION_1,CLICKTHROUGH_1,TOTAL_CONVERSIONS`), ≤ 90-day ranges **[verify]** |
| `x_ads` | OAuth 1.0a user context (consumer key and secret, access token and secret; the app needs Ads API access) | Ads API **v12** `GET https://ads-api.x.com/12/stats/accounts/{id}` (`entity=CAMPAIGN`, `granularity=DAY`, `metric_groups=BILLING,ENGAGEMENT`), ≤ 7-day windows synchronous; `billed_charge_local_micro` **[verify version and window]** |

As built (Milestone G, #543): the templates are `server/priv/ad_spend/templates/<id>.ts` (`Ket.AdSpend.Templates`), each with the shared helpers of `_common.ts` inlined, so the repo copy is one self-contained script. A header names the metadata (`@version`, `@title`, `@api`, `@secrets`, `@hosts`, `@config`). Each goes to **`scripts/ad-spend-<platform>/index.ts`** (slug `ad-spend-<platform>`), not `scripts/ad-spend/<platform>.ts`: a `scripts/<slug>/` directory is one script (03 §21), so one file per platform in a shared directory would be one script with one entry. The job is `schedules.cron("adSpend", "<m> */6 * * *")` (#367's `jobs.job` is not built), the source name is the template id (`SOURCE`), and the account ids are secrets too (`<PLATFORM>_ACCOUNT_IDS`, TikTok `TIKTOK_ADS_ADVERTISER_IDS`), so the form asks for one list. There is no `net` capability in 03 §9.4: templates declare `capabilities({ adSpend: "write" })` and list their hosts in `@hosts` (shown in the dialog; the project egress policy still applies). Optional config vars: `<PLATFORM>_API_BASE` (and `_AUTH_BASE`/`_LOGIN_BASE`) for a proxy, `AD_SPEND_RESTATEMENT_DAYS` (7), `AD_SPEND_FIRST_RUN_DAYS` (30), `AD_SPEND_BACKOFF_MS` (1000). The state keeps `lastDay` and a rotated `refreshToken` (saved as soon as it rotates); every run writes with `replaceDates: true`, a day never split across calls. Microsoft uses the Reporting v13 REST endpoints (`/Reporting/v13/GenerateReport/Submit` and `/Poll`) and reads the zipped CSV with `DecompressionStream("deflate-raw")`. `ad_spend_sources.templates` lists the pack with the repo copy's status on the env branch (`missing`, `current`, `update_available` when it is byte for byte an older shipped version, listed in `@history`; `edited` otherwise, never overwritten), the secrets set in the env and the source made from it; `ad_spend_sources.create` takes `template`. The dashboard (`/attribution/spend/sources`, "Add source → From template") commits with `git_commits.create` on `env/<env>`, sets the typed secrets and creates the source. Proven by `template_scripts_test.exs` on workerd against `Ket.Test.FakeAdsPack` (routes of `FakeAds`). **Kept [verify]** (no live vendor calls): TikTok's version path (v2.0 per the PostHog pin; v1.3 through `TIKTOK_ADS_API_VERSION`), its `currency` attribute and `total_complete_payment_rate` as the value; Microsoft's REST paths; Reddit's field names `CONVERSION_PURCHASE_CLICKS`/`_TOTAL_VALUE` and window; Snapchat's UTC day boundaries (the API wants the account's time zone); Pinterest's `TOTAL_CONVERSIONS_VALUE_IN_MICRO_DOLLAR`; X's v12 path and `WEB_CONVERSION` `conversion_purchases`. Each is one constant in its template.

### 9.8 Platform-reported conversions (R-41b)

Every source stores the platform's own conversions and their value (`platform_conversions`, `platform_conversion_value_micros` and the reporting-currency `platform_conversion_value_reporting_micros`, §23.1); scripts and maps fill them when the platform has them. `conversions` on the source chooses which:

- **Meta:** `action_types` (default: the purchase family, the first present of `omni_purchase`, `purchase`, `offsite_conversion.fb_pixel_purchase`, so pixel and Conversions API events are not counted twice, as PostHog prefers omni types **[verify the omni type names]**; any action types may be listed, each counted once per row in list order), `action_attribution_windows` (default `["7d_click", "1d_view"]`) and `use_unified_attribution_setting` (default `true`, which reports by each ad set's own window) **[verify parameter names]**.
- **Google:** `metric`: `conversions` (primary conversion actions, default) or `all_conversions`, with the matching `*_value` field; optional `conversion_actions` (resource names) through `segments.conversion_action` **[verify]**.
- **LinkedIn:** `externalWebsiteConversions` and `conversionValueInLocalCurrency`; optional `conversion_ids` to keep only some conversion rules **[verify]**.

`ad_spend.report` shows them as **Reported conversions**, **Reported value**, **Reported ROAS** (`reported value / spend`) and **Reported cost per conversion** next to Ket's own columns, each marked with a "Platform" badge; Ket's attributed numbers stay the default and carry a "Ket" badge. A reported number never feeds Ket's ROAS.

As built (Milestone G, #422): Meta's purchase family and listed `action_types` as written (golden `meta_action_types`), with `action_attribution_windows` and `use_unified_attribution_setting` sent as query parameters; Google's `metric` and `conversion_actions` (a second query segmented by `segments.conversion_action`). LinkedIn's `conversion_ids` is accepted and stored but not applied yet: filtering by rule needs the `CONVERSION` pivot, a second call per window, left for when the pivot is checked. **Kept [verify]** for the same reason as §9.2: the omni type names, Meta's parameter names, Google's `segments.conversion_action` and LinkedIn's `conversion_ids`.

### 9.9 Pinned API versions (R-41b)

Each API kind holds its versions as data (`Ket.Integrations.AdSpend.Versions`): `supported`, `default` and `deprecated` with sunset dates. A source keeps its `api_version` (the kind's default at creation). Values at plan time, from the PostHog source pins of 2026-12-04, each **[verify against the vendor's schedule]** before #422 lands:

| Kind | Supported | Default | Sunset known |
|---|---|---|---|
| `google_ads` | v23, v24, v25 | v25 | v23 on 2027-02-01 |
| `meta_ads` (Graph API) | v25.0, v26.0 | v26.0 | v25.0 on 2028-07-29 |
| `linkedin_ads` (`LinkedIn-Version`) | 202606 … 202610 | 202610 | each monthly version about a year after release |

30 days before a pinned version's sunset the source turns `degraded` with "API version vN ends on <date>", the webhook event `ad_spend.api_version_sunsetting` fires and the readiness checklist (§10.6) offers "Repin to vM" (`ad_spend_sources.repin`, which runs `test/2` on the new version first and keeps the old pin when it fails). A Ket release that drops a version repins the sources still on it to the new default in its migration and records that in the source's run log. Fixtures are recorded per supported version.

As built (Milestone G, #422): `Ket.Integrations.AdSpend.Versions` holds the table above (no `deprecated` list: a version absent from `supported` is dropped; LinkedIn sunsets are derived as the same month a year later unless listed). The daily job, not a migration, moves sources off a dropped version (a `repin` run by `system` with reason `dropped`), so a release only edits the table; `config :ket, Ket.Integrations.AdSpend.Versions` overrides it (tests pin fixture sunsets). A sunsetting pin degrades the source once per version (`cursor.sunset_warned`) and fires `ad_spend.api_version_sunsetting` and `ad_spend.source_degraded`. `ad_spend_sources.versions` lists them. All three rows stay **[verify]**: the pins are PostHog's of 2026-12-04 and were not re-checked against the vendors (no live calls).

## 10. Join with attribution

### 10.1 Report

`ad_spend.report` (permission `ad_spend:read` + `insights:read`): input = date range, compare period (previous or custom), attribution model (`first_touch`, `last_touch`, `last_non_direct` of 05 §13.2, and `linear`, `time_decay`, `position_based` of §10.5), lookback (1–180 days, default 30), **goals** (1–10, §10.4; default the env's saved goals), `group_by` (`channel` | `channel_source` | `platform` | `source` | `campaign` | `ad_group` | `ad` | `utm_medium` | `utm_content` | `utm_term`), `split_by` for the series (`none` | `platform` | `campaign`: the top 10 by spend and "Other"), `filter_test_accounts` (default the env's test-account setting, 02 and 15; on, conversions and touchpoints of test accounts are left out), `include_unpaid` (default `true`), filters. Output rows:

As built (Milestone G, #423): `Ket.AdSpend.Report` with the statements in `Ket.Query.AdSpend` (one `Ket.Query` set on ClickHouse, DuckDB and Doris, SQL goldens per model and backend). The SQL returns three small tables: spend grouped by campaign, ad group, ad and day (`FINAL` on CH, the soft-delete subquery on Doris); the range's session touches grouped by their UTM values and click id; and each goal's conversions with the touch the model credits. The `FULL OUTER JOIN` happens in Elixir, because the mapping of §10.2 is evaluated there. Each table has a cap of 50 000 rows, and the touches a cap of 10 000; `truncated` is set when a cap is hit. Models are `first_touch`, `last_touch` and `last_non_direct`; the §10.5 models come with #540. `interval` is `day` or `week`. Without goals in the input or the settings, the report is refused with `no_goals`. `coverage` (mapped spend / spend) and `coverage_target` come with every report. `kpis` and `currency` (the env's reporting currency) also come with it, so the page draws the KPI strip from one call.

| Column | Meaning |
|---|---|
| `spend` | Σ `spend_reporting_micros` of the mapped spend rows |
| `goals.<key>.conversions` | per goal: Σ attributed credit (05 §13.2, §10.5) of conversions whose credited touchpoint maps to the row |
| `goals.<key>.cost_per_conversion` | per goal: `spend / conversions` (null when 0 conversions) |
| `revenue` | Σ credit × conversion revenue of the goal flagged `revenue` (null when no goal is) |
| `roas` | `revenue / spend` (null when no spend or no revenue goal) |
| `cost_per_customer` | `spend / conversions` of the goal flagged `customer` (null when none) |
| `reported_conversions`, `reported_value`, `reported_roas`, `reported_cost_per_conversion` | platform numbers (§9.8), badged "Platform" |
| `impressions`, `clicks` | raw platform columns, shown, not analysed (§1) |

plus a total row and an **Unattributed spend** row (spend whose mapping matches no touchpoint) and an **Unpaid conversions** row (conversions credited to channels without spend; hidden when `include_unpaid` is false). Each value carries its compare-period value and delta. Series by day or week for spend, each goal's conversions and cost per conversion, revenue, ROAS and cost per customer, split by `split_by`. Levels where one side has no key show "—" for the other side, never a wrong number: at `ad_group` and `ad` conversions map only through the id rules of §10.2 (`utm_term` = ad group id, `utm_content` = ad id from the tracking templates), else the rows are spend only; at `utm_medium`, `utm_content` and `utm_term` spend joins only when its rows carry that UTM value (uploads, tables and scripts), else the rows are conversions only. The query is a `Ket.Query` template on all three backends: the 05 §13.2 attribution subquery grouped by the mapped key, `FULL OUTER JOIN` with `ad_spend` grouped by the same key (`FINAL` on CH; Doris unique-key reads; DuckDB plain).

### 10.2 Mapping spend to touchpoints

A touchpoint's paid identity comes from its session: click id (`gclid`/`gbraid`/`wbraid` → `google_ads`, `fbclid` → `meta_ads` (paid only with a paid medium, below), `li_fat_id` → `linkedin_ads`, `msclkid`, `ttclid` and others → their platform labels), `utm_source`/`utm_medium`, `utm_campaign`, `utm_id`, `utm_content`, `utm_term` (02 §3.3, `Ket.Query.Channels`). **Platform of a touchpoint**: a click id, else `utm_source` through the env's **source aliases** (§10.7: editable lists per platform, case-insensitive, a value belongs to one platform only). `fbclid` counts as `meta_ads` paid traffic only when the session's `utm_medium` is paid (the `Ket.Query.Channels` paid-medium rule: `cpc`, `ppc`, `paid*`, `retargeting` and the like); Meta adds `fbclid` to organic links too, so a bare `fbclid` stays organic social. The other click ids count as paid on their own.

Spend rows map in this order (first match wins), evaluated at query time so changes never need a backfill:

1. **Manual maps** (`ad_campaign_maps`, `acm_`): a spend selector (source, platform, campaign id or name pattern) → a touchpoint selector (`utm_source`, `utm_medium`, `utm_campaign` values or patterns, `utm_id`).
2. **Id match**: `utm_id` equals the platform campaign id (the documented ValueTrack/URL-parameter setup: `{campaignid}` on Google, `{{campaign.id}}` on Meta **[verify macro names]**); at the `ad_group` and `ad` levels `utm_term` equals the ad group id (`{adgroupid}`, `{{adset.id}}`) and `utm_content` the ad id (`{creative}`, `{{ad.id}}`) **[verify macro names]**. A LinkedIn `utm_id` may carry the campaign group id or the campaign id; the latter maps to its group.
3. **Name match**: normalized `utm_campaign` (lowercased, trimmed, spaces/underscores/dashes folded) equals the normalized campaign name.
4. **Platform fallback**: the touchpoint platform (above) equals the spend platform → the row's channel-level total (counted under the platform, campaign "(other)").

`ad_campaign_maps.suggest` proposes maps for unmapped spend from the top unmatched `utm_campaign` values by string similarity; `ad_campaign_maps.preview` shows what a map would match before saving. The setup guide (docs) gives the tracking templates per platform so ids match without manual maps.

As built (Milestone G, #423): `Ket.AdSpend.Mapping` gives every spend row and touch an **identity**: `{map, acm_id}`, `{campaign, platform, id or name:<name>}` or `{other, platform}`. The rules run in the order above, and a spend row joins the touches that share its identity. When no touch has a campaign's identity, its spend falls back to the platform's "(other)" row if a touch fell back to that platform; otherwise the spend is Unattributed. Selectors take `*` globs and ignore case, and maps match oldest first. Ingest now captures `utm_id` as `properties.$utm_id`, next to the click ids (`Ket.Ingest.Enrich`). `fbclid` follows the paid-medium rule of `Ket.Query.Channels`; `twclid` maps to `x_ads`. `suggest` ranks the range's unmatched `utm_campaign` values by name similarity per unmapped campaign. `preview` lists the spend campaigns and touches a draft map would match. Both return the reporting `currency`.

### 10.3 Where ROAS appears

- `/attribution/spend` (§27): the readiness checklist (§10.6), the KPI strip (the env's `kpis`, §10.7, editable in place: pick and order up to 6, each with its compare delta), the table of §10.1 with group-by tabs, goal columns, the Ket/Platform badges and column presets (Default, Goals, Platform-reported, Custom), series charts with the split, the Unattributed row with "Map…" actions.
- `campaigns.report` (05 §13.3) gains the spend, cost per conversion and ROAS columns when the env has spend.
- Insight source `ad_spend` (raw spend by day and dimension) and a "ROAS" tile kind on dashboards; `insights.frame` serves both to Grafana.
- Scripts: `utils.adSpend.report(input)`, `utils.adSpend.diagnose()` (`adSpend: "read"`, `insights: "read"`).

As built (Milestone G, #423):

- `campaigns.report` rows gain `spend`, `cost_per_conversion` and `roas` when the env has spend. A campaign's spend sits on its first row (by normalized name), so it is not counted once per channel.
- The insight source is the saved-insight kind `ad_spend`: `{group_by, sources, range, viz}` over `ad_spend.query`, run by `insights.run`, and dashboard tiles call `ad_spend.query` over the window's days.
- The ROAS tile is the view widget `ad_spend.roas` in the new `marketing` area. It shows spend by channel, platform, source or campaign with ROAS, through `ad_spend.report`.
- **`insights.frame` skipped:** #239 (Grafana frames) is Milestone H, so the frames of both arrive with it.
- `utils.adSpend.report` is a bridge Op. `diagnose` comes with #544 (built: `utils.adSpend.diagnose` and `utils.adSpend.audit`, bridge Ops).

### 10.4 Goals (R-41b)

A report takes 1–10 goals; each becomes a column pair (conversions, cost per conversion). A goal is `{key, name, kind, …, revenue?: true, customer?: true}`:

- `kind: "event"`: an event (or `$any`) with a KEX `where`, counting `total` conversions or `unique` users (first conversion per user in the range);
- `kind: "saved"`: a saved goal or action by key (05 §13.2, and the L actions of R-42 once they land);
- `kind: "table"`: rows of an analytics table or view (`sql_exposed`; imported, ELT or the owner's own) with a column map: `timestamp` (required), `user_id` or `distinct_id` (optional), `utm_source`, `utm_medium`, `utm_campaign`, `utm_content`, `utm_term` (optional), `value` and `currency` (optional), and a SQL `where`. Rows with a mapped person are attributed like events through that person's touchpoints; rows without one use their own UTM columns as their only touchpoint (full credit under every model), so CRM deals or offline orders with UTM columns still join.

At most one goal has `revenue: true` (ROAS; its value comes from `value`, an event property, or the `revenue` table's net revenue of the converting user in the conversion's window, as before) and at most one has `customer: true` (cost per customer; conversions counted `unique`). Goal values in another currency convert with the env's FX table at the conversion's day. The env keeps its default goals in the ad spend settings (§10.7); a report may also pass draft goals that are not saved.

As built (Milestone G, #423): `Ket.AdSpend.Goals`.

- An event goal's condition is a list of insight `filters`, not a KEX `where`: insight filters compile on every backend, and KEX has no SQL compiler. Its value is `value_property` (default `revenue` on the revenue goal) in `currency`, or in the currency named by `currency_property`.
- A table goal's `where` is structured `[{column, op, value}]` (ops `eq`, `neq`, `gt`, `gte`, `lt`, `lte`, `in`, `nin`), not free SQL, so a goal cannot reach outside its env. Its table must be SQL-exposed.
- A `saved` goal is one of the settings' default goals, by `key`; the actions of R-42 join when they land.
- Draft goals are the report's own `goals` input.
- The `revenue` table as a value source is not used: the revenue goal's own value column or property carries the value.

### 10.5 Attribution models and the explorer (R-41b)

The three models 05 §13.2 lists as later land here, as `{model_credit_fn}` variants of the same `Ket.Query` template on ClickHouse (array functions), DuckDB (list functions) and Doris (array functions), so `attribution.report` and `campaigns.report` get them too (05 §13.2 points here). For a conversion with touchpoints `t1 … tn` inside the lookback (oldest first):

| Model | Credit |
|---|---|
| `linear` | `1/n` each |
| `time_decay` | `2^(−Δ/h)` normalized to 1, where Δ is the days between the touchpoint and the conversion and `h` the half-life (`half_life_days`, default 7 as in 05, 1–90) |
| `position_based` | 40 % first, 40 % last, 20 % shared by the middle ones (05's 40/20/40); `n = 1` gives 1, `n = 2` gives 0.5 each |

Credits of one conversion always sum to 1 (golden-tested, float error ≤ 1e-9). A conversion's own session counts as its last touchpoint when it carries UTM values or a click id. Caps per user: the newest 500 touchpoints and 500 conversions in the range (the excess is reported as `truncated` counts).

**Attribution explorer** (`/attribution/explorer`): for one goal, every model side by side by `channel`, `channel_source`, `source` or `campaign`: conversions, conversion rate (conversions per touched visitor), value per model, and **influenced** visitors and conversions (rows with any touchpoint before a conversion, whatever its credit), with a chart comparing the models; and **conversion paths**: the top 100 ordered sequences of channels (or sources or campaigns; consecutive repeats folded), with conversions, value, the median time to convert, the share of conversions, and a filter by path length (1, 2, 3, 4, 5+). Options: lookback 7, 14, 30, 60, 90 or 180 days; exclude direct (default on); include unattributed conversions (default off); count repeat conversions (default off: the first conversion per user in the range); the test-account filter. Ops `attribution.compare` and `attribution.paths` (`insights:read`) serve it; event, saved and table goals with a person column are allowed (table goals without one have no paths).

As built (Milestone G, #540): `Ket.Query.Attribution.credits_sql/4` is the one `{model_credit_fn}` for all six models, used by `attribution.report`, `campaigns.report` and `ad_spend.report`. It credits each (conversion, touch) pair with window functions over the joined pairs (in-window touch count and rank, newest non-direct rank, time-decay weight and its sum per conversion) instead of array functions: the same form compiles on ClickHouse, DuckDB and Doris, and the three older models moved onto it (ties in touch time now break by touch value). Δ is counted in seconds and divided by 86 400. A conversion without a touch credits `Direct` under every model. The conversion's own session is already its last touchpoint, because it starts before the conversion; Direct sessions stay touchpoints as #119 built them. The caps keep the newest 500 conversions per user (per goal and person on `ad_spend.report`; table rows without a person are never capped) and the newest 500 touchpoints. A second statement (`caps_sql/3`) counts what the caps leave out: `truncated` `{conversions, touchpoints}` on `attribution.report` and `campaigns.report`, `truncated_counts` on `ad_spend.report` (which also sets `truncated`). `half_life_days` (1–90, default 7) is an input of the three Ops and of `utils.adSpend.report`. Conversions are credit sums, so they are fractional under the split models; the single-touch models still return whole numbers. The dashboard's model pickers (attribution, ad spend, the ROAS widget) list all six models.

As built (Milestone G, #541): `Ket.AdSpend.Explorer` serves `attribution.compare` and `attribution.paths` from explorer statements of `Ket.Query.AdSpend`, so the explorer's goals, conversions, values (reporting currency), touches and credits are `ad_spend.report`'s (`credits_sql/4`, the 500 caps, `truncated`). Without a `goal` input the first of the env's default goals is used; an event goal without `value_property` takes the numeric `revenue` property. `exclude_direct` drops Direct sessions from the touches, so a conversion with only Direct sessions becomes unattributed; `include_unattributed` adds those conversions as an `unattributed` row (compare) or an empty path of length 0 (paths). A conversion rate's visitors are the distinct visitors whose sessions starting in the range carry the row's value (the same Direct rule). `channel_source` rows carry `channel` and `source`; an empty source or campaign is `null` ("(none)"). Influenced visitors and conversions come from the linear credits, which reach every in-window touch. Paths are folded (consecutive equal values) and grouped in SQL (each step carries its rank, so `arraySort` keeps the order on every backend); `median_seconds` runs from the first touch of the path to the conversion, `share` is of all conversions with a path (and the unattributed ones when included) before the length filter; `limit` is at most 100. Paths with `channel_source` are not offered (the plan lists channels, sources and campaigns). The page `/attribution/explorer` is a tab of Attribution: the range, goal event (none: the default goal), group-by and lookback controls, an Options popover with the four toggles, and a Models/Paths view switch; Models shows the comparison chart and the model table with a Conversions/Conversion rate/Value metric switch (influenced conversions with their visitors in one column), Paths the path table with a length filter (All, 1-4, 5+); a path over 4 steps shows its first two steps, the hidden count and the last.

### 10.6 UTM audit, readiness, platform detection and diagnose (R-41b)

- **UTM audit** (`ad_spend.audit`, the Audit tab of the mapping page): typed issues over the range, each with counts, samples and a fix:
  - `not_linked`: a spend campaign with spend and no mapped touchpoint (fix: a suggested map from `ad_campaign_maps.suggest`);
  - `name_collision`: two spend campaigns (on one platform or across platforms) whose normalized names are equal, so name matching cannot tell them apart (fix: an id map or a renamed `utm_campaign`);
  - `missing_source`: tagged sessions with `utm_campaign` and no `utm_source` (fix: the tracking template of the platform the campaign matches);
  - `unknown_source`: a `utm_source` with a paid medium that no alias list or channel rule knows (fix: add it to a platform's aliases);
  - `source_mismatch`: a `utm_campaign` that matches a campaign of one platform while its `utm_source` aliases to another (fix: correct the source or add a manual map);
  - `untagged_spend`: a platform with spend in the range and no tagged or click-id session at all (fix: the platform's tracking-template guide).
  Two side-by-side lists, spend campaigns and `utm_campaign` values with sessions per value, let a member pick one of each to make a map.
- **Readiness checklist** (top of `/attribution/spend` until all pass, then a chip): "N of 6 ready": spend connected and fresh, a goal set, a revenue goal set, a customer goal set, mapping coverage (≥ 80 % of the range's spend mapped, setting), no source on a version within 30 days of sunset. Each failing item shows its fixes.
- **Fixes**: typed suggestions `{id, kind, safe, title, op, input, preview, undo}` where `op`/`input` is an ordinary Op call and `undo` its inverse: `add_source_alias`, `add_campaign_map`, `set_revenue_goal`, `set_customer_goal`, `add_goal` (from the most frequent revenue-bearing events), `repin_version`, `retry_sync` (safe); `connect_source`, `reconnect_install`, `edit_column_map` (not safe: they open the page that does it). The dashboard shows each fix's diff and applies it in one click with an Undo toast; "Review N safe changes" applies the safe ones in sequence, each audited. The agent gets the same fixes and runs them through its normal confirmation rules.
- **Platform detection**: sessions of the last 7 days with a platform's click ids or aliased `utm_source` and paid medium, on a platform with no source, give a `connect_source` fix ("We see 1 240 sessions from Microsoft Ads clicks: connect a source") pointing to the API kind or the §9.7 template.
- **`ad_spend.diagnose`** (`ad_spend:read` + `insights:read`; in MCP and the agent's analytics toolset): one call returning the readiness items, source health (status, freshness, last error, version and sunset), mapping coverage per platform, the audit's issue counts, detected platforms and the fixes, so the agent answers "why is my ROAS empty?" from one result.

As built (Milestone G, #544): `Ket.AdSpend.Audit` (issues, the two lists, coverage per platform, platform detection), `Ket.AdSpend.Fixes` (the typed fixes) and `Ket.AdSpend.Diagnose` (readiness, source health, the diagnosis), run by `Ket.AdSpend.Roas.audit/3` and `.diagnose/3` over `Ket.AdSpend.Report.context/3`, so the audit reads the same spend rows and touches as the report on ClickHouse, DuckDB and Doris, and one new statement, `:revenue_events` of `Ket.Query.AdSpend` (the 5 events of the last 30 days that carry a `revenue` property most often), feeds `add_goal`.

As built (#544 review): settings fixes are patches, not replacements, so a batch from one diagnosis adds up and Undo removes only its own change: `add_source_alias` sends `add_source_aliases` (undo `remove_source_aliases`; aliases equal to the defaults go back to nil) and `set_revenue_goal` / `set_customer_goal` send `goal_flags` `[{key, flag, value}]` (undo the same flag false), all on `ad_spend_settings.update`.

- Issues: `not_linked` counts a campaign whose own identity no touch has, even when its spend fell back to the platform's `(other)` row; its fixes are the maps `ad_campaign_maps.suggest` makes for those campaigns. `name_collision` groups campaigns by normalized name; across platforms its fixes map each campaign from the touches of that name on its own platform (their raw `utm_source` and `utm_campaign`); within one platform it has no fix. `missing_source` and `untagged_spend` carry `hint: "tracking_template"` and the platform, not an Op fix. `unknown_source` needs a paid medium and no click id; its `add_source_alias` fix needs a platform guessed from its `utm_campaign` values matching spend campaigns by name. `source_mismatch` is matched by name only. Each issue keeps 10 samples and 10 fixes; the lists keep 200 rows each.
- Fixes: `{id, kind, safe, title, op, input, preview, undo, page, params}`. `id` is a hash of kind and input, so it is stable across calls. `undo` is `{op, input, from_result}`, where `from_result` names the keys taken from the applied call's output (a new map's `id`). An alias fix on the default aliases undoes with `reset_aliases`. `retry_sync` has no undo. Unsafe fixes carry `page` (`sources` or `integrations`) and `params` instead of an Op. No apply Op was added: the dashboard and the agent call each fix's own Op, which is checked and audited like any call; the batch is those calls in sequence.
- Readiness: `spend_connected` fails without an enabled source, or when one is `failing` or a scheduled source (integration, sheet, object store, table) has had no successful write for 2 × `schedule_hours` (at least 48 hours). Its fixes are `retry_sync`, `reconnect_install` (integration) and `edit_column_map` (file and table kinds with a last error). `coverage` fails when the range has no spend. `versions` counts unsupported pins as due too. `set_revenue_goal` flags the goal whose event carries revenue (else the first event goal), and `set_customer_goal` flags the first goal without revenue (else the revenue goal).
- Detection reads the last 7 days through the same context. A click id counts for its own platform (`fbclid` only with a paid medium), and an aliased source counts with a paid medium. The `connect_source` fix names `kind` `integration` (Google, Meta, LinkedIn) or `template` (the §9.7 pack).
- `ad_spend.diagnose` is in the `insights` toolset as a core agent tool, so the agent sees it without `ops_search`. An analytics error leaves the app-DB parts and sets `analytics_error`. Scripts get `utils.adSpend.diagnose()` and `utils.adSpend.audit()`.

### 10.7 Ad spend settings (R-41b)

Env setting `ad_spend` (Ops `ad_spend_settings.get` with `ad_spend:read`, `.update` with `ad_spend:write`, audited):

- `source_aliases`: `{platform: [utm_source values]}`; defaults (shown and removable): `google_ads` ← google, adwords, youtube, display, gmail, google_maps, google_discover; `meta_ads` ← facebook, fb, instagram, ig, messenger, whatsapp, audience_network, threads; `linkedin_ads` ← linkedin, li; `microsoft_ads` ← bing, microsoft, msads; `tiktok_ads` ← tiktok; `reddit_ads` ← reddit; `snapchat_ads` ← snapchat, snap; `pinterest_ads` ← pinterest; `x_ads` ← x, twitter. Values are lowercased, ≤ 50 per platform, unique across platforms (`update` rejects a duplicate and names the other platform).
- `goals`: the default goals of §10.4 (≤ 10).
- `kpis`: the KPI strip, 1–6 metrics in order from spend, revenue, ROAS, cost per customer, each goal's conversions and cost per conversion, the reported metrics of §9.8, impressions and clicks (default: spend, the first goal's conversions and cost per conversion, revenue, ROAS).
- `match_coverage_target` (default 80 %), `filter_test_accounts` (default: the env's test-account setting).

As built (Milestone G, #423): `Ket.AdSpend.Settings` keeps one `ad_spend_settings` row per environment. Goals are normalized with keys; KPIs take `conversions:<goal key>` and `cost_per_conversion:<goal key>`; `reset_aliases` restores the defaults. `test_account_filters` (insight filters) is part of the settings, because the env has no test-account setting yet; `filter_test_accounts` applies them to conversions and touches. The settings page edits aliases per platform (with a reset), goals (JSON), KPIs, the coverage target and the test-account filters. The KPI strip follows `kpis` and is not edited in place on the report.

## 11. Ops (ad spend)

| Op | Permission | What |
|---|---|---|
| `ad_spend_sources.list`, `.get` | `ad_spend:read` | sources with freshness and last run |
| `ad_spend_sources.create`, `.update`, `.delete`, `.sync`, `.backfill` | `ad_spend:write` (+ `integrations:read` to pick an install) | §9 |
| `ad_spend.upload` | `ad_spend:write` | §9.3, returns an `isr_` run with row results |
| `ad_spend.upsert` | `ad_spend:write` | rows from the API or scripts (§9.4), ≤ 10 000 rows per call |
| `ad_spend.query` | `ad_spend:read` | raw spend aggregates by day and dimension |
| `ad_spend.delete_range` | `ad_spend:delete` | remove a source's rows for a date range (audited) |
| `ad_spend.recompute_fx` | `ad_spend:write` | §9.5 |
| `ad_spend.report` | `ad_spend:read` + `insights:read` | §10.1 |
| `ad_campaign_maps.list`, `.create`, `.update`, `.delete`, `.suggest`, `.preview` | `ad_spend:read` / `ad_spend:write` | §10.2 |
| `ad_spend_sources.test_mapping` | `ad_spend:write` | §9.6, no write |
| `ad_spend_sources.repin` | `ad_spend:write` | §9.9 |
| `ad_spend_sources.get_state`, `.set_state` | `ad_spend:write` | §9.4, script sources only |
| `ad_spend_sources.templates` | `ad_spend:read` | the §9.7 pack with versions |
| `ad_spend_settings.get`, `.update` | `ad_spend:read` / `ad_spend:write` | §10.7 |
| `ad_spend.audit` | `ad_spend:read` + `insights:read` | §10.6 |
| `ad_spend.diagnose` | `ad_spend:read` + `insights:read` | §10.6; in MCP and the agent's analytics toolset |
| `attribution.compare`, `attribution.paths` | `insights:read` | §10.5 |

Webhook events: `ad_spend.sync_failed`, `ad_spend.source_degraded`, `ad_spend.api_version_sunsetting`, `ad_spend.token_refresh_failed`. Alert metric catalog (12 §4.2) gains `ad_spend.freshness_hours` per source.

As built (Milestone G, #422): built are `ad_spend_sources.list`, `.get`, `.create`, `.update`, `.delete` (`purge` also deletes its rows), `.sync`, `.backfill` (`resume`), `.repin`, `.runs`, `.get_state`, `.set_state`, plus `ad_spend_sources.versions` and `ad_spend_sources.presets`; `ad_spend.upload`, `.upsert`, `.query` (group by `platform`, `source`, `campaign`, `ad_group`, `ad`, `date`; ≤ 1 100 days), `.delete_range` and `.recompute_fx`; and `integrations.oauth_start` / `.oauth_finish` (org scope, `integrations:write`). `get_state` needs `ad_spend:write` (it can hold tokens) and is audited as a read. Webhook events: `ad_spend.sync_failed` (once per source and day), `ad_spend.source_degraded`, `ad_spend.api_version_sunsetting` and the org event `ad_spend.token_refresh_failed`; alert metric `ad_spend.freshness_hours` (per source and platform) and the event `ad_spend.sync_failed`. Left for #423: `ad_spend.report`, the campaign maps, `ad_spend_settings`, `ad_spend.audit`, `ad_spend.diagnose`, `attribution.*`. #542 added `ad_spend_sources.test_mapping` (§9.6). As built (#543): `ad_spend_sources.templates` (with `ref` and `content`) and `template` on `ad_spend_sources.create` (name and kind optional then).

As built (Milestone G, #423): built are `ad_spend.report`, `ad_campaign_maps.list` (paged), `.fields`, `.create`, `.update`, `.delete`, `.suggest` and `.preview`, and `ad_spend_settings.get` and `.update` (audited). `ad_campaign_maps` (`acm_`) and `ad_spend_settings` are Postgres tables in the env backup class. `ad_spend.audit`, `ad_spend.diagnose` and the readiness checklist are #544 (built, §10.6); `attribution.compare` and `.paths` are #541 (§10.5).

# Part C — Legal documents (H, feature 17)

## 12. Model

Two directions share one model:

- **Outgoing** (`audience = 'customer'`): agreements the owner offers its customers (the companies that use the owner's app): DPA with the SCC annex, BAA, and custom agreements (NDA, MSA, order forms…). Filled per customer, signed by both sides.
- **Own** (`audience = 'own'`) and **public** (`audience = 'public'`): the owner's compliance records (sub-processor list, RoPA) and published policies (privacy, cookie, terms). Generated from the install, versioned, published at a URL or kept internal.

| Table | Id | Notes |
|---|---|---|
| `legal_templates` | `lgt_` | project level: `type` (`dpa`, `baa`, `subprocessors`, `ropa`, `privacy_policy`, `cookie_policy`, `terms`, `custom`), `source` (`builtin` \| `stored` \| `repo`), `name`, `locales`, per-locale Markdown body with Liquid variables, `vars_schema` (JSON Schema; each var marked `party`, `owner`, `generated` or `public`), signature blocks, `version`, `published_version`; `repo` templates live in the project repo as `legal/<key>.md` with front matter, resolved at `refs/ket/deployed/<env>` like messaging templates (plan/g 05 §11.5.1) |
| `legal_parties` | `lgp_` | counterparties: legal name, registered address, country, registration and VAT numbers, contacts (encrypted names and emails), signatory name and title, an optional link to a Ket group (02 groups, e.g. the customer's account) |
| `legal_documents` | `lgd_` | an issued document: template and template version, `audience`, party (for `customer`), filled variables, `status` (`draft`, `ready`, `out_for_signature`, `signed`, `declined`, `void`, `superseded`, `published`, `archived`), current version, `effective_at`, `expires_at`, `renewal` (none or a reminder before expiry), tags |
| `legal_document_versions` | `ldv_` | immutable: rendered Markdown, the PDF object key, `sha256` of the PDF, the generated-facts snapshot used (§13), the changelog line, `created_by` |
| `legal_envelopes` | `lge_` | a signing request: document version, `provider` (`ket` or an `int_` e-sign install), signers in order, `status` (`draft`, `sent`, `in_progress`, `completed`, `declined`, `expired`, `voided`, `failed`), `expires_at`, reminder schedule, external envelope id, final PDF object and `sha256`, certificate object |
| `legal_signers` | `lgs_` | name and email (encrypted), role (`owner` \| `party` \| `witness` \| `cc`), order, verification method, status, `signed_at`, signature kind (`typed` \| `drawn`), signature image object, typed text and font, consent timestamp, client facts (IP encrypted, user agent family) |
| `legal_events` | (composite: `envelope_id`, `seq`) | the signing trail: `seq`, `kind`, actor, timestamp, client facts, `doc_sha256`, `prev_hash`, `hash` (§14.4) |
| `legal_request_pages` | `lrp_` | public request pages (§16) |
| `legal_requests` | `lrq_` | requests from those pages |
| `subprocessor_subscribers` | `sps_` | customers subscribed to sub-processor change notices (§13.2) |
| `legal_settings` | (project) | company facts (legal name, address, DPO contact, EU/UK representative, supervisory authority), signing authorities (members allowed to countersign, each with a stored signature for auto-countersign), seal certificate (§14.5), default locale, policy hosting options |

Adapter-neutral (01 §5.3); every table is in the backup registry (13 §3.3); personal data in them is listed in §25.

### 12.1 Templates and variables

- **Built-in templates** ship per type in English (other locales are the owner's to add) as Markdown with Liquid (`solid`, the plan/g template engine, strict mode). They are starting points written for this product: the DPA follows GDPR Art 28(3) point by point with Annex I (parties, description of processing), Annex II (technical and organisational measures) and Annex III (sub-processors), and the SCC annex (Commission Implementing Decision (EU) 2021/914, Module 2 controller-to-processor and Module 3 processor-to-processor, with the UK IDTA Addendum and the Swiss FADP note) as a selectable part; the BAA follows 45 CFR 164.504(e) **[verify against counsel-reviewed public models at build time; the ruling is "templates, not legal advice"]**.
- **Variables.** `owner.*` from `legal_settings`, `party.*` from the counterparty, `doc.*` (number, dates, effective date), `generated.*` (§13: `generated.subprocessors`, `generated.toms`, `generated.processing` for Annex I, `generated.cookies`, `generated.retention`, `generated.purposes`), and the template's own `vars` (typed by `vars_schema`). Unknown variables fail the render; `public` variables may be filled by a requester on the request page (§16).
- **Custom templates.** Any Markdown document with the same variables, signature blocks (`{% signature "party" %}`, `{% signature "owner" %}`, `{% initials "party" %}`, `{% date_signed "party" %}`) and conditionals; `type = 'custom'`. The editor validates Liquid, the schema and the signature roles.
- **Versioning.** Editing a template creates a draft; publishing bumps `version`. Documents pin the template version they were issued from; "Update to the latest template" re-renders a draft document and shows the diff.

As built (Milestone H, #424): `Ket.Legal` (`Templates`, `Parties`, `Documents`, `Settings`, `Facts`, `Render`, `Markdown`, `Source`, `Builtin`, `RepoSource`, `Sealed`), migration `20270201140001`.

- **Tables.** Template versions have their own table `legal_template_versions` (`template_id`, `version`, `content`, `digest`, `commit`): built-in and repo templates get a version when their text changes, found again by digest, so a rollback reuses the old one and documents always find the text they pinned. `legal_settings` holds `company`, `default_locale` and `paper` until #426 and #427 add signing authorities and the seal. A party's `signatory` and `contacts` are one sealed value; a version's text, variables and file key are another (`Ket.Vault` envelopes bound to the row, moved to a new key by `vault.rewrap`).
- **Files.** The built-in texts are in `server/priv/legal/templates` in the repo file format: `<key>.md` (front matter `name`, `title`, `type`, `audience`, `locale`), `<key>.<locale>.md`, `<key>.json` (`vars_schema`, `filled_by`). Their keys start with `ket-`, a prefix no other template can use. `filled_by` marks a variable `owner` (default), `party` or `public`; `generated` is a name of its own, not a mark. A push to an env branch refuses invalid `legal/` files (a `Ket.Scripts.GitDeploy` plugin).
- **Strictness.** Unknown names, Liquid errors, wrong signature roles, a DPA or BAA without both signatures and `raw` on a value from outside are refused on save. Printing an empty value stops the render and names it (`owner.*`, `party.*`, `vars.*`); a `default` filter or an `{% if %}` allows it. Values are Markdown-escaped, so a counterparty's text never becomes markup or a signature box.
- **Text.** The DPA has the SCC annex, the UK Addendum and the Swiss adaptations as the switches `include_scc`, `include_uk`, `include_swiss`. The BAA was checked against 45 CFR 164.504(e) in the eCFR; the SCC and UK Addendum parts incorporate the official texts by reference. No counsel reviewed them: every template says so.
- **Reminders.** `renewal_days` before `expires_at`, the daily job sends the org webhook `legal_document.expiring` once.

As built (Milestone H, #426): migration `20270201200001` adds `legal_envelopes`, `legal_signers`, `legal_events`; `legal_settings` gains `signing` (options with ranges, `Ket.Legal.Settings`), `signing_authorities`, `seal` (public facts of the certificate) and one sealed value with the seal key and the members' stored signatures; `legal_templates` gains `script_send`. A signature is kept as a name, a typed hand and the drawn strokes (points), never as an image a browser sent: the page and the PDF draw it. Fields of an envelope are `{key, signer, kind, page, x, y, w, h, label, required}`, for #427 and the placer of #430. The certificate is part of the final PDF, so `certificate_key` stays empty for `ket`. `failed` is left to providers (#427): a completion that cannot finish keeps its reason in `error` and is tried again by its job and every hour.

## 13. Generated documents and facts

`Ket.Legal.Facts` collects what the install does, per project (and per env where it differs), as one JSON snapshot that templates read and that each document version stores (so a signed DPA keeps the facts it was signed with).

As built (Milestone H, #424): `Ket.Legal.Facts.snapshot/2` reads what `Ket.Compliance` already knows: `env`, `subprocessors` and `infrastructure` (split by category, each entry with its `host`; hosts inside the install, loopback or a bare name, are left out; Annex III, the privacy policy and the RoPA print both lists), `toms`, `processing`, `retention`, `purposes`, `consent` and an empty `cookies`. #425 adds the other sources, overrides, manual entries and the cookie inventory to the same map; a new key is available to templates once it is in `keys/0`.

### 13.1 Sub-processor list

Auto-filled from:

- `compliance.subprocessors` (06 §5.13: app DB host, ClickHouse/DuckDB/Doris location, object storage, SMTP);
- every integration install (12 §2): kinds gain static `vendor` metadata (legal name, service, purpose category, default data location, DPA URL, transfer mechanism) in their kind module, shown and editable per install (location and purpose overrides);
- AI providers (04 §4, every provider in the registry with its region and the data kinds sent: prompts, embeddings, files), search engines (16) and polyfill helpers (20);
- messaging providers (channels and script providers, plan/g), backup destinations (13), observability vendors and Ket peers (21), e-sign kinds (§15);
- manual entries (`legal_settings.manual_subprocessors`: name, purpose, location, transfer mechanism) for things Ket cannot see (hosting provider, support tools).

Each entry: name, purpose, data categories, location, transfer mechanism (adequacy, SCCs, DPF **[verify DPF status at build time]**), since date, and whether the owner marked it `hidden` (e.g. a test install). The list renders as the `subprocessors` document (public page, Markdown, JSON, PDF) and as Annex III of DPAs.

### 13.2 Change notices

A daily job diffs the list against the last published version. A change (added, removed, location changed) creates a draft version and notifies `legal:admin` members. Publishing it ("Publish and notify") emails every confirmed `subprocessor_subscribers` row and every `customer` DPA party contact (opt-out per party) with the diff, the effective date (default 30 days after the notice, the objection window) and an objection link (a signed token form on the public page; objections become `legal_requests` of type `objection` for review). The `subprocessors.changed` webhook event fires.

### 13.3 RoPA (Art 30)

Generated per project (Art 30(1) as controller for the owner's own end users and Art 30(2) as processor when the owner processes for its customers): processing activities from the enabled features (analytics, crashes, feedback, AI proxy, messaging, replay when it lands), data categories from the event and property catalog with the PII classification (06 §5.2), data subjects, purposes (consent purposes 06 §5.3.1), recipients (§13.1), transfers (sub-processor locations outside the EEA/UK), retention (06 §5.5 policies per data kind) and TOMs (generated from the controls, 06 §5.13). The owner adds activities Ket cannot see as manual rows. Output: the `ropa` document (internal by default), CSV and XLSX.

### 13.4 Policies (privacy, cookie, terms)

- **Privacy policy**: built from `compliance.privacy_notice` (06 §5.13) facts plus the owner's company facts, purposes, legal bases (the owner picks per purpose), recipients, transfers, retention, rights and how to exercise them (linking the data request form of 14 Part C when one is published), DPO and representative contacts.
- **Cookie policy**: from the consent config (06 §5.3): the purposes shown, modes per region, the storage keys the Ket SDK writes (`localStorage`/cookie names and lifetimes, from `@ket/js` constants exported as data), cookieless behaviour, GPC handling, plus the owner's own cookie inventory (`generated.cookies` extended by a table the owner edits: name, provider, purpose, duration, type). A change to the consent config marks the cookie policy stale.
- **Terms**: a custom-style template with variables only (nothing generated beyond company facts).
- **Publishing.** `legal_documents.publish` freezes a version and serves it at `GET /p/v1/legal/<org>/<project>/<slug>` (server-rendered HTML, no JavaScript, three-input theme like the DSR form, `?lang=`), with `.md`, `.json` and `.pdf` variants, `/v/<n>` for every past version and a changelog. Publishing the privacy or cookie policy can bump the banner's `policyVersion` (06 §5.3.5, "Re-ask visitors for consent", off by default for wording-only changes) and sets the banner's policy link. An embed snippet (`<iframe>` or a fetch of the `.json`) and the `legal_documents.public_url` Op serve apps that host policies themselves.
- **Staleness.** When the facts a published document used change (a new sub-processor, a new purpose, a retention change), the document shows "Facts changed" with the diff and a one-click new draft; nothing republishes by itself.

As built (Milestone H, #425):

- **Sources.** `Ket.Compliance.Subprocessors` has plugin sources for integration installs (`vendor` metadata in the kind's `meta/0`, else `Ket.Integrations.Vendors`), message channels, CRM destinations and the mail server; `compliance.subprocessors` shows them too. A new kind (e-sign, §15) only adds `vendor` to its `meta/0`. An install of a vendor's kind on a host that is not the vendor's (a self-hosted Sentry) is named by its host. `Ket.Legal.Subprocessors` keeps the entries of one environment, its project and the org. DPF is a mechanism the owner can pick; no vendor claims it by default: the General Court upheld it (T-553/23), and the appeal C-703/25 P had no judgment on 2026-12-23. Vendors under SCCs say `sccs`.
- **Overrides and manual entries** are one map per kind in `legal_settings` (`subprocessors`, `activities`), keyed by the generated entry or `manual:<n>`, instead of a `manual_subprocessors` list, and are written by `subprocessors.update_entry` and `ropa.update_manual` only.
- **Notices.** The daily job renders the draft version, fires `legal_document.facts_changed` and mails the org's owners and admins once per change; draft, webhook and mails commit together, and while nothing can send mail the mail waits for a later check. `subprocessors.publish_notice` compares with the last announced version (else the first published one), so what was published without a notice is announced too. It publishes and queues one mail per address: confirmed subscribers and the contacts (else the signatory) of every party with a ready, sent or signed DPA whose `notices` are on. `effective_at` defaults to `legal_settings.notice_days` (30). Objection links are signed (HMAC), name the version and who got the mail (each contact of a party has an own one), work once and until the effective date. `legal_requests.list`, `.get`, `.approve` and `.reject` decide objections; #428 adds its `dpa` type to the same table and Ops.
- **RoPA.** Activities `analytics`, `crashes`, `feedback`, `ai`, `messaging`, `privacy`, `agreements`, `accounts`, listed when the environment uses them. Replay (R-42) adds one entry to `Ket.Legal.Ropa`.
- **Policies.** `legal_settings.legal_bases` holds the basis per purpose and activity, `cookies` the owner's cookies, `page` the theme, texts per language, `allowed_origins`, `subscriptions` and the limits of the confirmation mails (`confirmations_per_hour` 100, `confirmations_per_address` 3, `confirmation_resend_minutes` 10, `confirmation_days` 7). The texts are built in for en, de, fr and es (`server/priv/legal/pages`). SDK storage names are exported by `@ket/js/storage-keys`; a test keeps them equal to `server/priv/legal/sdk-storage.json` and to the names in the source.
- **Publishing.** Documents with one slug are the languages of one page. Every published version keeps its text in clear (`public_markdown`), so pages need no vault key. `/v/<n>` is `noindex`. Staleness compares only the sections a text prints. Reads have an own rate limit per address (`KET_LEGAL_PAGES_PER_SECOND`), the forms the one of the data request forms. ExUnit records the pages into `apps/web/e2e/legal/pages.json`, which `pnpm --filter web e2e:legal` shows to a real browser.

## 14. Built-in e-signature

### 14.1 Flow

1. A member with `legal:admin` prepares an envelope from a `ready` document version (or an uploaded PDF, §14.6): signers, order (sequential or parallel), message, expiry (default 30 days), reminders (default every 3 days, max 3), verification per signer.
2. `legal_envelopes.send` renders the final PDF (§14.5), computes its `sha256` and emails each signer in turn a signing link (`/p/v1/sign/<token>`, token stored hashed, valid until the envelope expires, single signer).
3. The signer opens the page, verifies (§14.2), reads the document (rendered HTML of the same version plus the PDF download, the hash shown), consents to sign electronically (§14.3), signs (typed or drawn), or declines with a reason.
4. After the last signer, Ket stamps the signatures, appends the certificate of completion, seals (§14.5), stores the final PDF in `Ket.Storage` (encrypted), writes the final hash, sets the document `signed`, emails every party the signed PDF (attached when ≤ 10 MiB, else a download link with a code like 14 §18.2) and fires `legal_document.signed`.

Member signers (the owner's signing authority) sign in the dashboard with a step-up re-authentication (passkey or password, 08 auth) instead of the email link, or automatically for request-page documents when the member enabled auto-countersign with a stored signature (§16.3).

### 14.2 Verified signer

- **Email**: the link alone proves control of the mailbox at open time; by default a 6-digit code is also emailed at open (valid 15 min, 5 attempts) so a forwarded link is not enough (`verification: link_and_code`, default; `link` for low-risk documents).
- **Access code**: an optional code the sender gives the signer out of band, checked before the document shows.
- **Member**: dashboard session plus step-up.
- SMS codes wait for the SMS channel (Later #133); the field is reserved.

Every verification step is a `legal_events` row.

### 14.3 Consent and signature

- Before signing, the signer agrees to use electronic records and signatures (the ESIGN Act §101(c) consumer disclosure and the eIDAS simple electronic signature notice; the text is a per-locale template), with a way to request a paper copy (a contact link) and to withdraw (decline).
- **Typed**: the signer's full name rendered in one of three bundled handwriting fonts (Dancing Script, Caveat, Homemade Apple **[verify each font's OFL/Apache license and pin versions]**), plus initials when the template asks.
- **Drawn**: pointer/touch drawing on a canvas, smoothed, stored as SVG paths and a PNG; minimum stroke length check; Clear and Undo. The no-JS signing page offers typed only; drawing needs JavaScript.
- Both kinds record the typed legal name, the timestamp (UTC, server clock) and the client facts.

### 14.4 Audit trail

`legal_events` per envelope: `created`, `sent`, `delivered` (provider callback when available), `opened`, `code_sent`, `code_verified`, `code_failed`, `consented`, `viewed_page` (pages seen), `signed`, `declined`, `reminded`, `expired`, `voided`, `completed`, `downloaded`. Each row stores `doc_sha256`, the client facts (IP in `Ket.Vault` envelope encryption, user agent family, country from edge geo), and `hash = sha256(prev_hash ‖ canonical row)`. The envelope's final hash is written into the main audit log (06 §5.9) as one entry, so the chain is anchored in the instance's tamper-evident log and `audit.verify` covers it. `legal_envelopes.verify` recomputes the chain.

### 14.5 Signed PDF

- **Render.** `runtime/render` (15 §6.3) gains the `legal-pdf` pipeline: Markdown (the version's rendered body) laid out with `pdf-lib` and `@pdf-lib/fontkit` (A4 or Letter by locale; headings, lists, tables, page numbers, document number and version in the footer, signature fields from the template tags with their coordinates returned to Ket). Rendering is deterministic for a version, so the hash before signing is stable.
- **Stamp.** Signature images, typed names, dates and initials are drawn into the recorded field boxes; a final page "Certificate of completion" lists document id, version, original `sha256`, each signer (name, email, role, verification method, consent time, sign time, IP, user agent family, signature image) and the trail's final hash.
- **Seal (optional, on by default when a seal certificate exists).** A PAdES-B-B signature over the final PDF with the project's seal key (`legal_settings.seal`: an uploaded P12 or a generated self-signed certificate, the key in the vault), so PDF readers show later edits; built with `@signpdf/signpdf`, `@signpdf/placeholder-pdf-lib` and `@signpdf/signer-p12` **[verify maintained versions and pin them]**. Without a seal the stored hash and the trail are the tamper evidence.
- **Storage.** Original and final PDFs in `Ket.Storage.Encrypted` under `<org>/<prj>/legal/<lgd>/<ldv>/`; their `sha256` on the version and the envelope.
- **Verification page.** `GET /p/v1/legal/verify` (public, no JS needed): upload a PDF (≤ 25 MiB, hashed in the browser when JS is on, else on the server and discarded) or paste a hash; the answer says whether this instance issued that exact file, for which document and when, and nothing else.

As built (Milestone H, #424): the `legal-pdf` pipeline is a second bundle, `priv/runtime/render/legal.js`, with its own PDF writer (`runtime/render/src/{pdf,ttf,legal}.ts`) instead of `pdf-lib` and `@pdf-lib/fontkit`: it embeds subsets of Inter Regular and Bold (OFL, Latin, Greek, Cyrillic), writes no dates or random ids, and returns the field boxes, so the same text is always the same bytes. Characters Inter lacks come from the `.ttf` files of `KET_RENDER_FONTS_DIR`; one no font has is an error that names it. No shaping for complex scripts and no right-to-left layout. Paper is the project setting `paper` (`a4` or `letter`), not the locale. PDFs are at `<org>/<prj>/legal/<lgd>/<ldv>/document.pdf`, encrypted with a key of their version (`Ket.Legal.Sealed`) rather than an env data key, because a legal document belongs to the project and must outlive its environment; #426 stores its files beside it with the same key. Uploads go through `legal_documents.create_from_pdf` (base64 in JSON, `KET_LEGAL_PDF_MAX_MB`, default 25).

### 14.6 Uploaded PDFs

For agreements drafted elsewhere, `legal_documents.create_from_pdf` takes a PDF (≤ 25 MiB). The envelope editor shows it page by page (pdf.js in the dashboard **[verify the pinned pdfjs-dist version at build time]**) and the member places signature, initials, date and text fields per signer by drag and drop; the rest of the flow is the same.

As built (Milestone H, #426): `Ket.Legal.{Envelopes, Signing, Completion, Trail, Seal, Authorities, SignMail, SignTokens}`, pages `KetWeb.LegalPages` with the script and style of `packages/ui/src/sign` (built into `server/priv/static/sign`, 2.4 KB gzip).

- **Links.** The token is the signer id and an HMAC of it, stored as a SHA-256, so a reminder repeats the same link. The code is asked for with a button, because mail scanners open links; it works once, wrong tries are counted before they are compared, and `legal_envelopes.remind` clears a lock. Passed checks are a signed `HttpOnly` cookie of that link's path (12 hours). The checks come before the document shows, and before the page says how it ended.
- **Members** get a mail with the dashboard address `/<org>/<project>/<env>/compliance/legal?envelope=<lge>` (#430) and sign with `legal_envelopes.countersign`, refused for everything but a session with the password entered again. `auto` signers sign last, in the completion job; when the stored signature or the permission to use it is gone, they are asked instead.
- **Trail.** Kinds are those of §14.4 plus `notified` and `access_verified`/`access_failed`; `delivered` is only written for an e-sign vendor (§15). The chain covers a salted SHA-256 of the client facts, so it stays valid after `vault.rewrap`. The audit entry is `legal_envelopes.completed` with the hash of the file and of the last row; `legal_envelopes.verify` compares them (`audit_log`; `expired` past the 365 days the audit log keeps). Views and downloads by a signer are one row an hour per format, browser and country. A member who is disabled, left the project or the authorities is never signed for: the envelope keeps the reason in `error` and its maker, else the org's owners and admins, get a mail.
- **PDF.** `runtime/render` reads and stamps PDFs itself (`read.ts`, `stamp.ts`, no `pdf-lib` or `@signpdf`): everything is an incremental update after the original bytes, so the original stays inside the signed file byte for byte. Encrypted, XFA and cut-off files are refused when the envelope is made. The fonts are subsets of Dancing Script and Caveat (OFL) and Homemade Apple (Apache-2.0), renamed Ket Hand Flow, Note and Ink.
- **Seal.** CMS (RFC 5652) with `signingCertificateV2`, RSA or ECDSA with SHA-256, checked against ETSI EN 319 142-1 and with OpenSSL. The certificate is made (RSA 3072, self-signed) or comes from a P12 (`Ket.Legal.P12`). No timestamp authority, so B-B and not B-T. A seal key needs a keyring or KMS.
- **Languages**: `server/priv/legal/signing/{en,de,fr,es}.json`; the consent text can be replaced per locale. No counsel reviewed them.
- **Drawn signatures** follow the smoothing through midpoints of `signature_pad`; typed is preselected because it works without JavaScript and with a keyboard. The minimum length is 100 units of an area 600 wide.
- **Mail** goes through the environment's default email connection, else `KET_SMTP_URL`. The signed PDF is attached up to `attach_max_mb` (a script provider gets a link).

## 15. E-sign integration kinds (capability `esign`, on #230)

`Ket.Integrations.ESign` contract: `create_envelope/3` (PDF, signers, fields, message, expiry; returns the external id and optional embedded signing URLs), `status/2`, `download/2` (final PDF and certificate), `void/2`, inbound webhook handling through `Ket.Webhooks.Verify`. Fields come from Ket's layout: the `legal-pdf` render returns field boxes, which each kind maps to anchors or coordinates. The completed file is downloaded, hashed and stored exactly like a built-in one, the provider's certificate kept beside it; Ket's trail records the provider events it receives.

| Kind | Auth | Create / complete | Webhooks |
|---|---|---|---|
| `docusign` | OAuth JWT grant (integration key, user id, RSA key in the vault; `account-d.docusign.com` for demo), base URI from `/oauth/userinfo` | `POST {base}/restapi/v2.1/accounts/{accountId}/envelopes` (documents base64, `signers` with `signHereTabs`/`dateSignedTabs` by `anchorString` or coordinates; embedded signing through `clientUserId` and `POST …/envelopes/{id}/views/recipient`); `GET …/envelopes/{id}/documents/combined` and `…/documents/certificate` | Connect with HMAC: `X-DocuSign-Signature-1` = base64 HMAC-SHA256 of the body (new Verify scheme `docusign`) |
| `dropbox_sign` | API key as Basic user | `POST https://api.hellosign.com/v3/signature_request/send` (multipart `files[]`, `signers[n][email_address]`, `use_text_tags=1` with Ket-rendered text tags, or `form_fields_per_document`); embedded via `create_embedded` and `GET /v3/embedded/sign_url/{signature_id}` (needs an API app `client_id`); `GET /v3/signature_request/files/{id}?file_type=pdf` | callback `json` form field; `event.event_hash` = hex HMAC-SHA256(api key, `event_time` + `event_type`); the reply body must be `Hello API Event Received` (scheme `dropbox_sign`) |
| `documenso` | API key in `Authorization`; base URL (cloud or self-hosted) | API v2 envelope create with the PDF, recipients and fields by page coordinates, then distribute; v1 fallback (`POST /api/v1/documents` → presigned `uploadUrl`, `POST /api/v1/documents/{id}/fields`, `…/send`) when the instance is older (as built: `/api/v2/envelope/create` and `/distribute`; 404 there means v1) | `X-Documenso-Secret` header equals the configured secret (scheme `documenso`, constant-time) on `DOCUMENT_OPENED`, `DOCUMENT_SIGNED`, `DOCUMENT_COMPLETED`, `DOCUMENT_REJECTED`, `DOCUMENT_CANCELLED` |
| `opensign` | `x-api-token`; base URL (cloud or self-hosted) | `POST {base}/createdocument` (base64 PDF, signers with widgets by page and box), `GET …/document/{id}` for status and the signed file; `base` has the version (`/api/v1.2`) | one webhook per account, signed: `x-webhook-signature` = hex HMAC-SHA256 of the body with the webhook security key (scheme `opensign`) |

Install settings: default kind per project (`legal_settings.esign_provider`: `ket` or an install), whether the request page uses it (§16.3), branding (where the vendor API allows). Health: `test/2` lists the account; webhook failures show as `degraded`.

As built (Milestone H, #427): `Ket.Integrations.ESign` with `Ket.Integrations.Kinds.ESign.{DocuSign, DropboxSign, Documenso, OpenSign}`, `Ket.Legal.Provider` with its job `Ket.Legal.Jobs.Provider`, `Ket.Test.FakeESign`; migrations `20270201320001` (Verify schemes) and `…002` (`legal_settings.esign_provider`, `legal_envelopes.embedded` and `return_url`, `legal_signers.external_id`).

- **`[verify]` items.** All four webhook schemes, Documenso's v2 names and OpenSign's paths were read in the vendors' own specifications and documentation, not tried with an account (§1: fakes only). DocuSign numbers its signature headers, one per active key, so any of them counts. Dropbox Sign's `Content-Sha256` header is not needed: `event_hash` proves the sender and the content is not used. OpenSign does sign its callbacks, so no secret goes in the URL; it signs `JSON.stringify` of the payload, so a re-serialized body is tried too.
- **Coordinates, not anchors or text tags.** Both would have to be printed in the PDF, which would then not be the file whose hash is on record. DocuSign gets the box moved by its documented (+1, −7); Dropbox Sign counts positions in 72 per inch on a page scaled to 612 wide and sizes in 80 per inch; Documenso wants percentages; OpenSign points.
- **Contract.** More than the sketch above: `account/2`, `rules/1` (what a vendor takes, checked before anything is stored), `remind/4`, `signing_url/4`, `event/3`. Embedded links expire within minutes, so they are not part of the create: `legal_envelopes.signing_url` makes them.
- **Calls are jobs.** None runs in a transaction. The envelope is claimed before the create, and a create that may have reached the vendor is never repeated: the envelope is `failed` and says to look there first. 429 and refused connections are tried again.
- **Callbacks are only a reason to look.** Each one leads to a read of the vendor's state, so a forged or old payload changes nothing; an hourly read makes up for lost ones. States only move forward. The trail has `delivered` when the vendor took the document, and `notified`, `opened`, `signed` and `declined` of what it reported.
- **Expiry and reminders are Ket's**, because not every vendor or plan has them. An overdue envelope is read once more before it expires; a vendor that does not answer gets a week. DocuSign, Documenso v2 and OpenSign get the date too; Dropbox Sign does not, its `expires_at` depends on the plan.
- **Limits of the vendors.** Members sign by email there and `auto` is refused. Documenso has no access codes. OpenSign tells signers apart by email and does not say who declined. Dropbox Sign and Documenso v1 have the certificate inside the PDF. The reason of a void stays in Ket: signers would read it.
- **Self-hosted vendors.** The host of an install's `api_url` may be private (01 §13); a file or upload address from a vendor's answer may be private only on that host.
- **Failed envelopes** are withdrawn at a vendor that has them (Dropbox Sign's `has_error` leaves the request open), and their access codes are forgotten.
- **Endpoint secrets.** DocuSign, Dropbox Sign and OpenSign sign with a value of their own, so the inbound endpoint takes it from the install's credential (`meta.inbound.secret_key`) and follows its changes; Documenso gets Ket's.
- **Open.** The picker of the envelope editor and the setting are #430, the request page (§16.3) is #428. Branding is DocuSign's `brand_id` and Dropbox Sign's app; the other two have none in their API.

## 16. Public request page

### 16.1 Shape

`legal_request_pages` (`lrp_`): slug, status (`draft` | `published` | `closed`), offered documents (templates of `audience = 'customer'` with their `public` variables, e.g. DPA, BAA, NDA), requester fields (company legal name, address, country, registration number, signatory name, title and email, plus custom fields), verification (`email: link | code`, `require_domain_match`: the signatory email's domain must match the company website field or a Ket group's domain, `allowed_domains`), protection (Cap, rate limits, honeypot, 14 §19), approval (`auto` | `review` per document), signing (`ket` or the default e-sign install; owner countersign `auto` with a stored signature of a signing authority, or `manual`), content per locale, three-input theme, published copy and version, like `dsr_forms` (14 §14).

### 16.2 Pages

`GET /p/v1/legal/<org>/<project>/request/<slug>` on the public listener (the `KetWeb.Public` family of 14 §16.1): server-rendered, works without JavaScript, strict CSP, CSRF form token. Steps: pick a document → fill company and signatory details (the template's `public` variables appear as fields) → verify the email (link or 6-digit code) → preview the filled document (HTML and PDF) → sign (built-in, §14, or the provider's embedded or emailed flow) → status. A status page (`/p/v1/legal/status/<token>`) shows state and downloads; a sub-processor subscription form (`/p/v1/legal/<org>/<project>/subprocessors/subscribe`, double opt-in) and an objection form live beside it. An embeddable widget is not built (the page embeds by `<iframe>` with `frame-ancestors` from `allowed_origins`).

### 16.3 Requests

`legal_requests` (`lrq_`): page, document type, requester fields (encrypted), status (`unverified`, `verified`, `needs_review`, `approved`, `signing`, `signed`, `rejected`, `expired`, `spam`), party (created or matched by registration number or domain), document and envelope ids, client facts (IP hash, country), reason. `auto` approval issues the document at once and sends it for signature; `review` waits for a member (`legal_requests.approve` / `reject` with a reason shown to the requester). With auto-countersign the signing authority's stored signature is applied after the requester signs and the trail records `countersigned_auto` with the member and the setting that allowed it. Webhook events `legal_request.received`, `legal_request.needs_review`, `legal_document.signed`; notification routes as in 14 §21.

As built (Milestone H, #428): `Ket.Legal.RequestPages` (drafts, publishing), `RequestForm` (the parts, their checks, the questions of a document), `RequestCopy` (texts), `RequestFlow` (the life of a request), `RequestHtml` and `KetWeb.LegalRequests`; migration `20270201330001` adds `legal_request_pages` and the columns of documents to `legal_requests`. Decisions the plan left open or changed:

- The paths are `…/request/<slug>` (the form), `/p/v1/legal/request/<token>` (the page after sending and the mailed link) and `/p/v1/legal/status/<token>` (`/edit`, `/preview.pdf`). Tokens are the HMAC links of #425, nothing is stored for them, and the three kinds do not stand in for each other: the page after sending holds none that proves the mailbox. A `GET` never confirms.
- Company, signatory and `public` variables are one page with sections, then the check page: a form of ten fields does not need a step for each group, and GOV.UK's check-answers pattern is the filled document itself.
- Sub-processor subscriptions and objections stay the pages of #425.
- The domain match compares what was typed on the form; `allowed_domains` and groups are applied after the mailbox is proven and answer with `needs_review` (`domain`), so the page does not tell who is a customer. Free mail domains never match.
- A party is matched by registration number or name together with the email domain. The number alone gives `needs_review` (`party`). The document prints what was typed; a stored party is neither shown nor changed.
- `reason` says why a request waits (`approval`, `domain`, `party`, `failed` with `error`, `voided`) or ended (`member`, `declined`, `honeypot`, `too_fast`, `address_limit`). Spam is stored and answered like any other request.
- `legal_requests.approve` runs the same checks as publishing and issues in a job; an interrupted issue is continued by the hourly sweep. A voided envelope brings the request back, and approving sends the same document again.
- `signing.provider` is `ket` or `default` (the project's e-signature, #427). The built-in signature page asks for its own code, also after a request verified by code: its evidence is its own.
- The signed PDF is behind the signature page, which has its own check; the status page links there. Signed at a service (#427) there is no such page: the status page names the service that mails the link and serves the file itself (`/signed.pdf`).
- An envelope that ends as `failed` brings the request back as `needs_review` (`failed`, with its `error`) and tells the members of the page's `notify`.

## 17. Agent legal helper

Agent tools in a new `legal` toolset (07 §3, available in the dashboard agent and over MCP), each answer labelled "not legal advice":

- **Draft** a custom template from a prompt (with the variables and signature blocks), or a clause; returned as a draft version with the workspace diff card (07, "Agents' changes are visible").
- **Explain** a clause or a whole document in plain words for a chosen reader.
- **Review a counterparty's redline**: an uploaded DOCX/PDF (text through the file-parser plugin, 04 §25, #163) compared with the template version: deviations listed with clause references, a risk level (low/medium/high) and a suggested response per deviation.
- **Check consistency** between a policy or DPA and the install's facts (§13): e.g. "the privacy policy lists no AI providers but the production env sends prompts to two", missing sub-processors, retention periods that differ from the configured ones, purposes without a legal basis.
- **Fill** a document's variables from the party, the request and the owner's settings, asking for what it cannot find.
- **Summarize** a sub-processor change for the notice email.

Rules: the agent never sends envelopes, signs, approves requests or publishes; those Ops are `confirm: :always` for `:agent`/`:mcp` actors and signing Ops are not exposed to them at all. It reads signer personal data only with an explicit `pii:read` scope on the run (06 §7 agent rules).

As built (Milestone H, #429):

- One Op, `legal_assist.run` (`Ket.Agent.LegalAssist`), with `task` `draft`, `explain`, `review`, `check`, `fill`, `summarize`, in the toolset `legal` for the agent, MCP and REST; not a core tool, so a run finds it with `ops_search`. Every answer has `disclaimer`. One model call in the environment of the document, a second one when the answer does not check out.
- **Checks of the answer.** Drafts pass `Ket.Legal.Render.check/3`; a change to a template comes as find-and-replace edits, so untouched clauses stay byte for byte. Quotes are looked up in the text they name (`verified`), because a review with an invented quote is worse than none. `fill` values pass `vars_schema`; `summarize` must name every changed entry within the 500 characters of the notice's note.
- **`check` compares first without a model** (`Ket.Legal.Consistency`): recipients not named or gone, retention, transfers without a safeguard, missing locations and legal bases. The model only adds statements that contradict the facts, and its failure leaves the first part.
- **Redlines.** `Ket.Legal.Docx` reads DOCX with tracked insertions, deletions, moves, comments, footnotes and endnotes marked in the text; what the file has that is not read (headers, footers, automatic numbers, embedded files) is in `warnings`. It inflates at most `KET_LEGAL_ASSIST_DOCX_MAX_MB`, whatever the zip directory claims. PDFs go through the engine of the `file-parser` plugin (`FileParser.extract/3`) without its cache: a counterparty's contract is not kept. A file over a limit (`KET_LEGAL_ASSIST_MAX_PAGES`, `KET_LEGAL_ASSIST_MAX_KB`) is refused, never cut. An agent run has no file upload, so a member pastes the text there; REST and MCP take the file.
- **`save`** runs `legal_templates.create`/`.update` or `legal_documents.update` as the caller, not when the draft or the values changed since the model was asked. `fill` changes a value only when the request names the variable. For the agent it is a card in propose and auto, refused in ask and dry run; for MCP `confirmation_required`. `legal_templates` has `draft_note`: the change summary becomes the note of the version the draft is published as.
- **Personal data** is hidden from the model unless `include_personal` is set and the caller holds `pii:read`; the dashboard agent never does (07 §5.14).
- The refusals are the gate of 07 §4.7: publishing, voiding, announcing, approving and rejecting answer `confirmation_required`. A test over the registry holds the same for the send and signing Ops of #426 and #428.

## 18. Ops (legal)

| Op | Permission | Notes |
|---|---|---|
| `legal_templates.list`, `.get`, `.versions`, `.diff` | `legal:read` | |
| `legal_templates.create`, `.update`, `.publish`, `.duplicate`, `.delete`, `.preview` | `legal:write` (`delete`: `legal:delete`) | built-in templates are read-only; duplicate them to edit |
| `legal_parties.list`, `.get` / `.create`, `.update`, `.delete` | `legal:read` / `legal:write` (+ `pii:read` for contact details) | |
| `legal_documents.list`, `.get`, `.versions`, `.download` | `legal:read` | `download` is a sensitive read (audited) |
| `legal_documents.create`, `.update`, `.render`, `.create_from_pdf`, `.archive` | `legal:write` | `render` makes a new version |
| `legal_documents.publish`, `.unpublish`, `.void`, `.public_url` | `legal:admin` (`public_url`: `legal:read`) | publish: `confirm: :always` for agent/MCP |
| `legal_facts.get`, `legal_facts.diff` | `legal:read` | §13 snapshot and its change since a version |
| `subprocessors.list` (the generated list with overrides), `subprocessors.update_entry`, `subprocessors.publish_notice` | `legal:read` / `legal:write` / `legal:admin` | `publish_notice` emails subscribers (always confirmed) |
| `subprocessor_subscribers.list`, `.remove` | `legal:read` (+ `pii:read`) / `legal:write` | |
| `ropa.get`, `ropa.export`, `ropa.update_manual` | `legal:read` / `legal:write` | |
| `legal_envelopes.list`, `.get`, `.trail`, `.verify` | `legal:read` | |
| `legal_envelopes.create`, `.update`, `.send`, `.remind`, `.void`, `.countersign` | `legal:admin` | `send`, `void`: always confirmed for agent/MCP; `countersign` is member-only (step-up), never agent/MCP |
| `legal_settings.get`, `legal_settings.update` | `legal:read` / `legal:admin` | seal upload and signing authorities |
| `legal_request_pages.list`, `.get`, `.embed_code` / `.create`, `.update`, `.publish`, `.close`, `.preview`, `.delete` | `legal:read` / `legal:admin` | |
| `legal_requests.list`, `.get` / `.approve`, `.reject`, `.mark_spam`, `.resend_verification` | `legal:read` (+ `pii:read`) / `legal:admin` | |
| `legal_assist.run` | `legal:read` (+ `legal:write` to save drafts) | §17 tools for REST callers |
| `legal.verify_hash` | public (rate-limited) | §14.5 verification page |

The public signing, request and policy endpoints are not member Ops; they are rate-limited public routes on the `KetWeb.Public` family (14 §16.1). Scripts: `utils.legal.documents(…)`, `.issue(…)` and `.status(…)` with capability `legal: "read" | "write"` (no send, void or sign from scripts; sending stays a member action unless a member pre-approves a template for scripted sending with `legal_templates.update` `script_send: true`, which allows `utils.legal.send(…)` for that template).

As built (Milestone H, #424): `legal_templates.*`, `legal_parties.*`, `legal_documents.*` without publish, unpublish, void and public_url (#425, #426), `legal_documents.diff` in addition, `legal_facts.*`, and `legal_settings.get`/`.update` for the company facts, locale and paper. Documents are addressed by id or number, templates by id or key. `legal_parties.delete` and `legal_templates.delete` need `legal:delete` (org owner and admin). Without `pii:read`, people read as `•••` in the text and the PDF is refused; `legal_documents.download` is audited, and so is each use of its link. `utils.legal.issue` renders at once and returns the document with its `sha256`; `utils.legal.send` and `script_send` come with #426.

As built (Milestone H, #425): `legal_documents.publish`, `.unpublish`, `.void`, `.public_url`, `subprocessors.list`, `.update_entry`, `.publish_notice` (with `dry_run`), `subprocessor_subscribers.list`, `.remove`, `ropa.get`, `.export`, `.update_manual` and `legal_requests.list`, `.get`, `.approve`, `.reject`. `reprompt` and `set_banner_link` of a publish change the consent banner, so they also need `compliance:admin`. `legal_documents.get` returns `facts_changes`, and the list marks `facts_changed`. Webhooks: `legal_document.published`, `legal_document.facts_changed`, `legal_request.received`, `subprocessors.changed`.

As built (Milestone H, #426): the `legal_envelopes.*` Ops above plus `.download` (audited, a step of the trail) and `.request` (`legal:write`, REST and scripts: create and send in one, only for templates with `script_send`; `utils.legal.send`). `legal_settings.set_signature` and `.set_seal` are REST only and need the password again; `.delete_signature` and `.delete_seal` in addition. `script_send` is set by a member with `legal:admin`, on any template. A model cannot pass a signer's `access_code`. `legal.verify_hash` is `GET /api/v1/legal/verify/:sha256`. Webhook events `legal_document.signed`, `.declined`, `.signature_expired`. Publishing and `legal_documents.void` are #425; the dashboard is #430.

As built (Milestone H, #427): `legal_envelopes.signing_url` (`legal:write`, REST only, audited) for embedded signing at a vendor; `provider`, `embedded` and `return_url` in `.create`, `.update` and `.request`; `file: certificate` in `.download`; `esign_provider` in `legal_settings.update`.

As built (Milestone H, #428): `legal_request_pages.*` and `legal_requests.mark_spam`, `.resend_verification`; publishing, approving and rejecting are always confirmed for agents. `legal_requests.approve` takes the message of the signing email in `answer`, `.reject` needs a reason there for documents. `legal_request_pages.preview` lists what stops publishing. Webhook event `legal_request.needs_review`; `legal_request.received` of a document is sent once the address is proven. The dashboard builder and inbox are #430.

# Part D — Annotations (H, feature 12)

## 19. Model

`annotations` (`ann_`, app DB): `project_id`, `env_id` (null = every env of the project), `scope` (`project` | `dashboard` | `insight`), `scope_id` (`dsh_` or `ins_`), `starts_at`, `ends_at` (null = a moment), `text` (≤ 1 000 characters, inline Markdown: bold, italics, links, code), `kind` (`manual`, `deploy`, `release`, `flag`, `experiment`, `incident`, `broadcast`, `script_deploy`, `ai_routing`, `grafana`, `api`), `source` (`member`, `api`, `sdk`, `script`, `cli`, `auto`, `grafana`), `source_ref` (the entity it describes, unique per kind for automatic ones), `tags`, `color` (one of the 8 palette tokens; kinds have defaults), `created_by`, `hidden_at` (hide an automatic one without deleting it), `grafana` (`{integration_id, grafana_id, updated}` per synced install), timestamps.

- **Scopes.** A `project` annotation shows on every time chart of the project (filtered by env when set); `dashboard` on every tile of that dashboard; `insight` on that insight wherever it is shown (its page, tiles, exports, embeds).
- **Automatic annotations.** `Ket.Annotations.Auto` subscribes to the outbound webhook event bus (08 §3.3, the same events Grafana push uses in 12 §7.4) and writes one row per event with `source = 'auto'` (upserted by `(kind, source_ref)`, so retries never duplicate):

| Kind | From | Shape |
|---|---|---|
| `deploy`, `release` | release deploy markers (`releases.deploys`), new releases (06, 14 §5) | moment, env of the deploy |
| `flag` | flag state, rollout and variant changes (05) | moment; text names the flag and the change |
| `experiment` | experiment start, stop, conclude | moment per event; a running experiment also as a range on its own insights |
| `incident` | alert incidents (12 §4.2) | range opened → resolved (open ranges end "now" while firing) |
| `broadcast` | broadcast runs (§6.3) | range from the first to the last send of the run |
| `script_deploy` | script deploys, rollbacks, canary steps (03) | moment |
| `ai_routing` | AI routing and alias changes (04) | moment; off by default |
| `infra` | infrastructure changes in Cloudflare audit logs: WAF rules, DNS records, cache purges (28 §11.1) | moment |

- **Per-kind toggles.** `annotations.settings` per project with env overrides: each kind on or off (default on except `ai_routing`), the envs it applies to (default: production-kind envs for `deploy`, `flag`, `script_deploy`; all for the rest). Turning a kind off hides its rows (they stay and come back when it is turned on). Members can additionally hide single automatic annotations.
- **Retention.** Manual and API annotations are kept until deleted; automatic ones for 2 years (setting), then pruned.

## 20. Writing annotations

- **Ops**: `annotations.list` (scope, kinds, range, env, tags, text search, `include_hidden`), `annotations.get`, `annotations.create`, `annotations.update`, `annotations.delete` (undo: inverse create), `annotations.hide`, `annotations.unhide`, `annotations.settings_get`, `annotations.settings_update`. Permissions per 07 §3.1: `insights:read` / `insights:write`; settings need `insights:admin`. `insights.run`, `insights.query` and `dashboards.get` accept `include: ["annotations"]` and return the annotations that overlap the result's range, so MCP clients, the agent's "explain this chart" (#113) and exports see them.
- **Server SDKs**: `ket.annotations.create({ text, at, endAt?, env?, scope?, tags? })` and `list` in the Node, Go, Elixir and JVM server SDKs (sk), so a CI step marks a launch.
- **CLI**: `ket annotate "<text>" [--at <time>] [--end <time>] [--env <env>] [--tag <tag>]…` and `ket annotations list`; documented recipes for GitHub Actions, GitLab CI and Kubernetes rollouts.
- **Scripts**: `utils.annotations.create/list/update/delete` with capability `annotations: "read" | "write"` (included in `capabilities("all")`); e.g. an `incidents` handler that writes a range with context.
- **Webhook events**: `annotation.created`, `annotation.updated`, `annotation.deleted` (manual and API ones only, so automatic annotations do not echo events they came from).

As built (Milestone H, #431): `Ket.Annotations` (tables `annotations` and `annotation_settings`, both in the project backup class), `Ket.Annotations.Auto` and the Ops `Ket.Ops.Annotations.*`. Decisions the plan left open or changed:

- **Columns.** Two more than §19: `open` (an automatic range still running: a firing incident or a sending broadcast run; the API shows its `ends_at` as now) and `url` (an http(s) link to what it marks, e.g. the deploy). `color` is one of `chart-1`..`chart-8` (default per kind). `hidden_by` records who hid it. `source_ref` is unique per `(project, kind)`.
- **The bus.** Auto listens to the telemetry event `Ket.Webhooks.Dispatch` emits after a fan-out commits (the one event alert rules use), keyed by the entity or by the event id, which is the same on every retry, so a redelivered event writes nothing new. The bus lacked most of §19's sources, so new webhook events were added (each also deliverable to endpoints): `release.deployed` (env), `release.created` (org event, its project in the object, every env), `flag.changed` (any state change of an existing flag in an env: enabled, rules, rollout, variants; `change` names the fields), `script.deployed` (deploys and rollbacks; canary steps reuse `script.canary_*`), `incident.firing` / `incident.resolved` (the incident range; not offered to event alert rules, so an incident cannot trigger itself) and `ai.routing_changed` (rule create, update, delete, reorder and alias targets). Experiments use `experiment.started`, `.stopped` and `.concluded`, broadcasts `broadcast.run_started` → `.run_completed` / `.run_failed`. Not built: the running experiment as a range on its own insights (needs the experiment's insight list).
- **Toggles.** `annotations.settings_update` takes `kinds` (`{kind: {enabled, envs}}`, merged per kind; null drops a kind's override) and `retention_days` (30..3650, default 730). Automatic rows are always written; the toggles and env lists decide visibility at read time, so turning a kind on shows its history. Pruning is the daily `Ket.Annotations.Jobs.Prune` (03:47); open ranges are never pruned.
- **Automatic rows** cannot be edited or deleted through the Ops (`conflict`): they are hidden.
- **Writers.** A member writes kind `manual` (source `member`); keys, SDKs, the CLI and scripts write kind `api` (source `api`, `sdk` for an `sk` key unless given, `cli`, `script`). `env_id` omitted is the calling `sk` key's or script's env, null every env. An env-bound key may name its project `current` in any project route (`/api/v1/projects/current/annotations`), which the SDKs use. The `annotation.*` events are org events (an annotation may be project-wide).
- **SDKs and CLI.** `annotations.create` / `list` in `@ket/js` (`ket.annotations`), Go (`client.Annotations`), Elixir (`KetSdk.Annotations`) and the JVM server SDK (`ket.annotations`); `ket annotate` (`--env all` for every env, `--link` for the url, `--tag` repeated) and `ket annotations list`. The CI recipes are left for the docs row.
- **Scripts.** The capability `annotations` (`"read"` lists, `"write"` also creates, updates and deletes) maps to the bridge ops `annotations.*`, which run with the insights permissions of their Ops.
- **`include: ["annotations"]`** returns the visible annotations overlapping the result's range (the date range, or a dashboard's `range` / `date_from` / `date_to`, a day wider on each side; at most 200, oldest first): project-wide ones, the dashboard's and its tiles' insights' on `dashboards.get` (which also takes `env_id`, `from` and `to`), the insight's on `insights.run`.
- The UI (§22) and the Grafana sync (§21, state in the `grafana` column) came with #432.

## 21. Two-way Grafana sync (extends #239, 12 §7.4)

- **Capabilities.** The `grafana` kind keeps `annotation_sink` and gains `annotation_source`. One install setting `annotations`: `push` (default, as #239), `pull`, or `both`; filters (kinds to push, Grafana tags to pull, dashboard UID or organization-wide).
- **Push.** Ket annotations of the selected kinds (manual ones included) are created with `POST /api/annotations {time, timeEnd?, tags: ["ket", "ket:<env>", "ket:<kind>", "ket:id:<ann_id>", …tags], text, dashboardUID?}`, updated with `PATCH /api/annotations/:id` and deleted with `DELETE /api/annotations/:id` ([API](https://grafana.com/docs/grafana/latest/developers/http_api/annotations/)); the returned id is stored on the row.
- **Pull.** Grafana has no annotation webhooks **[verify]**, so a poller (`isr_` run, every 60 s, configurable ≥ 15 s) reads `GET /api/annotations?from=<now−7d>&to=<now+1d>&type=annotation&limit=…&tags=…` (and `dashboardUID` when set), diffs by Grafana id and `updated` **[verify the `updated` field in responses]**, and creates, updates or deletes Ket annotations (`kind = 'grafana'`, `source = 'grafana'`, scope `project` or the env the install is bound to). A wider backfill window is available on demand.
- **Loops.** Rows pushed by Ket carry `ket:id:<ann_id>`; the poller treats them as Ket's own and applies only edits made in Grafana after Ket's last push (text, time, tags). A Grafana-origin annotation edited in Ket is pushed back to its Grafana id. Deletes follow the side that owns the row (Ket-origin rows deleted in Grafana are hidden in Ket, not deleted, and the member sees "deleted in Grafana").
- **Data source.** The Ket Grafana data source plugin (#240) gains annotation queries (Grafana's annotation editor can show Ket annotations without the sync).

As built (Milestone H, #432): `Ket.Integrations.Annotations` (push), `Ket.Integrations.AnnotationPull` (pull) and the HTTP calls in `Ket.Integrations.Kinds.Grafana`. Decisions the plan left open or changed:

- **Settings.** `annotations` (`push` default, `pull`, `both`), `annotation_kinds` (default every kind but `ai_routing`), `annotation_tags`, `dashboard_uid`, `tags`, `poll_interval_s` (15..86400, default 60) and `annotation_window_days` (1..90, default 7). The `events` setting of #239 is gone, and so is its bus mapping: deploys, releases, flags, incidents and script deploys are the automatic rows of `Ket.Annotations.Auto`. Only incidents of organization and instance alert rules, which have no project, are still posted one by one.
- **Push.** Every write of a row emits `[:ket, :annotations, :changed]`; one `Jobs.Annotate` job per install and row reads the row as it is then and makes Grafana match, so retries and out-of-order jobs are harmless. A claim in the row's state keeps two jobs apart, and a create first searches Grafana for the `ket:id:` tag, so a lost answer never duplicates. `PATCH` carries only the changed fields. Only project-scoped rows are pushed; hidden rows and rows of a deselected kind are deleted in Grafana. A row's job never gives up: after 8 attempts it tries hourly, also for a disabled install that has the row, since the job of a deleted row is the only place left with its Grafana id. Every run, the live poll included, also queues the rows whose content or visibility differs from what Grafana has, and up to 1000 it never had; a run a member starts runs all waiting jobs at once.
- **Pull.** Answers carry `updated` (checked in Grafana v12.1.1's source) and there is no webhook. The merge is three-way per field (`text`, `at`, `tags`) against `seen`, the content both sides agreed on last: a field changed on one side is taken, changed on both the later edit wins. Reading has no paging, so a full answer (1000) is split into two windows. A row missing from the answer is asked for by id (at most 50 per run) before it counts as deleted, so a changed filter, dashboard or window deletes nothing. When several are gone and nothing else of that dashboard (or of the organization) can be read, the poll changes nothing and fails with the permission to check, because Grafana may answer 404 for what a token may no longer read **[verify]**; a run a member starts applies it.
- **Deletes.** Ket's row deleted in Grafana: hidden with `hidden_by` `grafana`, state `deleted`; unhiding creates it again. Grafana's row deleted in Grafana: deleted. Grafana's row hidden in Ket: stays in Grafana.
- **Scope.** An env install writes what it pulls into its env, a project install into the project (`env_id` null); an organization install only pushes and says so when asked to pull. A wider range is `integrations.backfill`.
- The data source plugin's annotation query came with #240 (`packages/grafana-datasource/pkg/plugin/annotations.go`).

## 22. Annotations in the UI

- **Charts.** Every time-series chart (`ChartFrame`/`TimeSeries`, insights, dashboard tiles, the AI, crash and web analytics pages that draw time series) draws moments as hairline vertical markers and ranges as a faint band in the annotation's color, with a 16 px lane under the x-axis holding kind icons; several in one pixel column cluster into a count badge. Hover shows a card (text, kind, author or source, time, links to the entity, "Open in Grafana" for synced ones); click pins it.
- **Creating.** "Add annotation" in the chart's overflow menu, a click on the lane (a moment at that time) or Shift + drag on the plot (a range); a comment-sized popover with the text, scope (defaults to the chart's insight on an insight page, the dashboard on a dashboard, editable to project), env and tags; Enter saves. Shortcut `A` on a focused chart.
- **Toggles.** A dashboard and insight toolbar toggle "Annotations" with a kind filter (stored in the URL), and per-kind settings under project settings → Annotations (§19) with env overrides.
- **List.** `/annotations`: a `DataGrid` of annotations (time, kind, text, scope, env, source, author) with the usual filters and bulk hide/delete; rows open the chart range they mark.
- Reduced motion: none of this animates beyond the shared popover motion.

As built (Milestone H, #432): `apps/web/src/lib/annotations.ts` (placing, clustering, URL state) and `apps/web/src/components/annotations/` (provider, chart layer, card, form, toggle). Decisions the plan left open or changed:

- **Layer.** `TimeSeries` calls one hook, `useAnnotationLayer`, so every time-series chart has it, without a prop, inside the environment routes' `AnnotationsProvider`; `AnnotationScope` names the dashboard or insight. Lines and bands lie over the plot. A chart reads the newest 1000 annotations of the kinds shown and says so when there are more. The lane is 20 px, its height is reserved while annotations load and when they are off, so nothing shifts. Charts under 120 px draw lines and bands only. Icons closer than 24 px become a count whose card lists all of them. Share and embed pages have no provider and draw none, nor do server-rendered exports (Later, #622).
- **Creating.** "Add annotation here" in the chart's context menu and point menu (`A`), "Add annotation…" in the toolbar button's menu and the tile menu, a click or a drag on the lane, Shift and drag on the plot. Times snap to the chart's buckets, with Alt they are exact.
- **Toggle.** `?annotations=off` or a comma list of kinds; absent is all. On insights, dashboards and the metric editor.
- **List.** `/annotations` in Product analytics. A row opens its insight, its dashboard, or page views around its time. Bulk hide, show and delete are one Op call per row, five at a time; the selection bar covers the filters, so the table does not move.
- **Settings.** `/settings/annotations`; the Grafana install's page has an Annotations section (direction, kinds, tags, interval, last pull), its fields are in the integration's form.

# Part E — Common

## 23. Data model summary

### 23.1 Analytics (ClickHouse, DuckDB and Doris; parity per 11 §4)

Each migration carries the ch-row-policy headers; DuckDB uses the 11 §4 type mapping and `INSERT OR REPLACE` keys, Doris the Unique Key model where CH uses `ReplacingMergeTree`.

```sql
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS ket.broadcast_recipients {on_cluster}
(
  env_id     UUID,
  run_id     UUID,                         -- bcr_
  journey_id UUID,                         -- jrn_ (the broadcast)
  user_id    UUID,
  phase      LowCardinality(String),       -- holdout | test | remainder | all
  variant    LowCardinality(String),       -- '' for remainder until the winner is known
  slot_at    DateTime64(3, 'UTC'),
  planned_at DateTime64(3, 'UTC'),
  retention_days UInt16
)
ENGINE = {engine}
PARTITION BY toYYYYMM(planned_at)
ORDER BY (env_id, run_id, slot_at, user_id)
TTL toDateTime(planned_at) + toIntervalDay(retention_days);

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS ket.audience_list_members {on_cluster}
(
  env_id    UUID,
  list_id   UUID,                          -- aul_
  import_id UUID,
  user_id   UUID,
  id_hash   FixedString(32),               -- sha256 of the normalized identifier, never the identifier
  attrs     Map(String, String),           -- list columns usable as list.<column> in templates
  added_at  DateTime64(3, 'UTC')
)
ENGINE = {engine}
ORDER BY (env_id, list_id, import_id, user_id);

-- ket:sql_exposed: true
-- ket:dsr exempt=no-subject-data (campaign-level spend from ad platforms; no user identifiers)
CREATE TABLE IF NOT EXISTS ket.ad_spend {on_cluster}
(
  env_id        UUID,
  source_id     UUID,                      -- ads_
  date          Date,                      -- the platform's reporting day in the account time zone
  platform      LowCardinality(String),
  account_id    String,
  campaign_id   String, campaign_name String,
  ad_group_id   String, ad_group_name String,
  ad_id         String,
  utm_source    LowCardinality(String), utm_medium LowCardinality(String), utm_campaign String,  -- from uploads/tables/scripts when given
  utm_content   String, utm_term String,
  currency      LowCardinality(String),
  spend_micros  Int64,                     -- account currency
  spend_reporting_micros Int64,            -- env reporting currency (FX at import, §9.5)
  impressions   UInt64,
  clicks        UInt64,
  platform_conversions Float64,
  platform_conversion_value_micros Int64,           -- account currency (§9.8)
  platform_conversion_value_reporting_micros Int64, -- env reporting currency, for reported ROAS
  imported_at   DateTime64(3, 'UTC'),
  version       UInt64
)
ENGINE = {replacing_engine}(version)
PARTITION BY toYYYYMM(date)
ORDER BY (env_id, source_id, date, campaign_id, ad_group_id, ad_id);
```

| Change | Notes |
|---|---|
| `deliveries.run_id` (UUID, zero default), `variant` (`LowCardinality(String)`), `link_index` (UInt16, 0 = none), `machine_open` (Bool) | §6; added by migration, no sort-key change; a skip index on `run_id` (CH `bloom_filter`, Doris bitmap, DuckDB none) |
| `ad_spend` | §9; `sql_exposed` so the SQL editor and custom insights read spend (per-env views as usual). No entity tables: campaign names ride on the spend rows, and the audit (§10.6) works from spend and sessions |
| `broadcast_recipients`, `audience_list_members` | §4.2, §7.1; not exposed in the SQL editor (recipient lists), DSR erase by `user_id` |

### 23.2 App DB (Postgres, SQLite, Turso; adapter-neutral per 01 §5.3)

| Table | Id | Notes |
|---|---|---|
| `broadcast_runs` | `bcr_` | §3: journey, version, status (`planning`, `scheduled`, `sending`, `deciding`, `waiting_for_winner`, `completed`, `cancelled`, `failed`, `empty`), counts per phase/variant/slot, winner, decision data, timestamps |
| `journeys.draft` / `journey_versions.graph` | | gain the `broadcast` block (§3); node type `send_broadcast` |
| `audience_lists` | `aul_` | §4.2 |
| `ad_spend_sources` | `ads_` | §9.1 (kinds, `api_version`, `conversions`, `column_map`, `file`, `table`, `template`, encrypted `script_state`); object-store credentials in the vault under the source |
| `ad_campaign_maps` | `acm_` | §10.2 |
| `legal_*`, `subprocessor_subscribers` | `lgt_`, `lgp_`, `lgd_`, `ldv_`, `lge_`, `lgs_`, `lrp_`, `lrq_`, `sps_` | §12 |
| `annotations` | `ann_` | §19 (indexes: `(project_id, starts_at)`, `(scope, scope_id)`, unique `(project_id, kind, source_ref)` where `source_ref` is set) |
| settings | | env `messaging.sto` (§7.3); env `ad_spend` (§10.7: source aliases, goals, KPIs); project `annotations` (§19); project `legal_settings` (§12) |

Objects (`Ket.Storage`): list uploads and unmatched files (7 days), spend uploads (7 days), legal PDFs, signature images and uploaded PDFs (encrypted, kept with the document).

As built (Milestone H, #424): plus `legal_template_versions` (§12); all legal tables are in the backup registry.

## 24. Permissions

- New permission resource **`ad_spend`** (`read`, `write`, `delete`; 01 §4.5): spend is financial data, so it has its own grant. Defaults: `analyst` read; `developer` read and write; `project_admin`, org `admin` and `owner` all.
- New permission resource **`legal`** (`read`, `write`, `delete`, `admin`; 01 §4.5): `admin` sends envelopes, countersigns, publishes policies and request pages and manages signing authorities and the seal. Defaults: org `owner` and `admin` all; `project_admin` read and write; others none. Counterparty contact details and signer data also need `pii:read`.
- Broadcasts use `messaging:*` (05); annotations `insights:*` (07 §3.1; settings `insights:admin`).
- Script capabilities: `adSpend: "read" | "write"`, `legal: "read" | "write"`, `annotations: "read" | "write"`; all three are included in `capabilities("all")` (R-26).

## 25. Privacy, PII and DSR

- **Broadcast recipients** and **list members** hold user ids only (identifiers hashed); both are registered in the DSR store registry (`ch:broadcast_recipients`, `ch:audience_list_members`) and erased by `user_id`. `deliveries` keeps its existing registration. Created profiles from lists record their consent basis; `opt_out_sale` and `marketing` denial (14 §14.1) exclude a user at send through the pipeline's consent step.
- **STO** reads engagement events only inside the planning query and stores nothing per user beyond the slot.
- **Ad spend** holds no personal data (campaign aggregates).
- **Legal**: counterparty contacts and signer data are business contact data of the owner's customers, encrypted at rest, masked without `pii:read`. A DSR naming a signer's email exports their signer rows and trail and keeps them on erasure under the legal-claims exemption (GDPR Art 17(3)(e)), recorded in the DSR report as "retained: signed agreement"; request-page requests that never led to a signature are erased. IPs in the trail are kept for the life of the document (evidence), encrypted; the retention of void, declined and expired envelopes is 1 year (setting). Store registrations: `app:legal_signers`, `app:legal_requests`, `app:legal_parties`, `app:subprocessor_subscribers`.
- **Annotations** may contain free text written by members; they are not scanned for PII (members are trusted, R-1) but `text` is included in DSR text search like other member-written notes.
- **Public pages** (signing, requests, policies, verification) follow 14 §19–§20: rate limits, no enumeration, no identity in URLs or logs, strict CSP.

As built (Milestone H, #424): DSR requests name a user, distinct or device id, never an email address, so `app:legal_parties` is not registered as a DSR store: `legal_parties.delete` erases the people of a counterparty. #426 and #428 register their stores once requests can name an email.

As built (Milestone H, #425): the same holds for `app:subprocessor_subscribers` and objections in `app:legal_requests`. Unsubscribing erases the address, `subprocessor_subscribers.remove` the row, and an address nobody confirmed goes after 7 days. Both tables hold the address sealed, plus a keyed hash to find it again.

As built (Milestone H, #426): `app:legal_signers` is not registered for the same reason. Signers' names, emails, signatures, IPs and user agents are sealed values of their rows; voided, declined and expired envelopes are deleted after `signing.retention_days` (365), completed ones stay with their document.

As built (Milestone H, #428): the answers of a request are one sealed value; the address has a keyed hash (limits), the client address too, never the address itself. Rejected, expired and spam requests are erased by the hourly sweep `protection.retention_days` (90) after they ended, with the party they made unless it has other documents, and with their document, its versions, PDFs and envelopes unless an envelope of it was completed.

## 26. Limits (defaults; env or project settings)

| Area | Limit |
|---|---|
| Broadcast | ≤ 8 variants, ≤ 5 channels, ≤ 20 audience parts, audience ≤ 10 000 000 recipients per run, STO window ≤ 7 days, estimate sample 10 000, 1 run planning per env at a time |
| Audience lists | upload ≤ 200 MiB / 2 000 000 rows, ≤ 200 lists per env, URL refresh ≥ 1 h |
| Ad spend | ≤ 50 sources per env, upload ≤ 50 MiB, object-store file ≤ 200 MiB, `upsert` ≤ 10 000 rows per call, restatement ≤ 28 days, sync interval ≥ 1 h, `script_state` ≤ 16 KiB, ≤ 10 goals per report, ≤ 50 aliases per platform, test mapping previews 20 rows; attribution ≤ 500 touchpoints and 500 conversions per user, top 100 paths |
| Legal | template ≤ 256 KiB Markdown, uploaded PDF ≤ 25 MiB, ≤ 10 signers per envelope, envelope expiry ≤ 180 days, request page 5 requests per IP per hour |
| Signing (#426) | `legal_settings.signing`: expiry 30 days (1–180), reminders every 3 days, 3 at most, code 15 min, 5 tries, 10 codes per signer, 10 access-code tries, verified 12 h, 10 signers (≤ 50), attachment ≤ 10 MiB, retention 365 days; pages 2 requests/s per address, burst 40; 200 strokes and 8 000 points per signature |
| Request page (#428) | `protection`: 5 requests per IP and hour, 20 a day, 200 per page and hour, 3 open per address, 3 emails per request, 5 per address and day; form valid 24 h, link 24 h, code 15 min and 5 tries, 7 days to finish, 90 days retention; ≤ 20 documents, ≤ 30 custom fields |
| Annotations | ≤ 200 per chart range (then clustered by day), text ≤ 1 000 characters, Grafana poll ≥ 15 s |

## 27. Dashboard (08, `apps/web/DESIGN.md`)

- **Broadcasts** (`/messaging/broadcasts`, `/messaging/broadcasts/$broadcastId`): the list is a `DataGrid` (status, audience, channels, variants, next or last run, delivered, click rate, goal rate). The composer is a `BuilderLayout` with four steps in one page (Audience, Content, Test, Schedule) and a sticky summary rail on the right with the live count (§4.3), the split and the ETA:
  - Audience: include/exclude rows with a part picker (cohort, filter, list), `any/all` toggle, per-part counts, reachable per channel with suppression reasons;
  - Content: channel tabs, variant tabs (A, B, …) with template pickers and inline overrides, live preview per locale and device;
  - Test: mode (off, split, test then winner), test size slider, metric, decision time, guardrails, fallback, holdout;
  - Schedule: now / at, absolute, recipient local time or send-time optimization with the window, recurrence, throttle.
  - "Review and send" opens a confirmation with the numbers (§8: always confirmed for the agent).
  The run page shows the KPI strip (recipients, delivered, open rate, click rate, goal rate, revenue, unsubscribes), the variant comparison with intervals and probability to be best over time, the winner banner with its reason, series charts, the link table and the click map on the preview, channel split, holdout lift, and recipients (with `pii:read`).
- **Audience lists** (`/messaging/lists`): upload with the mapping step and row preview, results with downloadable unmatched rows, URL lists with schedule and last refresh.

  As built (Milestone G, #421): routes `/messaging/broadcasts` (list), `/messaging/broadcasts/$broadcastId` (composer; tabs Compose and Runs), `/messaging/broadcasts/$broadcastId/runs` and `/messaging/broadcasts/$broadcastId/runs/$runId`; Audience lists is a second tab of the Broadcasts page (one nav item). The list reads `broadcasts.list` with the new `stats: true` input (the latest run's delivered, clicks, click_rate and, with a goal, goals and goal_rate, from one batched analytics query, `Stats.summaries/3`). "Probability to be best over time" is `prob_series` on `broadcasts.stats` (each variant's posterior per series bucket on cumulative counts, open or click rate metrics only). `broadcasts.runs` takes `run` to read one run (the run page). The composer edits the draft's `broadcast` block locally, saves with `expected_rev`, estimates every edit after 400 ms and keeps run time and recurrence on `broadcasts.schedule` (its dry run feeds the review dialog). The click map matches link shares to the rendered preview's links by URL in order. Recipients show user ids (no `pii:read` needed); the unmatched-rows download needs `pii:read`.
- **Ad spend** (`/attribution/spend`, `/attribution/spend/sources`, `/attribution/spend/mapping`, `/attribution/spend/settings`): the ROAS report of §10.3 with the readiness checklist, the editable KPI strip, goal columns with Ket and Platform badges, column presets, group-by tabs (channel, channel and source, platform, source, campaign, ad group, ad, UTM medium, content, term) and the series split; sources: connect an install ("Connect with Facebook" for Meta, the version chip with its sunset warning and Repin), upload, sheet URL, object store, analytics table (each with the column-map editor, constants and the live test-mapping preview), script or "From template" (the §9.7 pack with its secrets form), with freshness and runs; mapping: unmapped spend, suggestions and preview, and the Audit tab with issue chips and the two-list map picker; settings: source aliases per platform (default values marked), goals (event, saved or table, with the revenue and customer flags), KPIs, coverage target. Fixes show a diff, apply in one click and offer Undo; "Review N safe changes" lists the batch.

  As built (Milestone G, #423): four pages with the Report, Sources, Mapping and Settings tabs, and an "Ad spend" tab on the attribution pages for `ad_spend:read`.

  - Report: range, model, `group_by`, split, compare and test-account choices kept in the URL; a low-coverage warning that links to Mapping; the KPI strip from `kpis` with deltas; spend and revenue (or spend per split) over time; a `DataGrid` with goal pairs, revenue, ROAS, cost per customer and the reported columns badged "Platform"; the Unattributed and Unpaid rows.
  - Sources: the #422 sources with a sync action.
  - Mapping: the maps (create, pause, delete, preview in a sheet) and the suggestions with "Create map".
  - Settings: §10.7.

  As built (Milestone G, #544): the readiness checklist is a panel at the top of Report ("N of 6 ready" with one tick per item, the failing items with their fixes, the detected platforms, the passing items in one line) and becomes a "Ready" badge in the header when all six pass; the low-coverage warning shows only while the diagnosis is loading or failed. The audit is a fifth tab, Audit (`/attribution/spend/audit`), not a sub-tab of Mapping: range, one toggle per issue type with its count (`issue` in the URL), a panel per issue with its samples and fixes, the tracking-template hint, and "Map a campaign", the two lists with one filter. A safe fix applies in one click with an Undo toast that runs its inverse (`from_result` keys taken from the Op's answer); "Review N safe changes" lists the batch with each diff and applies it in sequence with one Undo; an unsafe fix links to Sources or the integration. No apply Op: each fix calls its own audited Op.

  The readiness checklist, the Audit tab and the fixes are #544; connecting and uploading stay on the integrations and API surfaces of #422; column presets and in-place KPI editing were not built (the settings page edits the KPIs). Screenshots in `apps/web/e2e/shots.marketing.ts` (`ad-spend*`).

  As built (G leftovers, #542 and #423): the Sources tab's Add menu creates sheet URL, object store and analytics table sources in a sheet with the column-map editor and its live preview (saving waits for a preview without blocking problems); upload, sheet, object store and table rows open their mapping in the same sheet ("Mapping"). The new-insight menu has "Ad spend" for `ad_spend:read`: a builder (`/insights/new?kind=ad_spend`, saved `ad_spend` insights open in it) with group-by dimensions, sources and range on the left and the `ad_spend.query` rows as a table on the right; dashboard tiles draw the same table. No chart type is offered: the tile renders tables only.
- **Attribution explorer** (`/attribution/explorer`): goal picker, models side by side in one table with influenced columns, the model comparison chart, conversion paths with the length filter, and the options of §10.5.
- **Legal** (`/compliance/legal`, project scope): tabs Documents, Templates, Signatures, Sub-processors, RoPA, Policies, Request pages, Settings.
  - Documents: `DataGrid` (type, party, status, version, effective, expires), a document page with the rendered version, version history with diff, facts-changed notice, Send for signature.
  - Templates: Monaco Markdown with Liquid and variable completion, a variables panel from `vars_schema`, live HTML and PDF preview per locale, signature block lint.
  - Envelope editor: signers and order, verification per signer, message, expiry, reminders, the PDF field placer for uploaded PDFs; the envelope page shows the trail as a timeline with hashes and "Verify chain".
  - Sub-processors: the generated list with source chips (integration, AI provider, manual), overrides, the pending diff and "Publish and notify", subscribers.
  - RoPA: activities table with generated and manual rows, export.
  - Policies: privacy, cookie and terms with publish, public URL, version history, the banner re-prompt toggle.
  - Request pages: a builder like the DSR form builder (14 §15): documents, fields, verification, protection, approval, signing, content, look (three-input theme), live server-rendered preview, Get code; the requests inbox.
  - Settings: company facts, signing authorities with their stored signature (drawn or typed, step-up to change), seal certificate, default e-sign provider.
  - The agent legal helper sits in the agent panel with the `legal` toolset; its drafts show the change summary and "Show changes".

  As built (Milestone H, #430): one nav item, Legal (Privacy & compliance, `legal:read`), with ten tabs: the eight above plus Counterparties (`/parties`) and Requests (`/requests`, the inbox; objections to sub-processors are in it too). Components in `apps/web/src/components/legal/`, helpers in `lib/legal*.ts`, texts in `messages/legal.ts`. Decisions the plan left open or changed:

  - Signature boxes are placed only on uploaded PDFs; a rendered document has them where its tags are, so its envelope shows the document itself. pdf.js is not a dependency: `@ket/pdf` (`runtime/render/src/page.ts`) reads the page sizes and cuts out one page, which Chromium's own viewer draws exactly behind the boxes; Firefox and Safari, whose viewers cannot be told where to draw, get a blank page and a link to the page with the boxes drawn in. The dashboard's CSP allows `blob:` frames for this (`frame-src 'self' blob:`). Every box also moves by keyboard and by typed position (WCAG 2.5.7).
  - The template lint is the server's: a refused preview or save names its problems, `lib/legal.ts` finds each one's line and marks it in the editor; those of another language lead there. The "not legal advice" line stands under the editor.
  - Text defaults come from the server: `legal_settings.*` answers `page_texts`, `legal_request_pages.preview` answers `strings`. `theme.logo_data` in `legal_settings.update` and `legal_request_pages.create`/`.update` stores a new logo as `dsr_forms.*` do.
  - The request page builder is made of the panels, preview, texts and publish button of the data request form builder. Preview, publishing and decisions need `legal:admin`.
  - Countersigning is a sheet of its own on the envelope page (step-up, signature, agreement), which also stands for its confirmation.
  - The signing page is #426's, the request pages #428's. Screenshots: `apps/web/e2e/shots.legal.ts` (area `legal`); the public pages with `SIGN_SHOTS=1 pnpm --filter web e2e:sign`. Tests: `legal.test.tsx`, `legal-placer.test.tsx`; their answers start from the examples in `ket.json`.
- **Signing page** (public, server-rendered by Phoenix like 14 §16.1, three-input theme from the project): document view, verification code, consent, typed or drawn signature (a small JS island for drawing, ≤ 12 KB gz), decline; accessible without a mouse (typed signature path), RTL-safe.
- **Annotations**: §22, plus project settings → Annotations (kind toggles with env overrides, retention) and the Grafana install's annotation tab (direction, filters, last poll).
- **Constraints.** No page descriptions (owner rule). Vitest with the mocked API; Playwright screenshot reviews in light and dark at 1280 and 1024 (and the signing and request pages at 390 px).

## 28. Test plan (fakes for vendor APIs only)

- **Broadcasts.**
  - Audience resolution on ClickHouse, DuckDB and Doris: union, intersection, exclusion, limit sampling and identity merge give the same recipients on all three; list uploads (encodings, delimiters, XLSX, invalid rows, matching, `create_profiles` with consent records).
  - Assignment: deterministic per run, weights within ± 1 % on 100 000 synthetic users, holdout never receives a send.
  - Auto-winner: fixture outcomes with a clear winner, no winner (each fallback), a guardrail breach, `min_per_variant` not reached, manual override; the remainder gets the winner's content.
  - STO: synthetic engagement histograms give the expected slots in the user's time zone; users below `min_signals` get the audience best hour; DST transitions; quiet hours defer.
  - Sending: a chaos test kills jobs nodes mid-run and asserts no duplicate and no lost sends (idempotency key per run, user, channel); pause/resume/cancel; `first_reachable` falls through channels.
  - Stats: goldens from fixture deliveries and events (opens with machine opens, clicks per link, bounces, unsubscribes attributed through tokens, goal conversions and revenue in window, holdout lift) on all three backends.
- **Ad spend.**
  - `Ket.Test.FakeAds` (a Bandit server in the test suite) serves Google Ads `searchStream` (streamed batches, partial failure), Meta insights (paging, async report runs, rate-limit headers) and LinkedIn adAnalytics (version header required, element cap) built from documented examples; auth headers checked; restatement windows replace rows; backfill resume.
  - Uploads per preset; script sources through `utils.adSpend.upsert` in a script test; FX conversion and recompute.
  - Mapping rules in order (manual, id, name, platform) and the report goldens (spend, conversions, cost per conversion, revenue, ROAS, Unattributed and Unpaid rows) per attribution model on all three backends.
  - R-41b connection: the fake Meta OAuth dialog and token endpoint (code exchange, `fb_exchange_token`, refresh in the last 7 days, a failed refresh turns the install degraded); version pins (a source 30 days before a fixture sunset turns degraded and fires the webhook; `repin` keeps the old pin when the new version's `test/2` fails; a migration repins a dropped version); LinkedIn groups roll campaigns up into `campaign` and creatives into `ad`.
  - Object stores and tables: a Bandit fake object store answering S3 (SigV4, list and get, for S3, R2 and GCS HMAC) and Azure Blob (Shared Key) with CSV, XLSX, JSON and NDJSON fixtures; ETag skips, `latest` vs `all`; table sources with column, constant and expression maps on all three backends; `test_mapping` returns the documented preview and errors and writes nothing.
  - Script pack: each of the six templates runs in a script test against `Ket.Test.FakeAds` routes built from the platforms' documented examples (TikTok, Microsoft Ads report submit/poll/download, Reddit, Snapchat, Pinterest with a rotated refresh token kept in `setState`, X with OAuth 1.0a signatures checked), paging and backoff included.
  - Matching: source aliases (defaults, case, duplicates rejected), `fbclid` paid only with a paid `utm_medium`, id matches at `ad_group`/`ad` through `utm_term`/`utm_content`.
  - Report: several goals with one revenue and one customer goal, table goals with and without a person column, `cost_per_customer`, reported columns from §9.8 fixtures (Meta omni action types not counted twice), every `group_by` with "—" on the side that has no key, `split_by`, compare deltas, and the test-account filter removing fixture test users, on all three backends.
  - Attribution: `linear`, `time_decay` and `position_based` goldens on all three backends with credits summing to 1 for n = 1, 2, 3 and 10, the 500 caps; explorer goldens for `attribution.compare` (influenced counts) and `attribution.paths` (folded repeats, length filter, repeat-conversion toggle).
  - Audit and diagnose: one fixture per issue type, readiness items passing and failing, platform detection from click ids, each fix applied through its Op and undone, the safe batch; `ad_spend.diagnose` through MCP returns the same result as REST.
- **Legal.**
  - Template render goldens per built-in type and locale with the facts snapshot; strict Liquid errors; signature-tag lint.
  - Facts: sub-processors from a fixture install (integrations, AI providers, messaging, backups, obs, manual), change diff and notices with the objection window; RoPA and cookie policy from fixture consent configs.
  - `legal-pdf` render is byte-stable for a version (golden hashes); stamping and the certificate page; PAdES seal verified with a PDF signature validator in the test (the `@signpdf` verify path or `pdfsig` when installed).
  - Built-in signing end to end: link plus code, wrong code limits, access code, decline, sequential and parallel order, expiry, reminders, member step-up, auto-countersign; the trail chain verifies and a tampered row fails; the final hash anchors in the audit log; the verify page answers for the exact file and not for a modified one.
  - `Ket.Test.FakeESign`: DocuSign (JWT token exchange, envelope create with anchors, Connect HMAC), Dropbox Sign (text tags, callback hash and reply body), Documenso (v2 and v1 paths, secret header), OpenSign (create, status); completion downloads, hashing and storage.
  - Request page without JavaScript (Floki on the server-rendered pages) and with it (Playwright): verification, domain match, Cap, auto and review approval, status page, subscription double opt-in, objection.
  - Agent: eval cassettes for draft, explain, redline review and consistency check; refusals for send, sign and publish.
- **Annotations.** Ops and scopes; automatic rows per kind from fixture webhook events, idempotent on redelivery; toggles hide and restore; SDK smoke tests (Node, Go, Elixir, JVM) and CLI; script `utils.annotations`; Grafana two-way sync against a fake Grafana (push create/update/delete, poll diff, loop prevention, deletes per owner side, the data source annotation query); chart rendering of moments, ranges and clusters in Vitest with screenshot review.
- **Common.** plan-types and hooks-dts green after the script types land in both `.d.ts` copies; plan-registry green with the new prefixes and resources; ch-row-policy green on the new tables; three-backend parity tests for every new query.

## 29. Docs (markdown, R-4)

- `docs/guides/broadcasts.md`: audiences and lists, channels and fallbacks, A/B tests and the winner rules, holdouts and lift, send-time optimization and local time, stats definitions (machine opens), recurrence.
- `docs/guides/ad-spend-and-roas.md`: connecting Google Ads, Meta (OAuth app or system-user token) and LinkedIn (creating the developer apps, scopes, tokens), API versions and repinning, upload presets, sheet URLs, object-store and table sources with column maps, the script source pack (one section per platform: app setup, secrets, limits), tracking templates per platform so ids map (campaign, ad group and ad), source aliases and the `fbclid` rule, the mapping rules, goals, platform-reported numbers, the report, the readiness checklist, the audit and `ad_spend.diagnose`; `docs/guides/attribution-models.md`: the six models with worked examples, lookback, the explorer and conversion paths.
- `docs/guides/legal-documents.md`: templates and variables, generated documents and their facts, publishing policies, sub-processor notices, RoPA; `docs/guides/e-signature.md`: built-in signing, verification, the trail, the seal and verification page, what kind of signature it is, the four e-sign kinds; `docs/guides/legal-request-page.md`. Every page carries the "not legal advice" note; the compliance kit index (06 §5.13) links them.
- `docs/guides/annotations.md`: manual and automatic annotations, kinds and toggles, SDK, CLI and CI recipes, scripts, Grafana two-way sync.
- Generated references pick up the new Ops, webhook events and script APIs (#121).

## 30. Scripts (types)

Types (added to `packages/script-types/index.d.ts` and the 03 §7 block together by the build rows; shown here unchecked until then; hooks-dts stays green because none of these are hooks):

```ts nocheck planned script API (R-41, R-41b): lands in packages/script-types/index.d.ts and the 03 §7 block with #422, #423, #540, #544 and #431, and the legal part with #424
interface AdSpendRow {
  date: string;                 // YYYY-MM-DD, the platform's reporting day
  spend: number;                // in `currency` major units
  currency?: string;            // default: the source's currency
  platform?: string; accountId?: string;
  campaignId?: string; campaignName?: string; adGroupId?: string; adGroupName?: string; adId?: string;
  impressions?: number; clicks?: number;
  platformConversions?: number; platformConversionValue?: number;  // value in `currency` major units (§9.8)
  utmSource?: string; utmMedium?: string; utmCampaign?: string; utmContent?: string; utmTerm?: string;
}
type AttributionModel = "first_touch" | "last_touch" | "last_non_direct" | "linear" | "time_decay" | "position_based";
type AdSpendGoal =
  | { key: string; name?: string; kind: "event"; event: string; where?: string; count?: "total" | "unique"; revenue?: true | string; customer?: true }
  | { key: string; name?: string; kind: "saved"; goal: string; revenue?: true | string; customer?: true }
  | { key: string; name?: string; kind: "table"; table: string; columns: { timestamp: string; userId?: string; distinctId?: string; utmSource?: string; utmMedium?: string; utmCampaign?: string; utmContent?: string; utmTerm?: string; value?: string; currency?: string }; where?: string; revenue?: true; customer?: true };
interface AdSpendFix { id: string; kind: string; safe: boolean; title: string; op: string; input: JsonObject; undo: { op: string; input: JsonObject } | null }
interface AdSpendUtils {
  upsert(source: string, rows: ReadonlyArray<AdSpendRow>, opts?: { replaceDates?: boolean }): Promise<{ written: number; rejected: ReadonlyArray<{ index: number; reason: string }> }>;
  query(q: { from: string; to: string; groupBy?: ReadonlyArray<"platform" | "source" | "campaign" | "ad_group" | "ad" | "date">; sources?: ReadonlyArray<string> }): Promise<ReadonlyArray<JsonObject>>;
  report(q: {
    from: string; to: string; model?: AttributionModel; halfLifeDays?: number; lookbackDays?: number;
    goals?: ReadonlyArray<AdSpendGoal>;   // default: the env's saved goals (§10.4)
    groupBy?: "channel" | "channel_source" | "platform" | "source" | "campaign" | "ad_group" | "ad" | "utm_medium" | "utm_content" | "utm_term";
    splitBy?: "none" | "platform" | "campaign"; filterTestAccounts?: boolean; includeUnpaid?: boolean;
  }): Promise<ReadonlyArray<JsonObject>>;
  diagnose(): Promise<{ ready: number; of: number; items: ReadonlyArray<JsonObject>; issues: ReadonlyArray<JsonObject>; fixes: ReadonlyArray<AdSpendFix> }>;
  /** The source's script_state (§9.4): cursors and rotated refresh tokens; ≤ 16 KiB. */
  state(source: string): Promise<JsonValue | null>;
  setState(source: string, value: JsonValue): Promise<void>;
}
interface Annotation { id: string; text: string; at: EpochMs; endAt: EpochMs | null; kind: string; scope: "project" | "dashboard" | "insight"; scopeId: string | null; env: string | null; tags: ReadonlyArray<string> }
interface AnnotationsUtils {
  create(a: { text: string; at?: EpochMs; endAt?: EpochMs; scope?: "project" | "dashboard" | "insight"; scopeId?: string; env?: string | null; tags?: ReadonlyArray<string> }): Promise<Annotation>;
  list(q?: { from?: EpochMs; to?: EpochMs; kinds?: ReadonlyArray<string>; scope?: string; scopeId?: string; tags?: ReadonlyArray<string> }): Promise<ReadonlyArray<Annotation>>;
  update(id: string, patch: Partial<Pick<Annotation, "text" | "at" | "endAt" | "tags">>): Promise<Annotation>;
  delete(id: string): Promise<void>;
}
interface LegalUtils {
  documents(q?: { type?: string; party?: string; status?: string }): Promise<ReadonlyArray<JsonObject>>;
  issue(template: string, input: { party: string | JsonObject; vars?: JsonObject }): Promise<{ document: string; version: string }>;
  status(document: string): Promise<{ status: string; envelope: string | null; signedAt: EpochMs | null; sha256: string | null }>;
  /** Only for templates a member marked script_send. */
  send(document: string, signers: ReadonlyArray<{ name: string; email: string; role: "party" | "owner" }>): Promise<{ envelope: string }>;
}
interface Utils { adSpend: AdSpendUtils; annotations: AnnotationsUtils; legal: LegalUtils }
interface Capabilities { adSpend?: "read" | "write"; annotations?: "read" | "write"; legal?: "read" | "write" }
```

As built (Milestone G, #422): `AdSpendRow` and `AdSpendUtils` (`upsert`, `query`, `state`, `setState`) and the capability `adSpend` are in `packages/script-types/index.d.ts` and the 03 §7 block; `report` and `diagnose` land with #423.

As built (Milestone G, #423): `AdSpendGoal`, `AdSpendReportQuery`, `AdSpendReport` and `utils.adSpend.report()` (camelCase in, snake_case to the Op) are in `index.d.ts`; `diagnose` lands with #544.

As built (Milestone G, #544): `AdSpendFix`, `AdSpendDiagnosis`, `utils.adSpend.diagnose(q?)` and `utils.adSpend.audit(q?)` (`dateRange`, default the last 30 days) are in `index.d.ts`. `diagnose` returns `{ready, total, readiness, sources, coverage, issues, detected, fixes, currency, analytics_error}` rather than the `{ready, of, items}` sketched above, the Op's own shape, so the agent, MCP and scripts read one result. Like #423, the 03 §7 block is not synced here: it already differs from `index.d.ts` in the journeys part, which its own row settles.

As built (Milestone H, #424): `LegalDocument`, `LegalParty` and `LegalUtils` (`documents`, `issue`, `status`) and the capability `legal` are in `index.d.ts` and the 03 §7 block. `documents` returns typed rows, `issue` and `status` return the document (`id`, `number`, `status`, `version`, dates, party) with the `sha256` of its current PDF; `party` is optional because records and policies have none. `send`, `envelope` and `signedAt` land with #426.

As built (Milestone H, #426): `utils.legal.send(document, { signers, order, message, locale, expiryDays, reminderDays, reminderMax })` returns the envelope, and `status()` has `envelope: { id, status, sentAt, expiresAt, signedAt, sha256 } | null`; both are in `index.d.ts` and the 03 §7 block.

## 31. Risks and open questions (defaults chosen)

Risks

- Ad platform APIs version fast (Google Ads about yearly sunsets, Meta Graph versions, LinkedIn monthly versions) and gate access (Google developer token review, Meta app review, LinkedIn Marketing Developer Platform access). Mitigation: versions as data per kind, fixtures per version, `degraded` with the vendor's message, uploads and scripts as fallbacks; the docs walk through the access reviews.
- Attribution undercounts paid traffic when click ids are stripped. Mitigation: Unattributed and Unpaid rows make the gap visible; serving ingest on the customer's hostname (05 §13 risks).
- Open rates are unreliable (privacy proxies). Mitigation: machine opens excluded by default; click and goal metrics recommended for auto-winner (default `click_rate`).
- Built-in e-signatures may not meet a counterparty's requirements (QES, notarization). Mitigation: the e-sign kinds; the guide states what the built-in signature is.
- Generated legal documents can be wrong for a jurisdiction. Mitigation: "not legal advice" everywhere, owner review before publishing, facts snapshots per version, the helper's consistency check.
- Large audiences on SQLite installs: the recipient snapshot lives on the analytics backend, sends are still Oban jobs per 1 000 recipients; the 05 F16 budget and ETA apply.

Open questions (owner), with the defaults this plan implements

1. One-off broadcasts with the `send_broadcast` shortcut skip journey enrollments and track recipients in `broadcast_recipients`; multi-step broadcasts stay journeys.
2. Audience filters are person-property filters (the cohort/insight filter UI); KEX is an optional per-recipient `where`.
3. CSV lists also refresh from URLs (Google Sheets publish-to-web, any HTTPS CSV); creating profiles from unmatched rows is opt-in with an attested consent basis.
4. A holdout (no-send control group) with lift was added; default 0.
5. Auto-winner default metric `click_rate`, threshold 95 %, decision after 4 h, fallback `best_observed`; machine opens excluded.
6. STO uses an hour-of-week engagement histogram with a 30-day half-life over 90 days, a 24 h window by default, audience best hour for sparse users; "recipient local time" was added as a separate mode.
7. Recurring broadcasts test again each run unless `reuse_winner` is set.
8. Broadcast stats include revenue per recipient (from the revenue table) beside goal conversions.
9. Ad spend: daily grain, restatement window 7 days, campaign level by default with ad group and ad optional; platform conversions stored for comparison only; impressions and clicks stored and shown but not analysed.
10. Spend maps to touchpoints at query time (manual maps, then `utm_id`, then normalized names, then platform fallback); upload presets for six platforms' exports.
11. New permission resources `ad_spend` and `legal`.
12. Legal templates may also live in the project repo (`legal/<key>.md`), like messaging templates.
13. Sub-processor change notices go to subscribers and to DPA counterparties with a 30-day objection window; objections become reviewable requests.
14. Built-in signing defaults to link plus emailed code; an optional PAdES seal with a project certificate; a public hash verification page; uploaded PDFs with a field placer were added.
15. The request page supports auto-approval and auto-countersign with a stored signature of a signing authority (off by default, audited).
16. Policies are hosted by Ket at public URLs with versions; publishing the privacy or cookie policy may re-prompt consent (off by default).
17. Automatic annotations are materialized rows (hideable), `ai_routing` off by default, production-kind envs by default for deploy, flag and script-deploy kinds; manual annotations never expire, automatic ones after 2 years.
18. Grafana pull is a 60 s poll (no annotation webhooks in Grafana); Ket's own pushed rows are recognised by the `ket:id:` tag.
19. The G rows (#417–#423) build in G after #118 and #119; the H rows (#424–#432) after the H base and G; #433 documents and #434 verifies the whole R-41 set once and joins the v1 release gate (#128) with the H rows.

R-41b defaults (owner said yes to all 16 additions; these are the details this plan picked)

20. Meta OAuth uses the owner's app; the long-lived token is re-exchanged by a daily job in its last 7 days; a pasted system-user token stays supported.
21. API versions are data per kind with the PostHog pins of 2026-12-04 (Google v25, Meta v26.0, LinkedIn 202610, all [verify]); sources turn degraded 30 days before a sunset; a release that drops a version repins in its migration.
22. Object-store sources read CSV, XLSX, JSON and NDJSON (no Parquet); table sources insert-select on the analytics backend; SQL expressions in column maps only for table sources.
23. The script pack is six repo scripts added from a template, never overwritten once edited; script sources keep cursors and rotated tokens in an encrypted `script_state`; the TikTok template pins v2.0 (PostHog's default) with v1.3 as the fallback.
24. LinkedIn campaign groups are Ket campaigns, LinkedIn campaigns ad groups, creatives ads.
25. Source aliases are an env setting with removable defaults, one platform per value; `fbclid` alone stays organic.
26. The audit works from spend rows and sessions, with no campaign entity tables; `untagged_spend` replaces PostHog's status-based "no tagged events" check.
27. Reported numbers are stored per source with Meta's omni purchase types and `7d_click`/`1d_view` by default and shown badged next to Ket's; they never feed Ket's ROAS.
28. Up to 10 goals per report, at most one revenue and one customer goal; table goals with a person column are attributed, without one they use their own UTM columns.
29. The new models follow 05: time-decay half-life 7 days (setting 1–90), position-based 40/20/40; they also serve `attribution.report`. The explorer defaults to excluding direct and counting first conversions only.
30. `ad` and the UTM levels show "—" on the side that has no key rather than estimating; ad group and ad conversions need ids in `utm_term`/`utm_content`.
31. The KPI strip holds 1–6 metrics; the readiness checklist has 6 items with an 80 % mapping coverage target.
32. Fixes are ordinary Op calls with a recorded inverse (no separate apply Op); platform detection looks at the last 7 days.
33. The test-account filter follows the env setting by default for `ad_spend.report`, `attribution.compare` and `attribution.paths`.
34. R-41b rows: #422 and #423 grow; #540–#544 hold the larger parts (09).
