<!-- ket: aliases=guides/integrations/README.md -->
# Integrations

An integration connects Ket to another tool: a chat app that receives alerts, an incident tool, an
observability backend, an analytics or form platform, a git forge. Each one is an *install* of a *kind* (`discord`, `slack`, `webhook`,
...), with a name that scripts, alert rules and reports use.

Where they live:

- **Organization** installs (`/:org/settings/integrations`) are usable by every project. Creating, changing or
  deleting one needs `integrations:admin` on the organization (owners and admins).
- **Project** installs (`/settings/integrations` of any environment) are usable by every environment of the
  project.
- **Environment** installs exist in one environment only (pick "Only <env>" when adding one).

Names resolve to the narrowest install: in an environment, an environment install wins over a project install of
the same name, which wins over an organization install. The list marks the replaced one.

## Kinds

`integrations.kinds` (and the "Add integration" catalog) lists every kind with its settings as a JSON Schema and
what it can provide. Ket ships these today:

| Kind | Provides | Settings |
|---|---|---|
| `discord` | notifications | Webhook URL (credential), mention `here` / `everyone` |
| `slack` | notifications | Incoming webhook URL or bot token (credentials), channel ID |
| `msteams` | notifications | Workflows webhook URL (credential) |
| `email` | notifications | Recipients; mail goes through the instance SMTP server (`KET_SMTP_URL`) |
| `webhook` | notifications, alert sink | URL, signing secret (Standard Webhooks headers) |
| `pagerduty` | notifications, alert sink | Integration key (credential), severity override |
| `ntfy` | notifications | Server URL, topic, access token or username/password (credentials) |
| `gotify` | notifications | Server URL, application token (credential) |
| `matrix` | notifications | Homeserver URL, room ID, access token (credential); posts `m.notice` messages |
| `mattermost` | notifications | Incoming webhook URL (credential), channel and username overrides |
| `telegram` | notifications | Bot token (credential), chat ID, topic ID; info alerts arrive silently |
| `grafana_irm` | notifications, alert sink | Formatted-webhook URL (credential), optional service-account token; resolves natively |
| `alertmanager` | notifications, alert sink | Alertmanager URL, optional bearer token, extra labels; resolves natively |
| `script_job` | notifications | A deployed script and job: the alert runs its `jobs.run:<job>` handler |
| `n8n` | scripts, notifications | n8n URL, header or Basic auth (credential), signing secret (credential), webhook path for alerts; see [n8n](n8n.md) |
| `node_red` | scripts, notifications | Node-RED URL, HTTP node root, username/password, signing secret (credentials), path for alerts; see [Node-RED](node-red.md) |
| `activepieces` | scripts, notifications | Activepieces URL, header auth, signing secret (credentials), Catch Webhook URL for alerts; see [Activepieces](activepieces.md) |
| `windmill` | scripts, notifications | Windmill URL, workspace ID, token and signing secret (credentials), script path for alerts; see [Windmill](windmill.md) |
| `workflow` | scripts, notifications | An HTTPS URL, header or Basic auth, signing secret (credentials), URL for alerts; see [HTTP workflow](http-workflow.md) |
| `s3` | backup target | Bucket, prefix, region, endpoint (empty for AWS), path style, storage class, access key (credential); see [Backups](../../hosting/backups.md#s3-and-s3-compatible-stores-s3) |
| `r2` | backup target | Account ID, jurisdiction, bucket, prefix, R2 access key (credential); see [Backups](../../hosting/backups.md#cloudflare-r2-r2) |
| `hf_bucket` | backup target | Namespace, bucket, prefix, HFAK S3 key from a Hugging Face token (credential); see [Backups](../../hosting/backups.md#hugging-face-storage-buckets-hf_bucket) |
| `grafana` | alert source, annotations out and in, notifications | Grafana URL, service-account token (credential), dashboard UID, annotation direction, kinds, tags to pull, poll interval and window, extra tags, forward, signature and timestamp headers, IRM webhook URL (credential); see [Grafana](grafana.md) |
| `posthog` | event source | Inbound destination URL (bearer secret), environment, overlap, consent basis, include/exclude/rename; history from a batch export bucket (access key credentials) or HogQL (personal API key credential); see [Ket as a non-collector](../../guides/ket-as-non-collector.md) |
| `cap` | event source, alert source, token checks | Share links or server URL and API key, site key secret (credentials), site keys, poll interval, history; see [Cap](cap.md) |
| `uptime_kuma` | alert source, event source, status target | Push URL (credential), server URL and status page slug, severity, intervals; see [Uptime Kuma](uptime-kuma.md) |
| `alertmanager_receiver` | alert source | Forward; see [Alertmanager](alertmanager.md) |
| `umami` | event source | Umami URL, website ID, API key or user name and password (credentials), poll interval; see [Umami](../../guides/ket-as-non-collector.md#setting-up-umami) |
| `matomo` | event source | Matomo URL, site ID, auth token (credential), event names, custom dimensions, poll interval; see [Matomo](../../guides/ket-as-non-collector.md#setting-up-matomo) |
| `plausible` | event source | Site, Stats API key (credential), breakdowns, requests per hour; totals only; see [Plausible](../../guides/ket-as-non-collector.md#setting-up-plausible) |
| `otlp` | telemetry sink | Endpoint, protocol, compression, headers (credential), signals, sample ratio, bridge spans, AI content, service name; see [OpenTelemetry](../../guides/opentelemetry.md#exporting-to-your-own-backend) |
| `prometheus`, `loki`, `tempo` | data source (`prometheus`: alert source too) | Base URL, tenant (`X-Scope-OrgID`), bearer token or username/password (credentials); see [Prometheus, Loki and Tempo](prometheus-loki-tempo.md) |
| `ket` | another Ket instance: query or copy its data, call its Ops, send it yours | Address, share key (credential), `sync` (what to copy), `interval_s`, `dsr_forward`; see [Ket to Ket](../../guides/ket-to-ket.md) |
| `cloudflare` | telemetry source | API token (credential), account IDs, tracked Workers, zones with traffic metrics, share of the query limit, read interval; has its own dialog and page (or `cloudflare.connect`); see [Cloudflare Workers](../../guides/cloudflare.md) |
| `jaeger`, `zipkin` | traces: pull, backfill, live queries; telemetry sink | Base URL, bearer token or username/password (credentials), export endpoint; see [OpenTelemetry](../../guides/opentelemetry.md) |
| `openobserve`, `signoz`, `uptrace`, `hyperdx`, `elastic_apm` | traces, logs and metrics: pull, backfill, live queries; telemetry sink | Base URL and the backend's own credentials, services, metrics to pull, export endpoint; see [OpenObserve, SigNoz, Uptrace, HyperDX, ClickHouse and Elastic](open-source-observability.md) |
| `otel_clickhouse` | traces, logs and metrics: pull, backfill, live queries | ClickHouse URL and a read-only user (credentials), database and table names; see [the same page](open-source-observability.md#clickhouse-with-the-collectors-schema) |
| `datadog`, `newrelic`, `axiom`, `grafana_cloud`, `dynatrace`, `betterstack` | traces, logs and metrics: pull, backfill, live queries; telemetry sink | Site, region or environment, a key for reading and one for sending (credentials), services, metrics to pull; see [Datadog, Honeycomb, New Relic, Axiom, Grafana Cloud, Dynatrace and Better Stack](saas-observability.md) |
| `honeycomb` | aggregates as metrics: pull, backfill, live queries; telemetry sink | Region, configuration key and ingest key (credentials), aggregates, breakdowns; see [the same page](saas-observability.md#honeycomb) |
| `google_ads` | ad spend | OAuth client ID and secret, developer token, refresh token (credentials), manager account ID; see [Ad spend](../../guides/ad-spend-and-roas.md) |
| `meta_ads` | ad spend | App ID, app secret and access token (credentials); connect with `integrations.oauth_start`; see [Ad spend](../../guides/ad-spend-and-roas.md) |
| `linkedin_ads` | ad spend | Client ID, client secret, refresh or access token (credentials); see [Ad spend](../../guides/ad-spend-and-roas.md) |
| `sentry` | crash import, notifications | Base URL, organization, projects, auth token and DSN (credentials); see [Crash import](crash-imports.md) |
| `glitchtip` | crash import, notifications | Same settings as `sentry`; see [Crash import](crash-imports.md) |
| `typeform`, `google_forms`, `tally`, `jotform`, `surveymonkey`, `formbricks`, `limesurvey`, `fillout`, `form_webhook` | survey source | Each platform's API key or token (credential); see [Form platforms](../../guides/form-platforms.md) |
| `github`, `gitlab`, `bitbucket`, `bitbucket_dc`, `gitea`, `forgejo` | releases, debug files, script repository | API URL for a self-hosted forge, a token or a GitHub App (credential); see [Git forges](../../guides/forges.md) |
| `railway` | resource monitors, deploys | API token (credential), project, environment, tracked services; see [Railway](../../hosting/railway.md) |
| `docusign`, `dropbox_sign`, `documenso`, `opensign` | signs legal documents | Each service's API key, token or key pair (credential), webhook key; see [E-signature](../../guides/e-signature.md#sign-with-docusign-dropbox-sign-documenso-or-opensign) |

Every notification kind answers HTTP 429 by waiting the `Retry-After` it got (Discord: `X-RateLimit-Reset-After`)
before the next attempt. "Scripts" means an [external script](../../scripts/external-scripts.md) can send hooks there.
Ops alert rules ([alerts guide](../alerts.md)), crash alert rules (`{"integration": "<name>"}`
actions) and scripts (`utils.notify`) send through these installs by name.

## Credentials

Settings marked as credentials (`writeOnly` in the schema) go in `credentials`, never in `config`; Ket refuses a
credential sent in `config`. They are encrypted with the instance keyring and never returned: the API shows only
which keys are set (`credential_keys`). On update, credentials merge into the stored ones: a key you leave out
stays, a key set to `null` is removed.

A credential can be a secret reference instead of a value: `https://ket-secret.invalid/<NAME>`. Ket reads it
from the project's secrets in the environment where the install is used (an organization install reads the
organization's secrets), so a project install with a reference works only inside an environment: testing it from
the project alone fails with `unavailable`. Writing a reference needs `secrets:reveal`.

## Environment overrides

A project install can differ per environment: open it from an environment's settings and use "Override in
<env>". Only the values you set there replace the install's own; "Off in <env>" turns it off in that
environment. "Remove override" goes back to the install's settings.

An organization install cannot be edited from a project, but the project can turn it off for all its
environments ("Off in this project").

## Testing and health

"Send test" (notification kinds) or "Test connection" runs `integrations.test`: a test notification, a request
to the service's API, or one page of an import. The result is shown at once and kept as a `test` run. You can
also test settings before saving them (`integrations.test` with `kind`, `config` and `credentials`).

Every five minutes Ket checks each enabled install whose kind has a cheap health check. Three failed checks in a
row mark it `failing` and send the organization webhook event `integration.failing`; the next success marks it
`ok` (or `degraded` when only a part of it works) and sends `integration.recovered`. Notification kinds have no free check (a check would post a message), so
a check only records its time and their status stays `unknown`; use "Send test" to try one. Health runs are kept
2 days, other runs 30 days.

## Inbound endpoints

Kinds that receive requests (alert sources, form webhooks) get an inbound endpoint when installed:
`/i/v1/hooks/<whk_id>`, verified like any incoming webhook. The signing secret is shown once, when the install
is created; "Rotate secret" makes a new one and keeps the old one valid for 24 hours. The detail page lists the
last requests and why any was rejected.

Incoming webhook schemes added for integrations, also usable for plain incoming webhooks:

| Scheme | Check |
|---|---|
| `basic` | HTTP Basic credentials equal to the secret `<user>:<password>`, in the `Authorization` header or the URL |
| `bearer` | `Authorization: Bearer <secret>`, compared in constant time |
| `grafana` | hex HMAC-SHA256 of the body in `X-Grafana-Alerting-Signature` (or your `signature_header`); with `timestamp_header` set, the HMAC covers `<timestamp>:<body>` and the time must be within 5 minutes |
| `cap` | `Cap-Signature: t=<unix>,v1=<hex HMAC-SHA256 of "<t>.<body>">`, within 5 minutes, replays refused |

## Imports and runs

Kinds that import data have "Sync now" (`integrations.sync_now`) and `integrations.backfill` (`from`, `to`; the
**Backfill** button of analytics imports). Kinds that poll do so on their own every `poll_interval_s`; a kind that
also takes webhooks polls early when one arrives. Imported counts that belong to no user (Cap, Uptime Kuma) are read
with `imported_metrics.query`. One import runs at a time per install; Umami, Matomo and Plausible may run one sync and
one backfill side by side. `integrations.cancel_run` stops a running one. `integration_runs.list` shows every run with
its stats and error.

Analytics imports (PostHog, Umami, Matomo, Plausible) write into one environment: create them in it, or set `env_id`
in the config of a project or org install; without one `integrations.create` refuses them.

Umami, Matomo and Plausible are polled on a schedule. An install whose last poll failed or whose last
complete poll is too old becomes `degraded`, and the alert metric `import.lag` measures it. Scheduled polls are kept 2 days, like health runs.

## API

Everything on these pages is an Op, so it is also in the REST API, MCP and scripts:

`integrations.kinds`, `integrations.list`, `integrations.get`, `integrations.create`, `integrations.update`,
`integrations.delete`, `integrations.test`, `integrations.health`, `integrations.check_now`,
`integrations.sync_now`, `integrations.backfill`, `integrations.cancel_run`, `integration_runs.list`,
`integrations.query`, `integrations.rotate_inbound_secret`, `imported_metrics.query`, `cap.verify`.

They live under `/api/v1/orgs/:org_id/integrations`; pass `project_id` (and `env_id`) to work on a project or
environment. Permissions: `integrations:read`, `integrations:write` and `integrations:delete` (developers and up
on the project), `integrations:admin` for organization installs.
