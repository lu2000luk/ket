defmodule Ket.DataRequests.Jobs.Process do
  @moduledoc """
  Matches a verified submission and files its data subject request (`Ket.DataRequests.Submissions.process/1`), after the
  public answer was sent, so its time says nothing about the person. An analytics outage retries for a day.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 30,
    unique: [period: :infinity, keys: [:id], states: [:available, :scheduled, :retryable]]

  alias Ket.DataRequests.Submissions

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(10 * Integer.pow(2, n), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}}), do: Submissions.process(id)
end
