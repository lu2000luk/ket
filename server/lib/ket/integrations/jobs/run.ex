defmodule Ket.Integrations.Jobs.Run do
  @moduledoc """
  One `sync` or `backfill` import run (12 §2.4, `Ket.Integrations.start_run/5`): runs the kind's `sync/3` and records
  the result on the `isr_` row. A failed run is recorded, not retried: the next scheduled or manual run continues
  from the cursor.
  """
  use Oban.Worker, queue: :integrations, max_attempts: 1

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => id}}), do: Ket.Integrations.perform_run(id)
end
