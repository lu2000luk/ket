defmodule Ket.Legal.Jobs.Sweep do
  @moduledoc "Hourly (minute 17): reminders, expiry and retention of envelopes and of requests (`Ket.Legal.Envelopes`, `RequestFlow`)."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 1_800]

  alias Ket.Legal.{Envelopes, RequestFlow}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"17 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    :ok = Envelopes.sweep()
    RequestFlow.sweep()
  end
end
