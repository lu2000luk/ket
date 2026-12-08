defmodule Ket.Messaging.Jobs.BroadcastRunSend do
  @moduledoc """
  Sends one page of a broadcast run's phase (22 §7.2, queue `messaging`): the next ≤ 1000 due recipients in
  `(slot_at, user_id)` order become one `Ket.Messaging.Jobs.BroadcastRunChunk`, then the job queues itself for the
  next page (`Ket.Messaging.Broadcasts.Runs.dispatch/1`). Unique per `(run_id, phase, epoch, seq)`; a job of an
  older epoch (before a pause and resume) does nothing.
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 10,
    unique: [
      keys: [:run_id, :phase, :epoch, :seq],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  alias Ket.Messaging.Broadcasts.Runs

  @impl Oban.Worker
  def timeout(_job), do: 120_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Runs.dispatch(args)
end
