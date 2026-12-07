defmodule Ket.Messaging.Jobs.BroadcastPlan do
  @moduledoc """
  Plans one broadcast run (05 §11.2, queue `messaging`): pages the cohort's members and inserts one
  `Ket.Messaging.Jobs.BroadcastChunk` per page, at most 50 pages per job and then a continuation
  (`Ket.Messaging.Broadcasts.plan/1`). Unique per `(journey_id, run, page)`, so a retry re-inserts nothing.
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 10,
    unique: [
      keys: [:journey_id, :run, :page],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  alias Ket.Messaging.Broadcasts

  @impl Oban.Worker
  def timeout(_job), do: 300_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Broadcasts.plan(args)
end
