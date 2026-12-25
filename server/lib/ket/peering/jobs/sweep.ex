defmodule Ket.Peering.Jobs.Sweep do
  @moduledoc """
  The hourly cleanup of peering (21 §8.3): expired requests and pairings, unclaimed shares, decided rows older
  than `KET_PEERING_KEEP_DAYS`, and the database users and views of shares that ended (`Ket.Peering.Scopes`).
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 3,
    unique: [period: 3000, states: [:available, :scheduled]]

  alias Ket.Peering.{Instance, Peers, Requests, Scopes}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"27 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    days = Instance.setting(:peering_keep_days)
    Requests.sweep(days)
    Peers.sweep(days)
    Scopes.sweep()
  end
end
