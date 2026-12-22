defmodule Ket.Peering.Jobs.Sweep do
  @moduledoc """
  The hourly cleanup of pairing (21 §8.3): expired requests and pairings, unclaimed shares, and decided rows older
  than `KET_PEERING_KEEP_DAYS`.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 3,
    unique: [period: 3000, states: [:available, :scheduled]]

  alias Ket.Peering.{Instance, Peers, Requests}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"27 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    days = Instance.setting(:peering_keep_days)
    Requests.sweep(days)
    Peers.sweep(days)
  end
end
