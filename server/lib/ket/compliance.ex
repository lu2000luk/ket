defmodule Ket.Compliance do
  @moduledoc """
  Privacy and compliance controls (06 §5). Built so far: per-event consent enforcement at the edge
  (`Ket.Compliance.Consent`, 06 §5.3.3), its per-env banner config and the SDK bootstrap answer
  (`Ket.Compliance.Banner`, 06 §5.3.5), cookieless daily ids (`Ket.Compliance.Cookieless`, 06 §5.3.4), reads of
  the consent proof ledger (`Ket.Compliance.Records`, 06 §5.3.2), the IP / geo / user-agent settings
  (`Ket.Compliance.Privacy`, 06 §5.4.1), the PII scanner with its env policies and review queue
  (`Ket.Compliance.PII`, `PII.Policy`, `PII.Findings`, 06 §5.4.2), read masking (`Ket.Compliance.PII.mask/2`,
  06 §5.4.3) and retention policies with their jobs (`Ket.Compliance.Retention`, `Ket.Compliance.ObjectRefs`,
  06 §5.5) and the DSAR pipeline (`Ket.Compliance.DSR`, 06 §5.6): subject resolution (`Subject`), the store registry
  (`DSR.Store`, `DSR.Registry`), the ClickHouse delete batcher (`DeleteBatcher`), edge suppression
  (`Suppression`) and access exports (`ExportSink`); the compliance kit (06 §5.12-§5.13): the control catalog
  (`Controls`), the evidence pack (`Evidence`) and the subprocessor list (`Subprocessors`).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Audit,
      Ket.Analytics,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Computed,
      Ket.Config,
      Ket.Error,
      Ket.Events,
      Ket.ID,
      Ket.Keys,
      Ket.Pipelines,
      Ket.Repo,
      Ket.Storage,
      Ket.Tenancy,
      Ket.UserKV,
      Ket.Users,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      Banner,
      Consent,
      Controls,
      Cookieless,
      DeleteBatcher,
      DSR,
      DSR.CH,
      DSR.Registry,
      DSR.Request,
      DSR.Store,
      DSR.Task,
      Evidence,
      ExportSink,
      Jurisdictions,
      ObjectRefs,
      PII,
      PII.Findings,
      PII.Policy,
      Privacy,
      PrivacyNotice,
      Records,
      Retention,
      Retention.Stores,
      Subject,
      Subprocessors,
      Subprocessors.Source,
      Suppression,
      Tombstones
    ]

  alias Ket.Compliance.Jobs.{
    ApplyRetention,
    PhysicalPurge,
    PurgeAppData,
    PurgeObjects,
    RotateSalts
  }

  @doc """
  Oban contribution (`Ket.Jobs`): the `compliance` queue (DSR jobs; its limit bounds concurrent DSR mutations),
  the cookieless salt prune, the retention jobs and the weekly DSR physical purge.
  """
  def jobs,
    do: [
      queues: [compliance: 2],
      crontab: [
        RotateSalts.cron(),
        ApplyRetention.cron(),
        PurgeObjects.cron(),
        PurgeAppData.cron(),
        PhysicalPurge.cron()
      ]
    ]
end
