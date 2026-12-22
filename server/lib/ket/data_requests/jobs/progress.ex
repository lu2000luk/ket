defmodule Ket.DataRequests.Jobs.Progress do
  @moduledoc """
  A data subject request that came from a form ended: `Ket.DataRequests.Submissions.progress/2`. Queued by name by
  `Ket.Compliance.DSR`, which this context depends on.
  """
  use Oban.Worker, queue: :default, max_attempts: 10

  alias Ket.DataRequests.Submissions

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"dsr_id" => id, "event" => event}}),
    do: Submissions.progress(id, event)
end
