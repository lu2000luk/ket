defmodule Ket.Messaging.Jobs.Node do
  @moduledoc """
  One run of a durable custom journey node (05 §11.1.1, §11.2, queue `messaging`): args `enrollment_id`, `node`,
  `step_seq`, `input` (the resolved settings) and `timeout_ms`; `max_attempts` is the definition's `maxAttempts`
  (1..20, Oban's exponential backoff between attempts). Every attempt invokes the handler under the same
  idempotency key, so bridge writes happen once. A failed attempt before the last one is retried; the last one
  takes the node's `error` port or the journey's `on_error`. `Ket.Messaging.Journeys.Engine.node_step/3` does
  nothing unless the enrollment still waits on this node at `step_seq`. Unique per `(enrollment_id, step_seq)`.
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 20,
    unique: [
      keys: [:enrollment_id, :step_seq],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ]

  alias Ket.Messaging.Journeys.Engine

  @impl true
  def timeout(%Oban.Job{args: a}), do: (a["timeout_ms"] || 30_000) + 15_000

  @impl true
  def perform(%Oban.Job{args: args, attempt: attempt, max_attempts: max}),
    do: Engine.node_step(args, attempt, max)
end
