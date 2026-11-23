defmodule Ket.Compliance.Jobs.SweepLate do
  @moduledoc """
  06 §5.6.3 `t0+24h`: re-runs an erasure for data that arrived after it (offline SDK queues, WAL replays) and
  advances a request whose verify was lost (`Ket.Compliance.DSR.sweep_late/1`). Scheduled by the erasure start.
  """
  use Oban.Worker,
    queue: :compliance,
    max_attempts: 20,
    unique: [period: :infinity, keys: [:dsr_id], states: [:available, :scheduled, :retryable]]

  alias Ket.Compliance.DSR

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"dsr_id" => id}}), do: DSR.sweep_late(id)
end
