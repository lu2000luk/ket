defmodule Ket.AdSpend.Jobs.Schedule do
  @moduledoc "Every 15 min: a sync run for each integration and sheet source that is due (`Ket.AdSpend.enqueue_due/1`)."
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 600]

  @doc "The crontab entry."
  def cron, do: {"*/15 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.AdSpend.enqueue_due()
    :ok
  end
end
