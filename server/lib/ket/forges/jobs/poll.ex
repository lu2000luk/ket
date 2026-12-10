defmodule Ket.Forges.Jobs.Poll do
  @moduledoc """
  The forge poll (14 §4.4): every minute, queues a `Ket.Forges.Jobs.Sync` for each enabled source that is due
  (releases and tags every 5 min, Bitbucket 10 min, longer while a forge reports it is near its limit), the
  fallback for webhooks that were missed, disabled or blocked, and the only path for more than three tags pushed at
  once.
  """
  use Oban.Worker,
    queue: :forges,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Forges.poll_due()
    :ok
  end
end
