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

  The `crash.report` hook and alerts (#88) and attachment upload (#89) come later; alerts
  subscribe to `"iss:<env_id>"` (`{:issue_created, env, id}`, `{:issue_regressed, env, id, release}`,
  `{:issue_unignored, env, id}`, `{:issue_updated, env, id}`).
  """
  use Boundary,
    deps: [
      Ket.Cluster,
      Ket.Compliance,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Keys,
      Ket.Repo,
      Ket.Scripts,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Wire
    ],
    exports: [
      Artifacts,
      DebugArtifact,
      DebugArtifactUpload,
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
      Spool,
      Symbolicator,
      Symbolizer,
      Symbolizer.Supervisor
    ]

  alias Ket.Crashes.Jobs.{IgnoreConditions, PruneArtifacts}

  @doc "Oban queues and crontab (`Ket.Jobs`): debug artifact processing and retention, the ignore-condition sweep."
  def jobs,
    do: [queues: [symbolicate: 2], crontab: [PruneArtifacts.cron(), IgnoreConditions.cron()]]
end
