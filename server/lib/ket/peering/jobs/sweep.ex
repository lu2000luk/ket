defmodule Ket.Peering.Jobs.Sweep do
  @moduledoc """
  The hourly cleanup of pairing (21 §8.3): expired requests and pairings, unclaimed shares, and decided rows older
  than 90 days.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 3,
    unique: [period: 3000, states: [:available, :scheduled]]

  alias Ket.Peering.{Peers, Requests}

  @keep_days 90

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"27 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Requests.sweep(@keep_days)
    Peers.sweep(@keep_days)
  end
end
