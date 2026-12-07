defmodule Ket.Messaging.Jobs.BroadcastChunk do
  @moduledoc """
  Enrolls one page (≤ 1000 users) of a broadcast run in one transaction (05 §11.2, queue `messaging`,
  `Ket.Messaging.Broadcasts.chunk/1`). Unique per `(journey_id, run, page)`; enrollment ids derive from the run and
  the user, so a re-run enrolls nobody twice.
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
  def timeout(_job), do: 120_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Broadcasts.chunk(args)
end
