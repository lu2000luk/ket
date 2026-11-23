defmodule Ket.Compliance.Jobs.Export do
  @moduledoc """
  06 §5.6.4: builds an access request's export (`Ket.Compliance.DSR.export/1`); args `{"dsr_id", "expire": true}`
  (scheduled 7 days later) delete it. Queue `exports`.
  """
  use Oban.Worker,
    queue: :exports,
    max_attempts: 10,
    unique: [
      period: :infinity,
      keys: [:dsr_id, :expire],
      states: [:available, :scheduled, :retryable]
    ]

  alias Ket.Compliance.DSR

  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(1)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"dsr_id" => id, "expire" => true}}), do: DSR.expire_export(id)
  def perform(%Oban.Job{args: %{"dsr_id" => id}}), do: DSR.export(id)
end
