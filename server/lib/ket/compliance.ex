defmodule Ket.Compliance do
  @moduledoc """
  Privacy and compliance controls (06 §5). Built so far: per-event consent enforcement at the edge
  (`Ket.Compliance.Consent`, 06 §5.3.3), cookieless daily ids (`Ket.Compliance.Cookieless`, 06 §5.3.4) and
  retention policies with their jobs (`Ket.Compliance.Retention`, `Ket.Compliance.ObjectRefs`, 06 §5.5).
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
    exports: [Consent, Cookieless, ObjectRefs, Retention, Retention.Stores]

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
