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
  def perform(%Oban.Job{args: args} = job) do
    case Runs.plan(args) do
      # the last attempt failed: the run is `failed` and `broadcast.run_failed` goes out (#420)
      {:error, m} = e when job.attempt >= job.max_attempts ->
        Runs.fail(args["run_id"], m)
        e

      other ->
        other
    end
  end
end
