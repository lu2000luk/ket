defmodule Ket.Crashes do
  @moduledoc """
  Crash reporting (06 §2). Built so far: the envelope ingest edge path and Sentry SDK compatibility (06 §2.2,
  §2.3): `Ket.Crashes.Envelope` (streaming parser), `Ket.Crashes.Normalize` (Sentry / `ket.crash` → the internal
  crash shape), `Ket.Crashes.Spool` (the WAL blob spool) and `Ket.Crashes.Ingest` (auth, rate limit, consent,
  dedupe, WAL). Symbolication (#86): the `ket-symbolizer` sidecar on `jobs` nodes (`Ket.Crashes.Symbolizer`), its
  client and event symbolication (`Ket.Crashes.Symbolicator`) and debug artifacts (`Ket.Crashes.Artifacts`, Ops
  `artifacts.*`, jobs `ProcessArtifact` / `PruneArtifacts`). Grouping and issues (#87), the `crash.report` hook and alerts (#88) and
  attachment upload (#89) come later.

  Before those: per-environment attachment limits (`Ket.Crashes.Settings`, Ops `crash_settings.get/update`), the
  spool janitor and usage (`Ket.Crashes.Janitor`, `Ket.Crashes.Spool.sweep/1`, Op `crashes.spool_status`) and
  reads of the raw ungrouped occurrences (`Ket.Crashes.Occurrences`, Ops `crashes.list` / `crashes.get`).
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
      Ingest,
      Janitor,
      Normalize,
      Occurrences,
      Settings,
      Spool,
      Symbolicator,
      Symbolizer,
      Symbolizer.Supervisor
    ]

  alias Ket.Crashes.Jobs.PruneArtifacts

  @doc "Oban queues and crontab (`Ket.Jobs`): debug artifact processing and retention."
  def jobs,
    do: [queues: [symbolicate: 2], crontab: [PruneArtifacts.cron()]]
end
