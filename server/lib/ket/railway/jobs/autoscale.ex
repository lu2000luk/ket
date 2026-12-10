defmodule Ket.Railway.Jobs.Autoscale do
  @moduledoc """
  The Railway autoscale evaluator (27 §16 idea 7, #574): every minute, one global job runs
  `Ket.Railway.Autoscale.tick/1` over the enabled rules of the instance connection. Like the alert evaluator, a tick
  is cut off at 55 s and uniqueness covers only waiting jobs.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: 55, states: [:available, :scheduled]]

  alias Ket.Railway.Autoscale

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(55)

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Autoscale.tick()
    :ok
  end
end
