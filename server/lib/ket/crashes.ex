defmodule Ket.Crashes do
  @moduledoc """
  Crash reporting (06 §2). Built: the envelope ingest edge path and Sentry SDK compatibility (06 §2.2, §2.3):
  `Ket.Crashes.Envelope` (streaming parser), `Ket.Crashes.Normalize` (Sentry / `ket.crash` → the internal crash
  shape), `Ket.Crashes.Spool` (the WAL blob spool) and `Ket.Crashes.Ingest` (auth, rate limit, consent, dedupe,
  WAL); per-environment attachment limits (`Ket.Crashes.Settings`), the spool janitor (`Ket.Crashes.Janitor`) and
  occurrence reads (`Ket.Crashes.Occurrences`).

  Grouping, issues, releases and regressions (#87, 06 §2.4-§2.7): the processing pipeline (`Ket.Crashes.Pipeline`,
  the `prepare` step of the `crash_occurrences` batcher), fingerprinting (`Ket.Crashes.Grouping` with the
  per-env `Ket.Crashes.Grouping.Rules`: fingerprint, stack and ownership rules, the merge map), the coalescing
  `Ket.Crashes.IssueWriter`, the state machine (`Ket.Crashes.IssueState`), issue workflow (`Ket.Crashes.Issues`),
  releases and deploys (`Ket.Crashes.Releases`), release health from session items (`Ket.Crashes.Sessions`,
  `Ket.Crashes.ReleaseHealth`) and the ignore-condition sweep (`Ket.Crashes.Jobs.IgnoreConditions`).

  The `crash.report` hook and alerts (#88, 06 §2.9-§2.11): the client of each crash is resolved at ingest
  (`Ket.Crashes.Ingest`, key binding, a `ket_pk_` only claims `client`-category platforms); `Ket.Crashes.Alerts`
  runs `crash.report` / `crash.issueCreated` / `crash.regressed` after the issue writer's commit with the ctx of
  `Ket.Crashes.Report`, applies their effects and evaluates the env's `Ket.Crashes.AlertRules`; firing rules
  become `Ket.Crashes.Jobs.Notify` jobs (Discord, Slack, email, webhook, PagerDuty, Teams through
  `Ket.Alerts.Channels`), and `Ket.Crashes.Jobs.Digest` mails digests of new issues.

  Symbolication (#86) and attachment upload (#89) come later. The issue writer also publishes on
  `"iss:<env_id>"` (`{:issue_created, env, id}`, `{:issue_regressed, env, id, release}`,
  `{:issue_unignored, env, id}`, `{:issue_updated, env, id}`).
  """
  use Boundary,
    deps: [
      Ket.Alerts,
      Ket.Cluster,
      Ket.Compliance,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Keys,
      Ket.Repo,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Wire
    ],
    exports: [
      AlertRule,
      AlertRules,
      Alerts,
      Envelope,
      Grouping,
      Grouping.Rules,
      Ingest,
      Issue,
      IssueActivity,
      Issues,
      IssueState,
      IssueWriter,
      Janitor,
      Jobs.Digest,
      Jobs.Notify,
      Normalize,
      Occurrences,
      Pipeline,
      Release,
      ReleaseDeploy,
      ReleaseHealth,
      Releases,
      Report,
      Sessions,
      Settings,
      Spool
    ]

  alias Ket.Crashes.Jobs.{Digest, IgnoreConditions}

  @doc "The Oban queues and crontab of this context (`Ket.Application.jobs/0`; Notify runs on `webhooks`)."
  def jobs, do: [crontab: [IgnoreConditions.cron(), Digest.cron()]]
end
