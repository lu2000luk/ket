defmodule Ket.Integrations.Jobs.Health do
  @moduledoc """
  The integrations health check (12 §2.4): every 5 minutes, checks every enabled install
  (`Ket.Integrations.check_all/0`) and prunes old runs (`Ket.Integrations.prune_runs/0`). One at a time.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Integrations.prune_runs()
    Ket.Integrations.check_all()
    :ok
  end
end
