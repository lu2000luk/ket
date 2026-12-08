defmodule Ket.Messaging.Jobs.AudienceLists do
  @moduledoc """
  The audience list maintenance cron (22 §4.2, every 15 minutes, queue `messaging`): due URL refreshes, retired
  imports and deleted lists' members after 7 days, expired unmatched files (`Ket.Messaging.AudienceLists.tick/1`).
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 3,
    unique: [period: 600, states: [:available, :scheduled, :executing]]

  alias Ket.Messaging.AudienceLists

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/15 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job), do: AudienceLists.tick()
end
