defmodule Ket.Compliance.Jobs.ResolveSubject do
  @moduledoc """
  06 §5.6.3 step 1: resolves a data subject request's subject (`Ket.Compliance.DSR.resolve/2`) and starts its work.
  Queue `compliance`; one job per request; a ClickHouse outage retries with backoff (up to an hour) for a day.
  """
  use Oban.Worker,
    queue: :compliance,
    max_attempts: 30,
    unique: [period: :infinity, keys: [:dsr_id], states: [:available, :scheduled, :retryable]]

  alias Ket.Compliance.DSR

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(30 * Integer.pow(2, attempt), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"dsr_id" => id}}), do: DSR.resolve(id)
end
