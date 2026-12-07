defmodule Ket.Messaging.Jobs.Node do
  @moduledoc """
  One run of a durable custom journey node (05 §11.1.1, §11.2, queue `messaging`): args `enrollment_id`, `node`,
  `step_seq`, `input` (the resolved settings) and `timeout_ms`; `max_attempts` is the definition's `maxAttempts`
  (1..20, Oban's exponential backoff between attempts). Every attempt invokes the handler under the same
  idempotency key, so bridge writes happen once. A failed attempt before the last one is retried; the last one
  takes the node's `error` port or the journey's `on_error`. `Ket.Messaging.Journeys.Engine.node_step/3` does
  nothing unless the enrollment still waits on this node at `step_seq`. Unique per `(enrollment_id, step_seq)`.
  The engine also schedules a watchdog step at `deadline_ms/2`: if every attempt was lost (a crash after the
  handler, a node restart on the last attempt) the enrollment takes the error route (`node_timeout`).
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

  # Oban's default exponential backoff without jitter, so the watchdog deadline is known
  @impl true
  def backoff(%Oban.Job{attempt: attempt}), do: trunc(:math.pow(2, attempt)) + 15

  @doc """
  The longest a node job can take over `attempts` (each attempt's timeout plus the backoff before the next), plus
  a margin for a busy queue and Lifeline's rescue of jobs orphaned by a node restart.
  """
  @spec deadline_ms(pos_integer(), pos_integer() | nil) :: pos_integer()
  def deadline_ms(attempts, timeout_ms) do
    run = attempts * ((timeout_ms || 30_000) + 15_000)
    waits = Enum.sum(for a <- 1..attempts//1, do: backoff(%Oban.Job{attempt: a})) * 1_000
    run + waits + :timer.hours(4)
  end

  @impl true
  def perform(%Oban.Job{args: args, attempt: attempt, max_attempts: max}),
    do: Engine.node_step(args, attempt, max)
end
