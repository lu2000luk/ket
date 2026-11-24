defmodule Ket.Compliance do
  @moduledoc """
  Privacy and compliance controls (06 §5). Built so far: per-event consent enforcement at the edge
  (`Ket.Compliance.Consent`, 06 §5.3.3), its per-env banner config and the SDK bootstrap answer
  (`Ket.Compliance.Banner`, 06 §5.3.5), cookieless daily ids (`Ket.Compliance.Cookieless`, 06 §5.3.4), reads of
  the consent proof ledger (`Ket.Compliance.Records`, 06 §5.3.2), the IP / geo / user-agent settings
  (`Ket.Compliance.Privacy`, 06 §5.4.1), the PII scanner with its env policies and review queue
  (`Ket.Compliance.PII`, `PII.Policy`, `PII.Findings`, 06 §5.4.2), read masking (`Ket.Compliance.PII.mask/2`,
  06 §5.4.3) and retention policies with their jobs (`Ket.Compliance.Retention`, `Ket.Compliance.ObjectRefs`,
  06 §5.5).
  """
  use Boundary,
    deps: [
      Ket.Audit,
      Ket.CH,
      Ket.Computed,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Storage,
      Ket.Tenancy,
      Ket.UserKV
    ],
    exports: [
      Banner,
      Consent,
      Cookieless,
      ObjectRefs,
      PII,
      PII.Policy,
      PII.Findings,
      Privacy,
      Records,
      Retention,
      Retention.Stores
    ]

  alias Ket.Compliance.Jobs.{ApplyRetention, PurgeAppData, PurgeObjects, RotateSalts}

  @doc "Oban contribution (`Ket.Jobs`): the cookieless salt prune and the retention jobs."
  def jobs,
    do: [
      crontab: [
        RotateSalts.cron(),
        ApplyRetention.cron(),
        PurgeObjects.cron(),
        PurgeAppData.cron()
      ]
    ]
end
