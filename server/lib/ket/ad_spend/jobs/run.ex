defmodule Ket.AdSpend.Jobs.Run do
  @moduledoc "Performs one spend source run (`Ket.AdSpend.perform_run/1`) on the `ad_spend` queue."
  use Oban.Worker, queue: :ad_spend, max_attempts: 1

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => id}}), do: Ket.AdSpend.perform_run(id)
end
