<!-- ket: aliases=features.md -->
# Features

A tour of what Ket does. Each section links to the guide with the details.

## Product analytics

- **What it collects:** events from the web, mobile and server SDKs land in the analytics backend of your choice: ClickHouse, DuckDB or Apache Doris.
- **Exploring the data:** insights cover trends, funnels, retention, paths and time heatmaps. Cohorts and computed properties feed every other part of Ket. A SQL editor sits beside the query builder.
- **Dashboards:** custom views, private dashboards and live boards for a wall screen, with templates and exports to CSV, XLSX and images.

Guides: [query builder](../guides/query-builder.md), [custom views](../guides/custom-views.md), [dashboards and live boards](../guides/live-dashboards.md), [time heatmaps](../guides/time-heatmaps.md), [exporting](../guides/exporting.md), [analytics backends](../hosting/analytics-backends.md).

## Crash reporting

- **Capture:** crashes from browsers, mobile apps and servers are grouped into issues with releases, priorities and assignees.
- **Symbolication:** a sandboxed sidecar handles source maps, dSYM, ELF, PE/PDB, Breakpad and ProGuard.
- **Alerts:** a new issue or a regression reaches your channels.

## Feedback and surveys

In-app feedback widgets and surveys collect answers linked to the user who gave them, with AI satisfaction estimates for AI conversations.

Guide: [AI satisfaction](../guides/ai-satisfaction.md).

## Feature flags and experiments

- **Flags:** targeting rules and gradual rollouts, evaluated at the edge.
- **Experiments:** variants, goal metrics and statistical results.
- **Standard client:** flags also work through the OpenFeature remote evaluation protocol.

## AI gateway

- **One endpoint:** an OpenAI- and Anthropic-compatible API in front of every model provider.
- **Control:** routing and fallbacks, caching, budgets, guardrails, prompts and presets.
- **Visibility:** request logs, spend, evals and a playground.
- **Your code in the loop:** scripts can hook into every request.

Guides: [AI parameters](../reference/ai-parameters.md).

## Marketing and growth

- **Messaging:** email, webhook, chat and in-app channels, with templates, broadcasts and journeys on a free-form canvas.
- **Growth tools:** offers, referrals and tracked links, plus attribution with campaign and landing page reports.
- **Ad spend:** cost from Google, Meta and LinkedIn Ads, for return on ad spend.

Guides: [broadcasts](../guides/broadcasts.md), [offers, referrals and attribution](../guides/growth.md), [attribution models](../guides/attribution-models.md), [ad spend and ROAS](../guides/ad-spend-and-roas.md).

## Scripts and hooks

- **Where your code runs:** versioned JavaScript runs next to your data in self-hosted workerd, with no direct network access.
- **What it can do:** hooks react to events, AI requests, jobs and journeys. Scripts read your app databases through connectors.
- **Deploys:** scripts live in a git repository per project and deploy per environment.

Guides: [hooks reference](../reference/hooks.md), [connecting app databases](../admin/connectors.md).

## UI Kit

Build your own surveys, consent banner, feedback widget, crash dialog, in-app UIs and React emails. They are compiled on the server and loaded only when they are about to show.

Guide: [UI Kit](../guides/ui-kit/README.md).

## Privacy and compliance

- **User rights:** consent and cookies, plus data subject requests with export and deletion.
- **Data controls:** retention rules, PII detection and masking, and field encryption.
- **Legal documents:** DPAs, sub-processor lists with change notices, records of processing, and public policy pages.

Guides: [consent and cookies](../admin/consent.md), [legal documents](../guides/legal-documents.md).

## Observability

- **Request analysis:** request ids, tail-sampled traces and a flamegraph.
- **OpenTelemetry:** Ket ingests traces, logs and metrics, and answers Prometheus, Loki, Tempo, Jaeger and Elasticsearch queries.
- **Machines:** KRM, a small agent, reports CPU, memory, disk, GPU and containers of your servers.
- **Alerts:** rules route incidents to chat apps and incident tools.

Guides: [request analysis](../guides/request-analysis.md), [OpenTelemetry](../guides/opentelemetry.md), [query APIs](../guides/query-apis.md), [resource monitor (KRM)](../hosting/krm/README.md), [alerts](../admin/alerts.md), [integrations](../admin/integrations/README.md).

## Everything is an API

Every action in the dashboard is an Op, so the same feature is reachable from REST, from the MCP server and from scripts. The built-in agent uses the same Ops, with an approval step for risky changes.

Guides: [MCP](../admin/mcp.md), [the Ket agent](../admin/agent.md).

## Self-hosting

- **Ways to install:** one Docker image, single-file binaries, or the `ket-setup` installer.
- **Storage:** SQLite, Turso or Postgres for app data. `ket migrate` moves data between them, and between analytics backends.
- **Backups:** encrypted backups to S3, R2 or Hugging Face, with restore.

Guides: [self-hosting](../hosting/README.md), [backups](../hosting/backups.md), [operating Ket](../hosting/operations.md).
