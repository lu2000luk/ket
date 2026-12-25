defmodule Ket.Crashes do
  @moduledoc """
  Crash reporting (06 §2). Built: the envelope ingest edge path and Sentry SDK compatibility (06 §2.2, §2.3):
  `Ket.Crashes.Envelope` (streaming parser), `Ket.Crashes.Normalize` (Sentry / `ket.crash` → the internal crash
  shape), `Ket.Crashes.Spool` (the WAL blob spool) and `Ket.Crashes.Ingest` (auth, rate limit, consent, dedupe,
  WAL); per-environment attachment limits (`Ket.Crashes.Settings`), the spool janitor (`Ket.Crashes.Janitor`) and
  occurrence reads (`Ket.Crashes.Occurrences`). Symbolication (#86): the `ket-symbolizer` sidecar on `jobs` nodes
  (`Ket.Crashes.Symbolizer`), its client and event symbolication (`Ket.Crashes.Symbolicator`) and debug artifacts
  (`Ket.Crashes.Artifacts`, Ops `artifacts.*`, jobs `ProcessArtifact` / `PruneArtifacts`).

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

  Breadcrumbs, attachments, flags at crash time and the PagerDuty / Teams sinks (#89, 06 §2.8, §2.10): the
  pipeline uploads spooled attachments (`Ket.Crashes.Attachments`, retention `Ket.Crashes.Jobs.PruneAttachments`),
  `Ket.Crashes.Context` reads an occurrence's breadcrumbs, the events before it, its flags and AI links, and
  `Ket.Crashes.Sinks.PagerDuty` / `Ket.Crashes.Sinks.Teams` deliver alerts (`Ket.Crashes.Sinks`).

  The issue writer also publishes on
  `"iss:<env_id>"` (`{:issue_created, env, id}`, `{:issue_regressed, env, id, release}`,
  `{:issue_unignored, env, id}`, `{:issue_updated, env, id}`).
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.AlertRules,
      Ket.Alerts,
      Ket.Cluster,
      Ket.Compliance,
      Ket.Egress,
      Ket.Error,
      Ket.Feedback,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Keys,
      Ket.Otel,
      Ket.Repo,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Wire,
      Ket.Config
    ],
    exports: [
      AlertRule,
      AlertRules,
      Alerts,
      Artifacts,
      Attachments,
      Context,
      DebugArtifact,
      DebugArtifactUpload,
      Envelope,
      Grouping,
      Grouping.Rules,
      Imports,
      Imports.GlitchTip,
      Imports.Sentry,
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
      Sinks,
      Sinks.PagerDuty,
      Sinks.Teams,
      Spool,
      Symbolicator,
      Symbolizer,
      Symbolizer.Supervisor
    ]

  alias Ket.Crashes.Jobs.{Digest, IgnoreConditions, ImportPoll, PruneArtifacts, PruneAttachments}

  @doc "Oban queues and crontab (`Ket.Jobs`): debug artifact processing and retention, the ignore-condition sweep, digests, attachment retention (Notify runs on `webhooks`)."
  def jobs,
    do: [
      queues: [symbolicate: 2],
      crontab: [
        PruneArtifacts.cron(),
        IgnoreConditions.cron(),
        Digest.cron(),
        PruneAttachments.cron(),
        ImportPoll.cron()
      ]
    ]
end
