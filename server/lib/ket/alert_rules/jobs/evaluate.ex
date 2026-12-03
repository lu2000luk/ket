defmodule Ket.AlertRules.Jobs.Evaluate do
  @moduledoc """
  The alert evaluator (12 §4.2): every minute, one global job (`Ket.AlertRules.evaluate/2`) on the `default` queue.
  One at a time: a tick is cut off at 55 s, before the next one is inserted. Uniqueness covers only waiting jobs, so
  a job orphaned in `executing` by a dead node (rescued by Lifeline only after hours) never blocks later ticks.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 55, states: [:available, :scheduled]]

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(55)

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job), do: Ket.AlertRules.evaluate()
end
