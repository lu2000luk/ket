defmodule Ket.AI.Jobs.Batch do
  @moduledoc """
  Drives one AI batch (04 §25.6) to its terminal state on queue `ai_async`: each run is `Ket.AI.Batches.step/1`
  and snoozes until the next poll or chunk. Unique per batch, so a second insert (cancel) does not run it twice.
  """
  use Oban.Worker,
    queue: :ai_async,
    max_attempts: 20,
    unique: [keys: [:batch_id], states: [:available, :scheduled, :executing, :retryable]]

  alias Ket.AI.Batches

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"batch_id" => id}}) do
    case Batches.step(id) do
      :done -> :ok
      {:again, s} -> {:snooze, s}
    end
  end
end
