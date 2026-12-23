# Guides

Guides explain how a part of Ket works and how to get a task done with it. For exact Op inputs, error codes and
settings, see the [reference](../reference/README.md).

## Concepts

- [How analytics data works](analytics.md): events, users and identity, sessions, groups, definitions and
  ingestion warnings
- [Menus and shortcuts in the dashboard](dashboard-menus.md): context menus, the "…" button, keys, reduced motion

## Analytics

- [Insights](insights.md): trends, funnels, retention, paths and the other kinds, filters, breakdowns, caching and
  sharing
- [Annotations](annotations.md): notes, deploys, flag changes and incidents on every time chart, CI recipes, Grafana
- [Cohorts](cohorts.md): dynamic and static cohorts, rules, lifecycle cohorts and where cohorts are used
- [Query builder and agent help](query-builder.md): building KetQL queries and asking the agent for them
- [Custom views](custom-views.md): the Overview and area views, layouts, pins, private dashboards
- [Dashboards](live-dashboards.md): templates, observability tiles, variables and live boards
- [Time heatmaps](time-heatmaps.md): hour-of-day and day-of-week grids
- [Exporting](exporting.md): CSV, XLSX, images, report attachments, share-link downloads
- [Request analysis](request-analysis.md): request ids and headers, trace settings, keep expressions, flamegraph,
  links, privacy

## Product

- [Feature flags](feature-flags.md): values, rules, rollouts, evaluation, overrides, stale flags and code references
- [Experiments](experiments.md): metrics, statistics, readouts, layers and holdouts, sizing
- [AI gateway](ai-gateway.md): providers, aliases, routing, budgets, prompts, logs and errors
- [Crash reporting](crashes.md): sending crashes, issues, grouping, releases and symbols, alerts
- [AI satisfaction estimation](ai-satisfaction.md): how Ket scores AI conversations

## Data in and out

- [OpenTelemetry (OTLP) ingest](opentelemetry.md): endpoints, SDK and Collector setup, limits, linking
- [Query APIs](query-apis.md): reading Ket from Grafana, Jaeger UI, Prometheus and scripts with TraceQL, LogQL, PromQL and
  Elasticsearch queries
- [Product metrics](product-metrics.md): sign-ups, revenue, AI cost and other product numbers as Prometheus series
- [Cloudflare Workers](cloudflare.md): traces and logs from Workers, Logpush jobs, destinations and their keys,
  connecting an account
- [Ket as a non-collector](ket-as-non-collector.md): PostHog, Umami, Matomo and Plausible imports, `events.source`, overlap, the primary
  analytics source
- [Git forges](forges.md): GitHub, GitLab, Bitbucket, Gitea and Forgejo as release and debug file sources
- [Keep your scripts on a git forge](git-forge-primary.md): the forge as the primary repository, Ket follows and writes through it
- [Form platforms](form-platforms.md): Typeform, Tally, Google Forms and others as survey sources
- [Ket to Ket](ket-to-ket.md): querying, copying and sending data between Ket instances, and calling their Ops, by key or pairing code

## Growth

- [Broadcasts](broadcasts.md): audiences and lists, variants, A/B tests, holdouts, send time, results
- [Offers, referrals, tracked links and attribution](growth.md): grants and redemption, share links and
  conversions, short links, channels
- [Attribution models](attribution-models.md): the six models with a worked example, lookback, the explorer and paths
- [Hosting short links on your own domain](self-hosted-redirects.md): `redirects.resolve` from your own server or edge
  function, with Next.js, Cloudflare Workers, axum, Go, Elixir, Ruby, FastAPI, Express, Deno, Bun and PHP examples
- [Ad spend and ROAS](ad-spend-and-roas.md): the ROAS report, goals, tagging ads, mapping, the audit; Google, Meta and
  LinkedIn Ads, uploads, sheets, buckets, tables and scripts for six more platforms

## Privacy

- [Data request forms](data-request-form.md): a public form for access, deletion and opt-out requests, verification,
  deadlines, the inbox

## Legal

- [Legal documents](legal-documents.md): DPAs, BAAs, sub-processor lists, records of processing and policies from
  templates filled with your install's facts, public policy pages and sub-processor notices
- [E-signature](e-signature.md): send a document for signature, how signers are verified, the signing trail, the seal
  and the verification page
- [Legal request page](legal-request-page.md): customers ask for a DPA or another agreement on a public page, prove their
  email address and sign; approved by you or at once

## UI Kit

- [UI Kit](ui-kit/README.md): your own surveys, consent banner, feedback widget, crash dialog, in-app UIs and React
  emails

## Troubleshooting

- [Troubleshooting product features](troubleshooting.md): events, insights, flags, experiments, AI, crashes,
  exports, OpenTelemetry and imports
