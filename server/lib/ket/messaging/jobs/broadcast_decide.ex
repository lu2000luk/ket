defmodule Ket.Messaging.Jobs.BroadcastDecide do
  @moduledoc """
  Decides the A/B winner of a `test_then_winner` broadcast run (22 §5.2, queue `messaging`,
  `Ket.Messaging.Broadcasts.Runs.decide/1`): at `decide_at`, then hourly while too few recipients are delivered.
  Unique per `(run_id, check)` while pending; the winner is set by compare-and-set on the run's status.
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 5,
    unique: [
      keys: [:run_id, :check],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ]

  alias Ket.Messaging.Broadcasts.Runs

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Runs.decide(args)
end
