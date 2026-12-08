defmodule Ket.Messaging.Jobs.BroadcastRunPlan do
  @moduledoc """
  Plans one broadcast run (22 §7.1, queue `messaging`): writes its recipient snapshot with phases and variants,
  20 pages of 1000 per job, then a continuation (`Ket.Messaging.Broadcasts.Runs.plan/1`). Unique per
  `(run_id, page)`; a re-written snapshot row replaces itself, so a retry writes nothing twice.
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 10,
    unique: [
      keys: [:run_id, :page],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  alias Ket.Messaging.Broadcasts.Runs

  @impl Oban.Worker
  def timeout(_job), do: 300_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Runs.plan(args)
end
