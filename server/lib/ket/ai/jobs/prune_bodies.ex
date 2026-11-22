defmodule Ket.AI.Jobs.PruneBodies do
  @moduledoc """
  Deletes the object-storage copies of AI bodies past their env's `body_retention_days` and their `ai_bodies` rows
  (04 §12.3), daily at 03:41 UTC. Inline bodies expire with the table's TTL.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_600]

  alias Ket.AI.Observe

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"41 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    with {:ok, _n} <- Observe.prune_bodies(), do: :ok
  end
end
