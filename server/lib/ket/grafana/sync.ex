defmodule Ket.Grafana.Sync do
  @moduledoc """
  The hourly Grafana dashboard sync (26 §17.3): regenerates every attached generated dashboard and pushes it when
  it changed, handling drift by each dashboard's policy (`Ket.Grafana.sync_all/0`). One at a time.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"11 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Grafana.sync_all()
    :ok
  end
end
