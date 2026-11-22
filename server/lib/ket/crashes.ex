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

  Breadcrumbs, attachments, flags at crash time and the PagerDuty / Teams sinks (#89, 06 §2.8, §2.10): the
  pipeline uploads spooled attachments (`Ket.Crashes.Attachments`, retention `Ket.Crashes.Jobs.PruneAttachments`),
  `Ket.Crashes.Context` reads an occurrence's breadcrumbs, the events before it, its flags and AI links, and
  `Ket.Crashes.Sinks.PagerDuty` / `Ket.Crashes.Sinks.Teams` deliver alerts (`Ket.Crashes.Sinks`).

  Symbolication (#86) and the `crash.report` hook and alert rules (#88) come later; alerts
  subscribe to `"iss:<env_id>"` (`{:issue_created, env, id}`, `{:issue_regressed, env, id, release}`,
  `{:issue_unignored, env, id}`, `{:issue_updated, env, id}`).
  """
  use Boundary,
    deps: [
      Ket.Cluster,
      Ket.Compliance,
      Ket.Egress,
      Ket.Error,
      Ket.Feedback,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Keys,
      Ket.Repo,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Wire
    ],
    exports: [
      Attachments,
      Context,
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
      Normalize,
      Occurrences,
      Pipeline,
      Release,
      ReleaseDeploy,
      ReleaseHealth,
      Releases,
      Sessions,
      Settings,
      Sinks,
      Sinks.PagerDuty,
      Sinks.Teams,
      Spool
    ]

  alias Ket.Crashes.Jobs.{IgnoreConditions, PruneAttachments}

  @doc "The Oban queues and crontab of this context (`Ket.Application.jobs/0`)."
  def jobs, do: [crontab: [IgnoreConditions.cron(), PruneAttachments.cron()]]
end
