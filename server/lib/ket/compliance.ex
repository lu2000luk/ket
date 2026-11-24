defmodule Ket.Compliance do
  @moduledoc """
  Privacy and compliance controls (06 §5). Built so far: per-event consent enforcement at the edge
  (`Ket.Compliance.Consent`, 06 §5.3.3), its per-env banner config and the SDK bootstrap answer
  (`Ket.Compliance.Banner`, 06 §5.3.5), cookieless daily ids (`Ket.Compliance.Cookieless`, 06 §5.3.4) and reads of
  the consent proof ledger (`Ket.Compliance.Records`, 06 §5.3.2).
  """
  use Boundary,
    deps: [Ket.Error, Ket.ID, Ket.Repo, Ket.Tenancy],
    exports: [Banner, Consent, Cookieless, Records]

  alias Ket.Compliance.Jobs.RotateSalts

  @doc "Oban contribution (`Ket.Jobs`): the cookieless salt prune."
  def jobs, do: [crontab: [RotateSalts.cron()]]
end
