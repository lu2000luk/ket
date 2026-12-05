defmodule Ket.Messaging.Jobs.Step do
  @moduledoc """
  One journey step (05 §11.2, queue `messaging`): args `enrollment_id`, `node`, `step_seq` (and `timeout` for a
  `wait_until` timeout). `Ket.Messaging.Journeys.Engine.step/1` does nothing unless the enrollment is still at that
  node and `step_seq`, so a stale or repeated job is harmless. Unique per `(enrollment_id, step_seq)` while queued.
  A failed commit raises and is retried; the node's side effect replays under its step key.
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 10,
    unique: [
      keys: [:enrollment_id, :step_seq],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ]

  alias Ket.Messaging.Journeys.Engine

  @impl true
  def timeout(_job), do: 60_000

  @impl true
  def perform(%Oban.Job{args: args}), do: Engine.step(args)
end
