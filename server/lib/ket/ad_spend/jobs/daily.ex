defmodule Ket.AdSpend.Jobs.Daily do
  @moduledoc """
  Daily at 05:37 UTC: refreshes the ad spend installs' tokens (`Ket.Integrations.AdSpend.refresh_tokens/1`),
  checks pinned API versions (`Ket.AdSpend.check_versions/1`) and prunes old runs.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 3600]

  @doc "The crontab entry."
  def cron, do: {"37 5 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Integrations.AdSpend.refresh_tokens()
    Ket.AdSpend.check_versions()
    Ket.AdSpend.prune_runs()
    :ok
  end
end
