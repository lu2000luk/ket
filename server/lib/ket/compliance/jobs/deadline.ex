defmodule Ket.Compliance.Jobs.Deadline do
  @moduledoc """
  14 §18.1: `dsr.overdue` for a data subject request still open 7 days before its deadline (`due_soon`) and at it
  (`overdue`): `Ket.Compliance.DSR.deadline/2`. Scheduled when the request is filed; a closed request is a no-op.
  """
  use Oban.Worker, queue: :compliance, max_attempts: 5

  alias Ket.Compliance.DSR

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"dsr_id" => id, "stage" => stage}}), do: DSR.deadline(id, stage)
end
