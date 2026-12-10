defmodule Ket.Railway.Jobs.ScaleWatch do
  @moduledoc """
  Drives one Railway scale change (27 §14.1) on queue `integrations`: each run is `Ket.Railway.Scale.step/1`
  (send the change, then watch the deployment and the cluster join) and snoozes 10 s until the change is done or
  failed. A job, not a process, because the deployment it watches may replace the node it runs on. Unique per
  change.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 20,
    unique: [keys: [:change_id], states: [:available, :scheduled, :executing, :retryable]]

  alias Ket.Railway.Scale

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"change_id" => id}}) do
    case Scale.step(id) do
      :done -> :ok
      {:again, s} -> {:snooze, s}
    end
  end
end
