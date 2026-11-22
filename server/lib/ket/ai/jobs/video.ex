defmodule Ket.AI.Jobs.Video do
  @moduledoc """
  Polls one video job (04 §24.4, `Ket.AI.Videos.poll/1`) on queue `ai_async`: snoozes with the job's backoff while it
  is open, ends once it is terminal. Unique per job id while scheduled or available, so the sweep
  (`Ket.AI.Jobs.VideoSweep`) cannot double a healthy poll.
  """
  use Oban.Worker,
    queue: :ai_async,
    max_attempts: 20,
    unique: [period: :infinity, keys: [:id], states: [:available, :scheduled, :retryable]]

  alias Ket.AI.Videos

  # copying a finished video to storage may take a while
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}}), do: Videos.poll(id)
end
