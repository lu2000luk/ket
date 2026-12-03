defmodule Ket.AlertRules.Jobs.Evaluate do
  @moduledoc """
  The alert evaluator (12 §4.2): every minute, one global job (`Ket.AlertRules.evaluate/2`) on the `default` queue.
  One at a time: a slow tick never overlaps the next.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job), do: Ket.AlertRules.evaluate()
end
