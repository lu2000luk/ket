defmodule Ket.Idempotency.Jobs.Prune do
  @moduledoc "Hourly (minute 29): deletes `Idempotency-Key` records older than 24 h (`Ket.Idempotency`)."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_600]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"29 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Idempotency.prune()
    :ok
  end
end
